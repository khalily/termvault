package main

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/khalily/termvault/core/internal/cliauth"
	"github.com/khalily/termvault/core/internal/kdbx"
	"github.com/khalily/termvault/core/internal/peer"
	"github.com/khalily/termvault/core/internal/sshagent"
)

func TestBuildInjectionPlan(t *testing.T) {
	steps := buildInjectionPlan("{PASSWORD}{ENTER}{DELAY 1500}{TOTP}{ENTER}", "alice", "pw!1", "123456", "default")
	if len(steps) != 5 {
		t.Fatalf("expected 5 steps, got %d: %+v", len(steps), steps)
	}
	if steps[0].Type != "text" || steps[0].Value != "pw!1" {
		t.Fatalf("unexpected step 0: %+v", steps[0])
	}
	if steps[1].Type != "enter" {
		t.Fatalf("unexpected step 1: %+v", steps[1])
	}
	if steps[2].Type != "delay" || steps[2].DelayMS != 1500 {
		t.Fatalf("unexpected step 2: %+v", steps[2])
	}
	if steps[3].Type != "text" || steps[3].Value != "123456" {
		t.Fatalf("unexpected step 3: %+v", steps[3])
	}
	if steps[4].Type != "enter" {
		t.Fatalf("unexpected step 4: %+v", steps[4])
	}

	otpOnly := buildInjectionPlan("{PASSWORD}{ENTER}", "alice", "pw!1", "654321", "otp_only")
	if len(otpOnly) != 2 || otpOnly[0].Value != "654321" || otpOnly[1].Type != "enter" {
		t.Fatalf("unexpected otp_only plan: %+v", otpOnly)
	}
}

type rawCLIResponse struct {
	OK    bool            `json:"ok"`
	Data  json.RawMessage `json:"data,omitempty"`
	Error string          `json:"error,omitempty"`
}

func callCLISock(t *testing.T, sockPath string, req cliRequest) rawCLIResponse {
	t.Helper()
	conn, err := net.DialTimeout("unix", sockPath, 2*time.Second)
	if err != nil {
		t.Fatalf("dial %s: %v", sockPath, err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))

	payload, err := json.Marshal(req)
	if err != nil {
		t.Fatalf("marshal req: %v", err)
	}
	if _, err := conn.Write(append(payload, '\n')); err != nil {
		t.Fatalf("write req: %v", err)
	}
	sc := bufio.NewScanner(conn)
	sc.Buffer(make([]byte, 64*1024), 4*1024*1024)
	if !sc.Scan() {
		t.Fatalf("read response failed: %v", sc.Err())
	}
	var resp rawCLIResponse
	if err := json.Unmarshal(sc.Bytes(), &resp); err != nil {
		t.Fatalf("unmarshal response: %v (raw=%s)", err, sc.Text())
	}
	return resp
}

func setupTestEngine(t *testing.T, verifier cliauth.VerifierFunc, promptFn cliauth.PromptFunc) (*Engine, string) {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "tv-core-test-*")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	vaultPath := filepath.Join(dir, "test.kdbx")
	store := kdbx.NewVaultStore()
	if err := store.Create(vaultPath, "master-pass-123", "", "TestVault"); err != nil {
		t.Fatalf("create synthetic vault: %v", err)
	}
	if _, err := store.UpsertPasswordEntry(kdbx.UpsertPasswordInput{
		Title:    "bastion-prod",
		Username: "alice",
		Password: "pw-secret-value",
		TOTPURI:  "otpauth://totp/Example:alice@example.com?secret=JBSWY3DPEHPK3PXP&issuer=Example",
	}); err != nil {
		t.Fatalf("upsert password: %v", err)
	}
	keyPair, err := sshagent.GenerateKeyPair("ed25519", "deploy@example.com", "ssh-pass-secret")
	if err != nil {
		t.Fatalf("generate ssh key: %v", err)
	}
	if _, err := store.UpsertSSHKeyEntry(kdbx.UpsertSSHKeyInput{
		Title:          "deploy-ed25519",
		Username:       "deploy",
		AttachmentName: "deploy.pem",
		PrivateKeyPEM:  keyPair.PrivateKeyPEM,
		Passphrase:     "ssh-pass-secret",
		AddAtOpen:      true,
	}); err != nil {
		t.Fatalf("upsert ssh key: %v", err)
	}
	if err := store.SaveAtomic(""); err != nil {
		t.Fatalf("save vault: %v", err)
	}

	eng := &Engine{
		store:       store,
		dataDir:     dir,
		cliAuth:     cliauth.NewManager(cliauth.Config{Policy: cliauth.PolicyAlways, Verifier: verifier}),
		cliPromptFn: promptFn,
	}
	eng.agentSrv = sshagent.NewServer(sshagent.Config{
		SocketPath: filepath.Join(dir, "ssh-agent.sock"),
		CachePath:  filepath.Join(dir, "public-keys-cache.json"),
		Policy:     sshagent.PolicyAlwaysConfirm,
	})
	if err := eng.syncSSHKeysFromStoreLocked(); err != nil {
		t.Fatalf("sync ssh keys: %v", err)
	}
	if err := eng.startCLIServer(context.Background()); err != nil {
		t.Fatalf("startCLIServer: %v", err)
	}
	t.Cleanup(func() { eng.stopCLIServer() })
	return eng, filepath.Join(dir, "cli.sock")
}

func TestCLISockRejectsNonTVBinaryOnSensitiveCommands(t *testing.T) {
	var promptCalls atomic.Int32
	_, sockPath := setupTestEngine(t, peer.NewClientVerifier().VerifyTVClient, func(ctx context.Context, req cliauth.AuthRequest) (bool, error) {
		promptCalls.Add(1)
		return true, nil
	})

	// Tier 0 commands succeed even from test binary (non-tv).
	statusResp := callCLISock(t, sockPath, cliRequest{Command: "status"})
	if !statusResp.OK {
		t.Fatalf("expected status OK, got error: %s", statusResp.Error)
	}
	var st map[string]any
	if err := json.Unmarshal(statusResp.Data, &st); err != nil {
		t.Fatalf("decode status: %v", err)
	}
	if st["sshPolicy"] != sshagent.PolicyAlwaysConfirm {
		t.Fatalf("expected sshPolicy=always, got %v", st["sshPolicy"])
	}
	if st["cliPolicy"] != cliauth.PolicyAlways {
		t.Fatalf("expected cliPolicy=always, got %v", st["cliPolicy"])
	}

	sshListResp := callCLISock(t, sockPath, cliRequest{Command: "ssh-list"})
	if !sshListResp.OK {
		t.Fatalf("expected ssh-list OK, got error: %s", sshListResp.Error)
	}

	// Tier 1/2 sensitive commands must be hard-rejected without triggering UI prompt.
	for _, req := range []cliRequest{
		{Command: "list"},
		{Command: "get", Ref: "bastion-prod", Field: "password"},
		{Command: "backup"},
	} {
		resp := callCLISock(t, sockPath, req)
		if resp.OK {
			t.Fatalf("command %q from non-tv test binary must be rejected", req.Command)
		}
		if !strings.Contains(resp.Error, "untrusted CLI client") {
			t.Fatalf("command %q expected untrusted client error, got: %s", req.Command, resp.Error)
		}
	}
	if promptCalls.Load() != 0 {
		t.Fatalf("non-tv client must never trigger UI prompt, got %d calls", promptCalls.Load())
	}
}

func TestCLISockAlwaysPromptDisabledSocketSSHPassphraseBlockAndLockRevoke(t *testing.T) {
	var promptCalls atomic.Int32
	var allowPrompt atomic.Bool
	allowPrompt.Store(true)

	eng, sockPath := setupTestEngine(t, func(info peer.Info) error { return nil }, func(ctx context.Context, req cliauth.AuthRequest) (bool, error) {
		promptCalls.Add(1)
		return allowPrompt.Load(), nil
	})

	// 1. Even when vault is unlocked, default policy "always" prompts on every get.
	resp := callCLISock(t, sockPath, cliRequest{Command: "get", Ref: "bastion-prod", Field: "password"})
	if !resp.OK {
		t.Fatalf("get password failed: %s", resp.Error)
	}
	var gotPW string
	_ = json.Unmarshal(resp.Data, &gotPW)
	if gotPW != "pw-secret-value" {
		t.Fatalf("unexpected password %q", gotPW)
	}
	if promptCalls.Load() != 1 {
		t.Fatalf("expected 1 prompt on unlocked always get, got %d", promptCalls.Load())
	}

	// 2. Denied prompt rejects get.
	allowPrompt.Store(false)
	resp = callCLISock(t, sockPath, cliRequest{Command: "get", Ref: "bastion-prod", Field: "password"})
	if resp.OK {
		t.Fatalf("expected denied get to fail")
	}
	allowPrompt.Store(true)

	// 3. SSH key entry must never export password (passphrase) via CLI, and when unlocked
	//    it is rejected BEFORE prompting or caching a tty_session.
	promptsBeforeSSHBlock := promptCalls.Load()
	resp = callCLISock(t, sockPath, cliRequest{Command: "get", Ref: "deploy-ed25519", Field: "password"})
	if resp.OK {
		t.Fatalf("expected SSH key passphrase export via CLI to be blocked")
	}
	if !strings.Contains(resp.Error, "SSH key passphrase cannot be exported via CLI") {
		t.Fatalf("unexpected SSH key block error: %s", resp.Error)
	}
	if promptCalls.Load() != promptsBeforeSSHBlock {
		t.Fatalf("unlocked SSH passphrase block must not invoke UI prompt: before=%d after=%d", promptsBeforeSSHBlock, promptCalls.Load())
	}
	// Username of SSH key is allowed.
	resp = callCLISock(t, sockPath, cliRequest{Command: "get", Ref: "deploy-ed25519", Field: "username"})
	if !resp.OK {
		t.Fatalf("expected SSH key username allowed, got: %s", resp.Error)
	}

	// 4. Policy disabled removes cli.sock; re-enabling restores cli.sock.
	if err := eng.setCLIPolicy(cliauth.PolicyDisabled); err != nil {
		t.Fatalf("setCLIPolicy disabled: %v", err)
	}
	if _, err := os.Stat(sockPath); !os.IsNotExist(err) {
		t.Fatalf("expected cli.sock removed when disabled, stat err=%v", err)
	}
	if err := eng.setCLIPolicy(cliauth.PolicyTTYSession); err != nil {
		t.Fatalf("setCLIPolicy tty_session: %v", err)
	}
	if _, err := os.Stat(sockPath); err != nil {
		t.Fatalf("expected cli.sock restored when re-enabled: %v", err)
	}

	// 5. tv lock clears active sessions and locks vault.
	// Seed a synthetic tty_session entry via manager directly, then invoke tv lock over socket.
	fakePeer := peer.Info{
		UID:              uint32(os.Getuid()),
		PID:              os.Getpid(),
		RealExecPath:     "/usr/local/bin/tv",
		TTYDevice:        12345,
		HasTTY:           true,
		SessionPID:       os.Getppid(),
		SessionStartSec:  1700000001,
		SessionStartUsec: 100,
	}
	if dec, err := eng.cliAuth.AuthorizeSensitive(context.Background(), fakePeer, cliauth.AuthRequest{Command: "list"}, func(ctx context.Context, req cliauth.AuthRequest) (bool, error) {
		return true, nil
	}); err != nil || dec != cliauth.DecisionApproved {
		t.Fatalf("seed tty session failed: dec=%q err=%v", dec, err)
	}
	if eng.cliAuth.ActiveSessionCount() != 1 {
		t.Fatalf("expected 1 active session before tv lock, got %d", eng.cliAuth.ActiveSessionCount())
	}

	lockResp := callCLISock(t, sockPath, cliRequest{Command: "lock"})
	if !lockResp.OK {
		t.Fatalf("tv lock failed: %s", lockResp.Error)
	}
	if eng.store.IsUnlocked() {
		t.Fatalf("expected vault locked after tv lock")
	}
	if eng.cliAuth.ActiveSessionCount() != 0 {
		t.Fatalf("expected 0 active CLI sessions after tv lock, got %d", eng.cliAuth.ActiveSessionCount())
	}

	// 6. Concurrent setCLIPolicy transitions must stay race-free and end consistent with final policy.
	doneCh := make(chan error, 8)
	for i := 0; i < 8; i++ {
		p := cliauth.PolicyAlways
		if i%2 == 0 {
			p = cliauth.PolicyDisabled
		}
		go func(pol string) {
			doneCh <- eng.setCLIPolicy(pol)
		}(p)
	}
	for i := 0; i < 8; i++ {
		if err := <-doneCh; err != nil {
			t.Fatalf("concurrent setCLIPolicy failed: %v", err)
		}
	}
	if err := eng.setCLIPolicy(cliauth.PolicyAlways); err != nil {
		t.Fatalf("final setCLIPolicy always failed: %v", err)
	}
	if !eng.isCLIListening() {
		t.Fatalf("expected CLI server listening after final always policy")
	}
}
