package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"termvault/core/internal/kdbx"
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
