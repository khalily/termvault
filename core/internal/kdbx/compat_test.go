package kdbx

import (
	"bytes"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func findKeePassXCCLI() (string, bool) {
	if p, err := exec.LookPath("keepassxc-cli"); err == nil {
		return p, true
	}
	for _, candidate := range []string{"/opt/homebrew/bin/keepassxc-cli", "/usr/local/bin/keepassxc-cli"} {
		if p, err := exec.LookPath(candidate); err == nil {
			return p, true
		}
	}
	return "", false
}

func TestKeepassXCCLIReadsWrittenVault(t *testing.T) {
	cliPath, ok := findKeePassXCCLI()
	if !ok {
		t.Skip("keepassxc-cli not installed")
	}

	dir := t.TempDir()
	dbPath := filepath.Join(dir, "compat.kdbx")
	const masterPw = "Compat-Test-Pass!42"
	createTestKDBX4(t, dbPath, masterPw)

	store := NewVaultStore()
	if err := store.Open(dbPath, masterPw, ""); err != nil {
		t.Fatalf("Open failed: %v", err)
	}
	if _, err := store.UpsertPasswordEntry(UpsertPasswordInput{
		Title:            "new-from-termvault",
		Username:         "bob",
		Password:         "TermVaultPw!99",
		TOTPURI:          "JBSWY3DPEHPK3PXP",
		AutoTypeSequence: "{PASSWORD}{ENTER}",
		Favorite:         true,
	}); err != nil {
		t.Fatalf("UpsertPasswordEntry failed: %v", err)
	}
	if _, err := store.UpsertSSHKeyEntry(UpsertSSHKeyInput{
		Title:            "ssh-from-termvault",
		Username:         "root",
		AttachmentName:   "id_ed25519_tv",
		PrivateKeyPEM:    []byte("-----BEGIN OPENSSH PRIVATE KEY-----\ntest\n-----END OPENSSH PRIVATE KEY-----\n"),
		AddAtOpen:        true,
		RemoveAtClose:    true,
		ConfirmBeforeUse: true,
	}); err != nil {
		t.Fatalf("UpsertSSHKeyEntry failed: %v", err)
	}
	if err := store.SaveAtomic(dbPath); err != nil {
		t.Fatalf("SaveAtomic failed: %v", err)
	}

	// Verify keepassxc-cli ls reads all entries cleanly.
	lsCmd := exec.Command(cliPath, "ls", "-q", "-R", dbPath)
	lsCmd.Stdin = strings.NewReader(masterPw + "\n")
	var lsOut, lsErr bytes.Buffer
	lsCmd.Stdout = &lsOut
	lsCmd.Stderr = &lsErr
	if err := lsCmd.Run(); err != nil {
		t.Fatalf("keepassxc-cli ls failed: %v\nstderr: %s", err, lsErr.String())
	}
	outStr := lsOut.String()
	for _, want := range []string{"bastion.example.com", "ecs-prod", "new-from-termvault", "ssh-from-termvault"} {
		if !strings.Contains(outStr, want) {
			t.Fatalf("missing entry %q in keepassxc-cli ls output:\n%s", want, outStr)
		}
	}

	// Verify keepassxc-cli show -t generates TOTP from our normalized otp URI.
	otpCmd := exec.Command(cliPath, "show", "-q", "-t", dbPath, "new-from-termvault")
	otpCmd.Stdin = strings.NewReader(masterPw + "\n")
	var otpOut, otpErr bytes.Buffer
	otpCmd.Stdout = &otpOut
	otpCmd.Stderr = &otpErr
	if err := otpCmd.Run(); err != nil {
		t.Fatalf("keepassxc-cli show -t failed: %v\nstderr: %s", err, otpErr.String())
	}
	code := strings.TrimSpace(otpOut.String())
	if len(code) != 6 {
		t.Fatalf("expected 6-digit TOTP from keepassxc-cli, got %q (stderr: %s)", code, otpErr.String())
	}

	// Verify keepassxc-cli attachment-export extracts both private key and KeeAgent.settings cleanly.
	exportKey := filepath.Join(dir, "exported_key")
	attKeyCmd := exec.Command(cliPath, "attachment-export", "-q", dbPath, "ssh-from-termvault", "id_ed25519_tv", exportKey)
	attKeyCmd.Stdin = strings.NewReader(masterPw + "\n")
	var attErr bytes.Buffer
	attKeyCmd.Stderr = &attErr
	if err := attKeyCmd.Run(); err != nil {
		t.Fatalf("keepassxc-cli attachment-export key failed: %v\nstderr: %s", err, attErr.String())
	}
	exportSettings := filepath.Join(dir, "exported_settings.xml")
	attSetCmd := exec.Command(cliPath, "attachment-export", "-q", dbPath, "ssh-from-termvault", "KeeAgent.settings", exportSettings)
	attSetCmd.Stdin = strings.NewReader(masterPw + "\n")
	attErr.Reset()
	attSetCmd.Stderr = &attErr
	if err := attSetCmd.Run(); err != nil {
		t.Fatalf("keepassxc-cli attachment-export settings failed: %v\nstderr: %s", err, attErr.String())
	}
}
