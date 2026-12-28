package sshagent

import (
	"bytes"
	"context"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
)

func TestSSHAgentListCacheSignFlagsAndAuthCallback(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "tv-agent-*")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sockPath := filepath.Join(dir, "ssh-agent.sock")
	cachePath := filepath.Join(dir, "public-keys-cache.json")

	rsaPair, err := GenerateKeyPair("rsa-2048", "ecs-test", "")
	if err != nil {
		t.Fatalf("generate rsa-2048: %v", err)
	}
	edPair, err := GenerateKeyPair("ed25519", "ed-test", "")
	if err != nil {
		t.Fatalf("generate ed25519: %v", err)
	}

	var authCalls atomic.Int32
	var allowSign atomic.Bool
	allowSign.Store(true)

	srv := NewServer(Config{
		SocketPath: sockPath,
		CachePath:  cachePath,
		Authorize: func(ctx context.Context, req AuthRequest) (bool, error) {
			authCalls.Add(1)
			if req.Fingerprint == "" || req.KeyTitle == "" {
				t.Errorf("incomplete auth request: %+v", req)
			}
			if req.CallerExecPath == "" {
				t.Errorf("expected CallerExecPath in auth request: %+v", req)
			}
			if len(req.CallerChain) == 0 {
				t.Errorf("expected CallerChain in auth request: %+v", req)
			}
			return allowSign.Load(), nil
		},
	})
	if srv.Policy() != PolicyAlwaysConfirm {
		t.Fatalf("expected default policy %q, got %q", PolicyAlwaysConfirm, srv.Policy())
	}
	if err := srv.Start(); err != nil {
		t.Fatalf("srv.Start failed: %v", err)
	}
	defer srv.Stop()

	// Verify socket permissions are 0600
	info, err := os.Stat(sockPath)
	if err != nil {
		t.Fatalf("stat socket: %v", err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("expected socket perm 0600, got %o", info.Mode().Perm())
	}

	// Load keys (unlocked)
	if err := srv.LoadKeys([]KeyMaterial{
		{UUID: "u-rsa", Title: "ecs-rsa", Comment: "ecs-test", PrivateKeyPEM: rsaPair.PrivateKeyPEM, AllowUse: true},
		{UUID: "u-ed", Title: "ed-key", Comment: "ed-test", PrivateKeyPEM: edPair.PrivateKeyPEM, AllowUse: true},
	}); err != nil {
		t.Fatalf("LoadKeys failed: %v", err)
	}
	if mk := srv.ManagedKeys(); len(mk) != 2 {
		t.Fatalf("expected ManagedKeys() to return 2 keys after LoadKeys, got %d", len(mk))
	}

	// Verify real /usr/bin/ssh-add -l can list both keys
	cmd := exec.Command("/usr/bin/ssh-add", "-l")
	cmd.Env = append(os.Environ(), "SSH_AUTH_SOCK="+sockPath)
	var out bytes.Buffer
	cmd.Stdout = &out
	if err := cmd.Run(); err != nil {
		t.Fatalf("ssh-add -l failed: %v\nstdout: %s", err, out.String())
	}
	if !strings.Contains(out.String(), rsaPair.Fingerprint) || !strings.Contains(out.String(), edPair.Fingerprint) {
		t.Fatalf("expected both fingerprints in ssh-add -l:\n%s", out.String())
	}

	// Connect as SSH agent client and test rsa-sha2-256 signature verification
	conn, err := net.DialTimeout("unix", sockPath, 2*time.Second)
	if err != nil {
		t.Fatalf("dial socket: %v", err)
	}
	defer conn.Close()
	client := agent.NewClient(conn)

	listed, err := client.List()
	if err != nil {
		t.Fatalf("client.List failed: %v", err)
	}
	if len(listed) != 2 {
		t.Fatalf("expected 2 listed keys, got %d", len(listed))
	}

	var rsaKey *agent.Key
	for _, k := range listed {
		if k.Format == ssh.KeyAlgoRSA {
			rsaKey = k
			break
		}
	}
	if rsaKey == nil {
		t.Fatalf("RSA key missing from list")
	}

	challenge := []byte("ssh-userauth-challenge-data")
	sig, err := client.SignWithFlags(rsaKey, challenge, agent.SignatureFlagRsaSha256)
	if err != nil {
		t.Fatalf("SignWithFlags rsa-sha2-256 failed: %v", err)
	}
	if sig.Format != ssh.KeyAlgoRSASHA256 {
		t.Fatalf("expected signature format %s, got %s", ssh.KeyAlgoRSASHA256, sig.Format)
	}
	pub, err := ssh.ParsePublicKey(rsaKey.Blob)
	if err != nil {
		t.Fatalf("parse pub key: %v", err)
	}
	if err := pub.Verify(challenge, sig); err != nil {
		t.Fatalf("signature verify failed: %v", err)
	}
	if authCalls.Load() != 1 {
		t.Fatalf("expected 1 auth call, got %d", authCalls.Load())
	}

	// Lock server: List() and ManagedKeys() MUST still return cached public keys without invoking Authorize!
	srv.Lock()
	if mk := srv.ManagedKeys(); len(mk) != 2 {
		t.Fatalf("expected ManagedKeys() to retain 2 cached keys when locked, got %d", len(mk))
	}
	lockedList, err := client.List()
	if err != nil {
		t.Fatalf("locked List failed: %v", err)
	}
	if len(lockedList) != 2 {
		t.Fatalf("expected 2 cached public keys when locked, got %d", len(lockedList))
	}
	if authCalls.Load() != 1 {
		t.Fatalf("List() when locked must NOT prompt auth, got %d calls", authCalls.Load())
	}

	// Denied authorization rejects signing
	allowSign.Store(false)
	if _, err := client.SignWithFlags(rsaKey, challenge, agent.SignatureFlagRsaSha256); err == nil {
		t.Fatalf("expected signing error when auth denied")
	}
}
