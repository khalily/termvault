package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/khalily/termvault/core/internal/kdbx"
	"github.com/khalily/termvault/core/internal/sshagent"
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

func TestSSHServerRemoteKinitPubkeyFlow(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	_, goodPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate good ed25519 key: %v", err)
	}
	goodSigner, err := ssh.NewSignerFromKey(goodPriv)
	if err != nil {
		t.Fatalf("build good signer: %v", err)
	}

	_, badPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate bad ed25519 key: %v", err)
	}
	badSigner, err := ssh.NewSignerFromKey(badPriv)
	if err != nil {
		t.Fatalf("build bad signer: %v", err)
	}

	var events bytes.Buffer
	alicePW := "synthetic-alice-ssh-pw"
	kinitPW := "synthetic-remote-kinit-pw"
	srv, err := startSSHServer(ctx, sshServerConfig{
		ListenAddr:               "127.0.0.1:0",
		User:                     "alice",
		OKBanner:                 "TERMVAULT_SSH_OK",
		Password:                 []byte(alicePW),
		RemoteKinitUser:          "remote-kinit",
		RemoteKinitAuthorizedKey: goodSigner.PublicKey(),
		RemoteKinitPassword:      []byte(kinitPW),
	}, &events)
	if err != nil {
		t.Fatalf("startSSHServer failed: %v", err)
	}
	defer func() {
		cancel()
		_ = srv.Close()
	}()

	// 1. Existing alice password + exec regression check.
	aliceClient, err := ssh.Dial("tcp", srv.Addr, &ssh.ClientConfig{
		User:            "alice",
		Auth:            []ssh.AuthMethod{ssh.Password(alicePW)},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         3 * time.Second,
	})
	if err != nil {
		t.Fatalf("expected alice login success, got %v", err)
	}
	execSess, err := aliceClient.NewSession()
	if err != nil {
		_ = aliceClient.Close()
		t.Fatalf("alice NewSession failed: %v", err)
	}
	execOut, err := execSess.CombinedOutput("termvault-smoke")
	_ = execSess.Close()
	_ = aliceClient.Close()
	if err != nil || string(execOut) != "TERMVAULT_SSH_OK\n" {
		t.Fatalf("unexpected alice exec result: out=%q err=%v", string(execOut), err)
	}

	// 2. remote-kinit must reject wrong pubkey and password auth (including alice's valid password).
	if c, err := ssh.Dial("tcp", srv.Addr, &ssh.ClientConfig{
		User:            "remote-kinit",
		Auth:            []ssh.AuthMethod{ssh.PublicKeys(badSigner)},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         3 * time.Second,
	}); err == nil {
		_ = c.Close()
		t.Fatal("expected remote-kinit bad pubkey rejection")
	}
	if c, err := ssh.Dial("tcp", srv.Addr, &ssh.ClientConfig{
		User:            "remote-kinit",
		Auth:            []ssh.AuthMethod{ssh.Password(kinitPW)},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         3 * time.Second,
	}); err == nil {
		_ = c.Close()
		t.Fatal("expected remote-kinit password auth rejection")
	}
	if c, err := ssh.Dial("tcp", srv.Addr, &ssh.ClientConfig{
		User:            "remote-kinit",
		Auth:            []ssh.AuthMethod{ssh.Password(alicePW)},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         3 * time.Second,
	}); err == nil {
		_ = c.Close()
		t.Fatal("expected remote-kinit rejection even with alice's valid password")
	}

	runShellAttempt := func(supplied string) (string, error) {
		client, err := ssh.Dial("tcp", srv.Addr, &ssh.ClientConfig{
			User:            "remote-kinit",
			Auth:            []ssh.AuthMethod{ssh.PublicKeys(goodSigner)},
			HostKeyCallback: ssh.InsecureIgnoreHostKey(),
			Timeout:         3 * time.Second,
		})
		if err != nil {
			return "", err
		}
		defer client.Close()

		sess, err := client.NewSession()
		if err != nil {
			return "", err
		}
		defer sess.Close()

		if err := sess.RequestPty("xterm-256color", 24, 80, ssh.TerminalModes{}); err != nil {
			return "", err
		}
		stdin, err := sess.StdinPipe()
		if err != nil {
			return "", err
		}
		stdout, err := sess.StdoutPipe()
		if err != nil {
			return "", err
		}
		if err := sess.Shell(); err != nil {
			return "", err
		}

		// Read until prompt appears.
		var buf bytes.Buffer
		tmp := make([]byte, 256)
		deadline := time.Now().Add(3 * time.Second)
		for !strings.Contains(buf.String(), "Password for alice@EXAMPLE.COM: ") {
			if time.Now().After(deadline) {
				t.Fatalf("timed out waiting for remote kinit prompt, got %q", buf.String())
			}
			n, readErr := stdout.Read(tmp)
			if n > 0 {
				buf.Write(tmp[:n])
			}
			if readErr != nil {
				t.Fatalf("stdout closed before prompt: got %q err=%v", buf.String(), readErr)
			}
		}
		if !strings.Contains(buf.String(), "\x1b]0;kinit\x07") {
			t.Fatalf("expected OSC title sequence in prompt banner, got %q", buf.String())
		}
		if _, err := io.WriteString(stdin, supplied+"\r"); err != nil {
			t.Fatalf("write password failed: %v", err)
		}
		rest, _ := io.ReadAll(stdout)
		buf.Write(rest)
		waitErr := sess.Wait()
		return buf.String(), waitErr
	}

	// 3. Wrong password must deny with non-zero exit status and log event.
	deniedOut, deniedErr := runShellAttempt("wrong-kinit-pw")
	if deniedErr == nil {
		t.Fatalf("expected non-zero exit for wrong remote kinit password, out=%q", deniedOut)
	}
	if !strings.Contains(deniedOut, "TERMVAULT_REMOTE_KINIT_DENIED") {
		t.Fatalf("expected TERMVAULT_REMOTE_KINIT_DENIED, got %q", deniedOut)
	}

	// 4. Right password must succeed with zero exit status.
	okOut, okErr := runShellAttempt(kinitPW)
	if okErr != nil {
		t.Fatalf("expected remote kinit success, got err=%v out=%q", okErr, okOut)
	}
	if !strings.Contains(okOut, "TERMVAULT_REMOTE_KINIT_OK") {
		t.Fatalf("expected TERMVAULT_REMOTE_KINIT_OK, got %q", okOut)
	}

	eventLog := events.String()
	for _, want := range []string{
		"SSH_FIXTURE_REMOTE_KINIT_PROMPTED",
		"SSH_FIXTURE_REMOTE_KINIT_REJECTED",
		"SSH_FIXTURE_REMOTE_KINIT_ACCEPTED",
	} {
		if !strings.Contains(eventLog, want) {
			t.Fatalf("expected event log to contain %q, got %q", want, eventLog)
		}
	}
	if strings.Contains(eventLog, alicePW) || strings.Contains(eventLog, kinitPW) || strings.Contains(okOut, kinitPW) {
		t.Fatal("password leaked in event log or shell output")
	}
}

func TestRunSSHServerRemoteKinitFlagValidation(t *testing.T) {
	dir := t.TempDir()
	pubPath := filepath.Join(dir, "kinit.pub")
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key failed: %v", err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("build signer failed: %v", err)
	}
	if err := os.WriteFile(pubPath, ssh.MarshalAuthorizedKey(signer.PublicKey()), 0o600); err != nil {
		t.Fatalf("write pubPath failed: %v", err)
	}

	var out bytes.Buffer
	err = runSSHServer([]string{
		"--remote-kinit-user", "remote-kinit",
		"--remote-kinit-authorized-key-file", pubPath,
	}, strings.NewReader("alice-pw\n"), &out)
	if err == nil {
		t.Fatal("expected error when --remote-kinit-password-stdin is omitted")
	}

	out.Reset()
	err = runSSHServer([]string{
		"--remote-kinit-user", "remote-kinit",
		"--remote-kinit-authorized-key-file", pubPath,
		"--remote-kinit-password-stdin",
	}, strings.NewReader("alice-pw\n"), &out)
	if err == nil {
		t.Fatal("expected error when second password line is missing on stdin")
	}

	out.Reset()
	err = runSSHServer([]string{
		"--user", "alice",
		"--remote-kinit-user", "alice",
		"--remote-kinit-authorized-key-file", pubPath,
		"--remote-kinit-password-stdin",
	}, strings.NewReader("alice-pw\nkinit-pw\n"), &out)
	if err == nil {
		t.Fatal("expected error when --remote-kinit-user equals --user")
	}
}

func TestSSHServerRemoteKinitPTYEdgeCases(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("build signer: %v", err)
	}

	var events bytes.Buffer
	kinitPW := "synthetic-edge-pw"
	srv, err := startSSHServer(ctx, sshServerConfig{
		ListenAddr:               "127.0.0.1:0",
		User:                     "alice",
		OKBanner:                 "TERMVAULT_SSH_OK",
		Password:                 []byte("synthetic-alice-pw"),
		RemoteKinitUser:          "remote-kinit",
		RemoteKinitAuthorizedKey: signer.PublicKey(),
		RemoteKinitPassword:      []byte(kinitPW),
	}, &events)
	if err != nil {
		t.Fatalf("startSSHServer failed: %v", err)
	}
	defer func() {
		cancel()
		_ = srv.Close()
	}()

	openSession := func() (*ssh.Client, *ssh.Session, io.WriteCloser, io.Reader) {
		client, err := ssh.Dial("tcp", srv.Addr, &ssh.ClientConfig{
			User:            "remote-kinit",
			Auth:            []ssh.AuthMethod{ssh.PublicKeys(signer)},
			HostKeyCallback: ssh.InsecureIgnoreHostKey(),
			Timeout:         3 * time.Second,
		})
		if err != nil {
			t.Fatalf("dial failed: %v", err)
		}
		sess, err := client.NewSession()
		if err != nil {
			_ = client.Close()
			t.Fatalf("NewSession failed: %v", err)
		}
		if err := sess.RequestPty("xterm-256color", 24, 80, ssh.TerminalModes{}); err != nil {
			_ = sess.Close()
			_ = client.Close()
			t.Fatalf("RequestPty failed: %v", err)
		}
		stdin, err := sess.StdinPipe()
		if err != nil {
			t.Fatalf("StdinPipe failed: %v", err)
		}
		stdout, err := sess.StdoutPipe()
		if err != nil {
			t.Fatalf("StdoutPipe failed: %v", err)
		}
		if err := sess.Shell(); err != nil {
			t.Fatalf("Shell failed: %v", err)
		}
		var buf bytes.Buffer
		tmp := make([]byte, 128)
		for !strings.Contains(buf.String(), "Password for alice@EXAMPLE.COM: ") {
			n, rerr := stdout.Read(tmp)
			if n > 0 {
				buf.Write(tmp[:n])
			}
			if rerr != nil {
				t.Fatalf("prompt read failed: %v", rerr)
			}
		}
		return client, sess, stdin, stdout
	}

	// LF + backspace (\x7f and \x08) must resolve to the exact password.
	c, s, in, out := openSession()
	_, _ = io.WriteString(in, kinitPW+"X\x7fY\x08\n")
	rest, _ := io.ReadAll(out)
	err = s.Wait()
	_ = s.Close()
	_ = c.Close()
	if err != nil || !strings.Contains(string(rest), "TERMVAULT_REMOTE_KINIT_OK") {
		t.Fatalf("expected LF+backspace success, got out=%q err=%v", string(rest), err)
	}

	// Ctrl-C must reject with exit status 130.
	c, s, in, out = openSession()
	_, _ = io.WriteString(in, "abc\x03")
	rest, _ = io.ReadAll(out)
	err = s.Wait()
	_ = s.Close()
	_ = c.Close()
	var exitErr *ssh.ExitError
	if err == nil || !strings.Contains(string(rest), "TERMVAULT_REMOTE_KINIT_DENIED") {
		t.Fatalf("expected Ctrl-C denial, got out=%q err=%v", string(rest), err)
	}
	if ok := asExitError(err, &exitErr); ok && exitErr.ExitStatus() != 130 {
		t.Fatalf("expected exit 130 on Ctrl-C, got %d", exitErr.ExitStatus())
	}

	// EOF before newline must reject.
	c, s, in, out = openSession()
	_, _ = io.WriteString(in, kinitPW)
	_ = in.Close()
	rest, _ = io.ReadAll(out)
	err = s.Wait()
	_ = s.Close()
	_ = c.Close()
	if err == nil || !strings.Contains(string(rest), "TERMVAULT_REMOTE_KINIT_DENIED") {
		t.Fatalf("expected EOF denial, got out=%q err=%v", string(rest), err)
	}

	// Overlong input (> maxSecretLineBytes) must reject immediately without truncation.
	c, s, in, out = openSession()
	_, _ = io.WriteString(in, strings.Repeat("a", maxSecretLineBytes+1)+"\n")
	rest, _ = io.ReadAll(out)
	err = s.Wait()
	_ = s.Close()
	_ = c.Close()
	if err == nil || !strings.Contains(string(rest), "TERMVAULT_REMOTE_KINIT_DENIED") {
		t.Fatalf("expected overlong denial, got out=%q err=%v", string(rest), err)
	}
}

func asExitError(err error, target **ssh.ExitError) bool {
	if e, ok := err.(*ssh.ExitError); ok {
		*target = e
		return true
	}
	return false
}

func TestSSHServerShutdownWhileRemoteKinitActive(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("build signer: %v", err)
	}

	var events bytes.Buffer
	srv, err := startSSHServer(ctx, sshServerConfig{
		ListenAddr:               "127.0.0.1:0",
		User:                     "alice",
		OKBanner:                 "TERMVAULT_SSH_OK",
		Password:                 []byte("synthetic-alice-pw"),
		RemoteKinitUser:          "remote-kinit",
		RemoteKinitAuthorizedKey: signer.PublicKey(),
		RemoteKinitPassword:      []byte("synthetic-kinit-pw"),
	}, &events)
	if err != nil {
		t.Fatalf("startSSHServer failed: %v", err)
	}

	client, err := ssh.Dial("tcp", srv.Addr, &ssh.ClientConfig{
		User:            "remote-kinit",
		Auth:            []ssh.AuthMethod{ssh.PublicKeys(signer)},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         3 * time.Second,
	})
	if err != nil {
		_ = srv.Close()
		t.Fatalf("dial failed: %v", err)
	}
	defer client.Close()

	sess, err := client.NewSession()
	if err != nil {
		_ = srv.Close()
		t.Fatalf("NewSession failed: %v", err)
	}
	defer sess.Close()
	if err := sess.RequestPty("xterm-256color", 24, 80, ssh.TerminalModes{}); err != nil {
		_ = srv.Close()
		t.Fatalf("RequestPty failed: %v", err)
	}
	stdin, err := sess.StdinPipe()
	if err != nil {
		_ = srv.Close()
		t.Fatalf("StdinPipe failed: %v", err)
	}
	stdout, err := sess.StdoutPipe()
	if err != nil {
		_ = srv.Close()
		t.Fatalf("StdoutPipe failed: %v", err)
	}
	if err := sess.Shell(); err != nil {
		_ = srv.Close()
		t.Fatalf("Shell failed: %v", err)
	}
	tmp := make([]byte, 128)
	var buf bytes.Buffer
	for !strings.Contains(buf.String(), "Password for alice@EXAMPLE.COM: ") {
		n, rerr := stdout.Read(tmp)
		if n > 0 {
			buf.Write(tmp[:n])
		}
		if rerr != nil {
			_ = srv.Close()
			t.Fatalf("prompt read failed: %v", rerr)
		}
	}

	// Send password concurrently with server shutdown to verify -race safety.
	go func() {
		_, _ = io.WriteString(stdin, "synthetic-kinit-pw\r")
	}()
	cancel()
	if err := srv.Close(); err != nil {
		t.Fatalf("server Close failed: %v", err)
	}
}
