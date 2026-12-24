package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"termvault/core/internal/kdbx"
	"termvault/core/internal/sshagent"
)

func TestCreateVaultRoundTripWithVaultStore(t *testing.T) {
	dir := t.TempDir()
	out := filepath.Join(dir, "fixture.kdbx")

	spec := vaultSpec{
		DatabaseName:   "TermVaultE2E",
		MasterPassword: "synthetic-master-pass",
		Entries: []entrySpec{
			{
				Title:    "kinit",
				Username: "alice",
				Password: "synthetic-kinit-password",
				URL:      "krb5://EXAMPLE.COM",
				Tags:     []string{"kinit", "e2e"},
				Notes:    "synthetic kinit entry",
			},
			{
				Title:            "ecs",
				Username:         "alice",
				Password:         "synthetic-ssh-password",
				URL:              "ssh://ecs",
				Tags:             []string{"ecs", "ssh"},
				AutoTypeSequence: "{PASSWORD}{ENTER}",
			},
		},
	}

	count, err := createVault(out, spec)
	if err != nil {
		t.Fatalf("createVault failed: %v", err)
	}
	if count != 2 {
		t.Fatalf("expected 2 entries, got %d", count)
	}

	info, err := os.Stat(out)
	if err != nil {
		t.Fatalf("stat output failed: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 permissions, got %o", perm)
	}

	store := kdbx.NewVaultStore()
	if err := store.Open(out, spec.MasterPassword, ""); err != nil {
		t.Fatalf("VaultStore.Open failed: %v", err)
	}

	entries, err := store.ListEntries(false)
	if err != nil {
		t.Fatalf("ListEntries failed: %v", err)
	}
	if len(entries) != 2 {
		t.Fatalf("expected 2 entries in vault, got %d", len(entries))
	}

	byTitle := map[string]kdbx.EntrySummary{}
	for _, e := range entries {
		byTitle[e.Title] = e
	}

	for _, want := range spec.Entries {
		summary, ok := byTitle[want.Title]
		if !ok {
			t.Fatalf("missing entry %q", want.Title)
		}
		sec, err := store.GetEntrySecret(summary.UUID, time.Unix(60, 0))
		if err != nil {
			t.Fatalf("GetEntrySecret(%s) failed: %v", want.Title, err)
		}
		if sec.Password != want.Password {
			t.Fatalf("entry %q password mismatch", want.Title)
		}
	}
}

func TestSSHServerAuthSuccessAndFailure(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var events bytes.Buffer
	password := "synthetic-ssh-only-pw"
	srv, err := startSSHServer(ctx, sshServerConfig{
		ListenAddr: "127.0.0.1:0",
		User:       "alice",
		OKBanner:   "TERMVAULT_SSH_OK",
		Password:   []byte(password),
	}, &events)
	if err != nil {
		t.Fatalf("startSSHServer failed: %v", err)
	}
	defer func() {
		cancel()
		_ = srv.Close()
	}()

	if srv.Port <= 0 || !strings.HasPrefix(srv.HostKey, "ssh-ed25519 ") {
		t.Fatalf("unexpected server metadata: port=%d hostKey=%q", srv.Port, srv.HostKey)
	}

	// Wrong password must be rejected.
	badCfg := &ssh.ClientConfig{
		User:            "alice",
		Auth:            []ssh.AuthMethod{ssh.Password("wrong-password")},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         3 * time.Second,
	}
	if c, err := ssh.Dial("tcp", srv.Addr, badCfg); err == nil {
		_ = c.Close()
		t.Fatal("expected auth failure for wrong password, got success")
	}

	// Right password must succeed and return TERMVAULT_SSH_OK.
	goodCfg := &ssh.ClientConfig{
		User:            "alice",
		Auth:            []ssh.AuthMethod{ssh.Password(password)},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         3 * time.Second,
	}
	client, err := ssh.Dial("tcp", srv.Addr, goodCfg)
	if err != nil {
		t.Fatalf("expected SSH login to succeed, got %v", err)
	}
	defer client.Close()

	session, err := client.NewSession()
	if err != nil {
		t.Fatalf("NewSession failed: %v", err)
	}
	defer session.Close()

	out, err := session.CombinedOutput("termvault-smoke")
	if err != nil {
		t.Fatalf("CombinedOutput failed: %v", err)
	}
	if got := string(out); got != "TERMVAULT_SSH_OK\n" {
		t.Fatalf("unexpected exec output: %q", got)
	}
	if strings.Contains(events.String(), password) {
		t.Fatal("event output leaked expected password")
	}
}

func TestCreateVaultExtendedFeatures(t *testing.T) {
	dir := t.TempDir()
	out := filepath.Join(dir, "extended.kdbx")

	spec := vaultSpec{
		DatabaseName:   "TermVaultE2E",
		MasterPassword: "synthetic-master-pass",
		Entries: []entrySpec{
			{
				Title:            "bastion-totp",
				Username:         "alice",
				Password:         "synthetic-bastion-pw",
				URL:              "ssh://bastion.example.com",
				Tags:             []string{"bastion", "e2e"},
				Notes:            "synthetic bastion with TOTP",
				OTP:              "otpauth://totp/TermVault:bastion-totp?secret=JBSWY3DPEHPK3PXP&issuer=TermVault",
				AutoTypeSequence: "{PASSWORD}{TOTP}{ENTER}",
				Favorite:         true,
			},
			{
				Title:    "deploy-ed25519",
				Username: "deploy",
				URL:      "ssh://deploy.example.com",
				Tags:     []string{"ssh", "e2e"},
				Favorite: true,
				SSHKey: &sshKeySpec{
					KeyType:          "ed25519",
					Comment:          "deploy-ed25519",
					AttachmentName:   "id_deploy_ed25519",
					AddAtOpen:        true,
					RemoveAtClose:    true,
					ConfirmBeforeUse: true,
				},
			},
			{
				Title:        "archived-host",
				Username:     "bob",
				Password:     "synthetic-archived-pw",
				URL:          "ssh://old.example.com",
				InRecycleBin: true,
			},
		},
	}

	count, err := createVault(out, spec)
	if err != nil {
		t.Fatalf("createVault extended failed: %v", err)
	}
	if count != 3 {
		t.Fatalf("expected 3 entries, got %d", count)
	}

	info, err := os.Stat(out)
	if err != nil {
		t.Fatalf("stat output failed: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 permissions, got %o", perm)
	}

	store := kdbx.NewVaultStore()
	if err := store.Open(out, spec.MasterPassword, ""); err != nil {
		t.Fatalf("VaultStore.Open failed: %v", err)
	}

	active, err := store.ListEntries(false)
	if err != nil {
		t.Fatalf("ListEntries(false) failed: %v", err)
	}
	if len(active) != 2 {
		t.Fatalf("expected 2 active entries, got %d", len(active))
	}

	allEntries, err := store.ListEntries(true)
	if err != nil {
		t.Fatalf("ListEntries(true) failed: %v", err)
	}
	if len(allEntries) != 3 {
		t.Fatalf("expected 3 entries including recycle bin, got %d", len(allEntries))
	}

	byTitle := map[string]kdbx.EntrySummary{}
	for _, e := range allEntries {
		byTitle[e.Title] = e
	}

	bastion, ok := byTitle["bastion-totp"]
	if !ok {
		t.Fatal("missing bastion-totp")
	}
	if !bastion.Favorite || !bastion.HasTOTP || bastion.AutoTypeSequence != "{PASSWORD}{TOTP}{ENTER}" {
		t.Fatalf("unexpected bastion summary: %+v", bastion)
	}
	sec, err := store.GetEntrySecret(bastion.UUID, time.Unix(60, 0))
	if err != nil {
		t.Fatalf("GetEntrySecret(bastion-totp) failed: %v", err)
	}
	if sec.TOTP == nil || len(sec.TOTP.Value) != 6 {
		t.Fatalf("expected valid 6-digit TOTP, got %+v", sec.TOTP)
	}

	deploy, ok := byTitle["deploy-ed25519"]
	if !ok {
		t.Fatal("missing deploy-ed25519")
	}
	if deploy.Kind != kdbx.EntryKindSSHKey || !deploy.Favorite || !deploy.SSHConfirm || !deploy.SSHAddAtOpen || !deploy.SSHRemoveAtClose {
		t.Fatalf("unexpected deploy SSH summary: %+v", deploy)
	}
	mats, err := store.ListSSHKeyMaterials()
	if err != nil {
		t.Fatalf("ListSSHKeyMaterials failed: %v", err)
	}
	if len(mats) != 1 || mats[0].Title != "deploy-ed25519" {
		t.Fatalf("unexpected SSH key materials count=%d", len(mats))
	}
	mats[0].Zero()

	archived, ok := byTitle["archived-host"]
	if !ok || !archived.InRecycleBin {
		t.Fatalf("expected archived-host in recycle bin, got ok=%v entry=%+v", ok, archived)
	}
}

func TestGenerateEphemeralKey(t *testing.T) {
	dir := t.TempDir()
	keyPath := filepath.Join(dir, "ephemeral.pem")
	var out bytes.Buffer
	if err := runGenerateEphemeralKey([]string{"--output", keyPath}, &out); err != nil {
		t.Fatalf("runGenerateEphemeralKey failed: %v", err)
	}

	stdout := out.String()
	if !strings.Contains(stdout, "SHA256:") {
		t.Fatalf("expected SHA256 fingerprint in stdout, got %q", stdout)
	}
	if strings.Contains(stdout, "PRIVATE KEY") {
		t.Fatal("stdout must not contain private key material")
	}

	info, err := os.Stat(keyPath)
	if err != nil {
		t.Fatalf("stat keyPath failed: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 permissions, got %o", perm)
	}

	raw, err := os.ReadFile(keyPath)
	if err != nil {
		t.Fatalf("read keyPath failed: %v", err)
	}
	_, pub, err := sshagent.ParsePrivateKey(raw, nil)
	if err != nil {
		t.Fatalf("ParsePrivateKey failed: %v", err)
	}
	if gotFP := ssh.FingerprintSHA256(pub); !strings.Contains(stdout, gotFP) {
		t.Fatalf("stdout %q did not match generated fingerprint %s", stdout, gotFP)
	}
}

func TestSSHAgentSignApproveAndDeny(t *testing.T) {
	sockDir, err := os.MkdirTemp("/tmp", "tv-sock-*")
	if err != nil {
		t.Fatalf("MkdirTemp failed: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(sockDir) })
	sockPath := filepath.Join(sockDir, "agent.sock")

	pair, err := sshagent.GenerateKeyPair("ed25519", "id_deploy_ed25519", "")
	if err != nil {
		t.Fatalf("GenerateKeyPair failed: %v", err)
	}

	allowSign := true
	srv := sshagent.NewServer(sshagent.Config{
		SocketPath: sockPath,
		Policy:     sshagent.PolicyAlwaysConfirm,
		Authorize: func(_ context.Context, _ sshagent.AuthRequest) (bool, error) {
			return allowSign, nil
		},
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("sshagent.Server.Start failed: %v", err)
	}
	t.Cleanup(srv.Stop)

	if err := srv.LoadKeys([]sshagent.KeyMaterial{{
		UUID:             "test-uuid",
		Title:            "deploy-ed25519",
		Comment:          "id_deploy_ed25519",
		PrivateKeyPEM:    append([]byte(nil), pair.PrivateKeyPEM...),
		AllowUse:         true,
		ConfirmBeforeUse: true,
	}}); err != nil {
		t.Fatalf("LoadKeys failed: %v", err)
	}

	// Approve case.
	approveResPath := filepath.Join(sockDir, "approve.json")
	var out bytes.Buffer
	if err := runSSHAgentSign([]string{
		"--socket", sockPath,
		"--key-title", "deploy-ed25519",
		"--timeout", "5s",
		"--result-file", approveResPath,
	}, &out); err != nil {
		t.Fatalf("expected sign approve to succeed, got %v", err)
	}
	rawApprove, err := os.ReadFile(approveResPath)
	if err != nil {
		t.Fatalf("read approve result failed: %v", err)
	}
	var approveRes struct {
		OK          bool   `json:"ok"`
		Fingerprint string `json:"fingerprint"`
	}
	if err := json.Unmarshal(rawApprove, &approveRes); err != nil {
		t.Fatalf("decode approve result failed: %v", err)
	}
	if !approveRes.OK || approveRes.Fingerprint != pair.Fingerprint {
		t.Fatalf("unexpected approve result: %+v (want fp=%s)", approveRes, pair.Fingerprint)
	}

	// Deny case.
	allowSign = false
	denyResPath := filepath.Join(sockDir, "deny.json")
	out.Reset()
	if err := runSSHAgentSign([]string{
		"--socket", sockPath,
		"--key-title", "deploy-ed25519",
		"--timeout", "5s",
		"--result-file", denyResPath,
	}, &out); err == nil {
		t.Fatal("expected sign deny to return error, got nil")
	}
	rawDeny, err := os.ReadFile(denyResPath)
	if err != nil {
		t.Fatalf("read deny result failed: %v", err)
	}
	var denyRes struct {
		OK    bool   `json:"ok"`
		Error string `json:"error"`
	}
	if err := json.Unmarshal(rawDeny, &denyRes); err != nil {
		t.Fatalf("decode deny result failed: %v", err)
	}
	if denyRes.OK || denyRes.Error == "" {
		t.Fatalf("unexpected deny result: %+v", denyRes)
	}
}
