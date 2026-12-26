package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/tobischo/gokeepasslib/v3"
	w "github.com/tobischo/gokeepasslib/v3/wrappers"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"

	"github.com/khalily/termvault/core/internal/kdbx"
	"github.com/khalily/termvault/core/internal/mem"
	"github.com/khalily/termvault/core/internal/sshagent"
)

type sshKeySpec struct {
	KeyType          string `json:"keyType"`
	Comment          string `json:"comment"`
	Passphrase       string `json:"passphrase"`
	AttachmentName   string `json:"attachmentName"`
	AddAtOpen        bool   `json:"addAtOpen"`
	RemoveAtClose    bool   `json:"removeAtClose"`
	ConfirmBeforeUse bool   `json:"confirmBeforeUse"`
}

type vaultSpec struct {
	DatabaseName   string      `json:"databaseName"`
	MasterPassword string      `json:"masterPassword"`
	Entries        []entrySpec `json:"entries"`
}

type entrySpec struct {
	Title            string      `json:"title"`
	Username         string      `json:"username"`
	Password         string      `json:"password"`
	URL              string      `json:"url"`
	Tags             []string    `json:"tags"`
	Notes            string      `json:"notes"`
	OTP              string      `json:"otp"`
	AutoTypeSequence string      `json:"autoTypeSequence"`
	Favorite         bool        `json:"favorite"`
	InRecycleBin     bool        `json:"inRecycleBin"`
	SSHKey           *sshKeySpec `json:"sshKey"`
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: tv-e2e-fixture <create-vault|ssh-server|generate-ephemeral-key|ssh-agent-sign> [flags]")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "create-vault":
		if err := runCreateVault(os.Args[2:], os.Stdin, os.Stdout); err != nil {
			log.Fatalf("[tv-e2e-fixture] create-vault failed: %v", err)
		}
	case "ssh-server":
		if err := runSSHServer(os.Args[2:], os.Stdin, os.Stdout); err != nil {
			log.Fatalf("[tv-e2e-fixture] ssh-server failed: %v", err)
		}
	case "generate-ephemeral-key":
		if err := runGenerateEphemeralKey(os.Args[2:], os.Stdout); err != nil {
			log.Fatalf("[tv-e2e-fixture] generate-ephemeral-key failed: %v", err)
		}
	case "ssh-agent-sign":
		if err := runSSHAgentSign(os.Args[2:], os.Stdout); err != nil {
			log.Fatalf("[tv-e2e-fixture] ssh-agent-sign failed: %v", err)
		}
	default:
		fmt.Fprintf(os.Stderr, "unknown subcommand %q (expected create-vault, ssh-server, generate-ephemeral-key, or ssh-agent-sign)\n", os.Args[1])
		os.Exit(2)
	}
}

func runCreateVault(args []string, stdin io.Reader, stdout io.Writer) error {
	fs := flag.NewFlagSet("create-vault", flag.ContinueOnError)
	output := fs.String("output", "", "destination path for synthetic KDBX 4.0 file")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*output) == "" {
		return errors.New("--output is required")
	}

	raw, err := io.ReadAll(stdin)
	defer mem.ZeroBytes(raw)
	if err != nil {
		return fmt.Errorf("read vault spec from stdin: %w", err)
	}

	var spec vaultSpec
	if err := json.Unmarshal(raw, &spec); err != nil {
		return fmt.Errorf("decode vault spec JSON: %w", err)
	}
	count, err := createVault(*output, spec)
	if err != nil {
		return err
	}
	fmt.Fprintf(stdout, "created %d entries at %s\n", count, *output)
	return nil
}

func createVault(outputPath string, spec vaultSpec) (int, error) {
	masterBytes := []byte(spec.MasterPassword)
	defer mem.ZeroBytes(masterBytes)
	if len(masterBytes) == 0 {
		return 0, errors.New("masterPassword is required")
	}

	dbName := strings.TrimSpace(spec.DatabaseName)
	if dbName == "" {
		dbName = "TermVaultE2E"
	}

	db := gokeepasslib.NewDatabase(gokeepasslib.WithDatabaseKDBXVersion40())
	db.Credentials = gokeepasslib.NewPasswordCredentials(string(masterBytes))
	db.Content.Meta.DatabaseName = dbName
	db.Content.Meta.RecycleBinEnabled = w.NewBoolWrapper(true)

	root := gokeepasslib.NewGroup()
	root.Name = "Root"
	db.Content.Root = &gokeepasslib.RootData{Groups: []gokeepasslib.Group{root}}
	if err := db.LockProtectedEntries(); err != nil {
		return 0, fmt.Errorf("lock protected entries: %w", err)
	}

	if err := os.MkdirAll(filepath.Dir(outputPath), 0o700); err != nil {
		return 0, fmt.Errorf("create output directory: %w", err)
	}

	tmpPath := outputPath + ".tmp"
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return 0, fmt.Errorf("open temp vault file: %w", err)
	}
	if err := gokeepasslib.NewEncoder(f).Encode(db); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return 0, fmt.Errorf("encode kdbx: %w", err)
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return 0, fmt.Errorf("close temp vault file: %w", err)
	}
	if err := os.Rename(tmpPath, outputPath); err != nil {
		_ = os.Remove(tmpPath)
		return 0, fmt.Errorf("commit vault file: %w", err)
	}

	store := kdbx.NewVaultStore()
	if err := store.Open(outputPath, string(masterBytes), ""); err != nil {
		return 0, fmt.Errorf("reopen synthetic vault: %w", err)
	}
	defer store.Lock()

	for i, item := range spec.Entries {
		title := strings.TrimSpace(item.Title)
		if title == "" {
			return 0, fmt.Errorf("entry[%d]: title is required", i)
		}
		var sum kdbx.EntrySummary
		if item.SSHKey != nil {
			keyType := strings.TrimSpace(item.SSHKey.KeyType)
			if keyType == "" {
				keyType = "ed25519"
			}
			comment := strings.TrimSpace(item.SSHKey.Comment)
			if comment == "" {
				comment = title
			}
			pair, err := sshagent.GenerateKeyPair(keyType, comment, item.SSHKey.Passphrase)
			if err != nil {
				return 0, fmt.Errorf("entry[%d] generate SSH key: %w", i, err)
			}
			sum, err = store.UpsertSSHKeyEntry(kdbx.UpsertSSHKeyInput{
				Title:            title,
				Username:         item.Username,
				URL:              item.URL,
				Notes:            item.Notes,
				Tags:             item.Tags,
				AttachmentName:   item.SSHKey.AttachmentName,
				PrivateKeyPEM:    pair.PrivateKeyPEM,
				Passphrase:       item.SSHKey.Passphrase,
				Favorite:         item.Favorite,
				AddAtOpen:        item.SSHKey.AddAtOpen,
				RemoveAtClose:    item.SSHKey.RemoveAtClose,
				ConfirmBeforeUse: item.SSHKey.ConfirmBeforeUse,
			})
			mem.ZeroBytes(pair.PrivateKeyPEM)
			if err != nil {
				return 0, fmt.Errorf("entry[%d] upsert SSH key: %w", i, err)
			}
		} else {
			pwBytes := []byte(item.Password)
			sum, err = store.UpsertPasswordEntry(kdbx.UpsertPasswordInput{
				Title:            title,
				Username:         item.Username,
				Password:         string(pwBytes),
				URL:              item.URL,
				Notes:            item.Notes,
				Tags:             item.Tags,
				TOTPURI:          item.OTP,
				AutoTypeSequence: item.AutoTypeSequence,
				Favorite:         item.Favorite,
			})
			mem.ZeroBytes(pwBytes)
			if err != nil {
				return 0, fmt.Errorf("entry[%d] upsert password: %w", i, err)
			}
		}
		if item.InRecycleBin {
			if err := store.DeleteEntry(sum.UUID); err != nil {
				return 0, fmt.Errorf("entry[%d] move to recycle bin: %w", i, err)
			}
		}
	}

	if err := store.SaveAtomic(""); err != nil {
		return 0, fmt.Errorf("save synthetic vault: %w", err)
	}
	ext := filepath.Ext(outputPath)
	stem := strings.TrimSuffix(filepath.Base(outputPath), ext)
	_ = os.Remove(filepath.Join(filepath.Dir(outputPath), stem+".old"+ext))
	return len(spec.Entries), nil
}

type sshServerConfig struct {
	ListenAddr               string
	User                     string
	Timeout                  time.Duration
	OKBanner                 string
	ReadyFile                string
	Password                 []byte
	RemoteKinitUser          string
	RemoteKinitAuthorizedKey ssh.PublicKey
	RemoteKinitPassword      []byte
}

const maxSecretLineBytes = 4096

type runningSSHServer struct {
	Addr           string
	Port           int
	HostKey        string
	listener       net.Listener
	shutdownCancel context.CancelFunc
	done           chan struct{}
}

func (s *runningSSHServer) Close() error {
	if s.shutdownCancel != nil {
		s.shutdownCancel()
	}
	err := s.listener.Close()
	<-s.done
	return err
}

func readSecretLine(r io.Reader, maxLen int) ([]byte, error) {
	buf := make([]byte, maxLen)
	one := make([]byte, 1)
	defer mem.ZeroBytes(one)
	length := 0
	for {
		n, err := r.Read(one)
		if n > 0 {
			b := one[0]
			one[0] = 0
			if b == '\n' {
				break
			}
			if length >= maxLen {
				mem.ZeroBytes(buf)
				return nil, fmt.Errorf("secret input exceeds %d bytes", maxLen)
			}
			buf[length] = b
			length++
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				break
			}
			mem.ZeroBytes(buf)
			return nil, err
		}
	}
	for length > 0 && buf[length-1] == '\r' {
		buf[length-1] = 0
		length--
	}
	return buf[:length], nil
}

func runSSHServer(args []string, stdin io.Reader, stdout io.Writer) error {
	fs := flag.NewFlagSet("ssh-server", flag.ContinueOnError)
	listenAddr := fs.String("listen", "127.0.0.1:0", "listen address")
	user := fs.String("user", "alice", "expected SSH username")
	timeout := fs.Duration("timeout", 12*time.Minute, "server auto-shutdown timeout")
	okBanner := fs.String("ok-banner", "TERMVAULT_SSH_OK", "banner printed on exec channel")
	readyFile := fs.String("ready-file", "", "optional path to write SSH_FIXTURE_READY line atomically")
	remoteKinitUser := fs.String("remote-kinit-user", "", "optional pubkey user for simulated remote kinit PTY prompt")
	remoteKinitAuthKeyFile := fs.String("remote-kinit-authorized-key-file", "", "authorized public key file for --remote-kinit-user")
	remoteKinitPwStdin := fs.Bool("remote-kinit-password-stdin", false, "read second password line from stdin for --remote-kinit-user")
	if err := fs.Parse(args); err != nil {
		return err
	}

	rkUser := strings.TrimSpace(*remoteKinitUser)
	rkKeyFile := strings.TrimSpace(*remoteKinitAuthKeyFile)
	anyRemote := rkUser != "" || rkKeyFile != "" || *remoteKinitPwStdin
	var rkPubKey ssh.PublicKey
	if anyRemote {
		if rkUser == "" || rkKeyFile == "" || !*remoteKinitPwStdin {
			return errors.New("--remote-kinit-user, --remote-kinit-authorized-key-file, and --remote-kinit-password-stdin must all be provided together")
		}
		if rkUser == strings.TrimSpace(*user) {
			return fmt.Errorf("--remote-kinit-user %q must differ from --user %q", rkUser, strings.TrimSpace(*user))
		}
		pubBytes, err := os.ReadFile(rkKeyFile)
		if err != nil {
			return fmt.Errorf("read remote kinit authorized key %s: %w", rkKeyFile, err)
		}
		parsedKey, _, _, _, err := ssh.ParseAuthorizedKey(pubBytes)
		if err != nil {
			return fmt.Errorf("parse remote kinit authorized key %s: %w", rkKeyFile, err)
		}
		rkPubKey = parsedKey
	}

	pw, err := readSecretLine(stdin, maxSecretLineBytes)
	defer mem.ZeroBytes(pw)
	if err != nil {
		return fmt.Errorf("read expected password from stdin: %w", err)
	}
	if len(pw) == 0 {
		return errors.New("expected non-empty password on stdin")
	}

	var rkPW []byte
	if anyRemote {
		rkPW, err = readSecretLine(stdin, maxSecretLineBytes)
		defer mem.ZeroBytes(rkPW)
		if err != nil {
			return fmt.Errorf("read remote kinit password from stdin: %w", err)
		}
		if len(rkPW) == 0 {
			return errors.New("expected non-empty second password line on stdin for --remote-kinit-password-stdin")
		}
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if *timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, *timeout)
		defer cancel()
	}

	srv, err := startSSHServer(ctx, sshServerConfig{
		ListenAddr:               *listenAddr,
		User:                     *user,
		Timeout:                  *timeout,
		OKBanner:                 *okBanner,
		ReadyFile:                *readyFile,
		Password:                 pw,
		RemoteKinitUser:          rkUser,
		RemoteKinitAuthorizedKey: rkPubKey,
		RemoteKinitPassword:      rkPW,
	}, stdout)
	if err != nil {
		return err
	}

	readyLine := fmt.Sprintf("SSH_FIXTURE_READY %d %s", srv.Port, srv.HostKey)
	if *readyFile != "" {
		if err := writeAtomic(*readyFile, []byte(readyLine), 0o600); err != nil {
			_ = srv.Close()
			return fmt.Errorf("write ready file %s: %w", *readyFile, err)
		}
	}
	_, _ = fmt.Fprint(stdout, readyLine)
	if f, ok := stdout.(*os.File); ok {
		_ = f.Sync()
	}

	<-srv.done
	return nil
}

func writeAtomic(path string, data []byte, perm os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, perm); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

func startSSHServer(ctx context.Context, cfg sshServerConfig, eventOut io.Writer) (*runningSSHServer, error) {
	expected := append([]byte(nil), cfg.Password...)
	expectedRemoteKinit := append([]byte(nil), cfg.RemoteKinitPassword...)
	baseUser := strings.TrimSpace(cfg.User)
	rkUser := strings.TrimSpace(cfg.RemoteKinitUser)
	if rkUser != "" && rkUser == baseUser {
		mem.ZeroBytes(expected)
		mem.ZeroBytes(expectedRemoteKinit)
		return nil, fmt.Errorf("remote kinit user %q must differ from SSH user %q", rkUser, baseUser)
	}

	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		mem.ZeroBytes(expected)
		mem.ZeroBytes(expectedRemoteKinit)
		return nil, fmt.Errorf("generate ephemeral ed25519 host key: %w", err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		mem.ZeroBytes(expected)
		mem.ZeroBytes(expectedRemoteKinit)
		return nil, fmt.Errorf("build SSH host signer: %w", err)
	}

	maxAuthTries := 1
	if rkUser != "" {
		if cfg.RemoteKinitAuthorizedKey == nil || len(expectedRemoteKinit) == 0 {
			mem.ZeroBytes(expected)
			mem.ZeroBytes(expectedRemoteKinit)
			return nil, errors.New("remote kinit user requires authorized key and password")
		}
		maxAuthTries = 3
	}

	var eventMu sync.Mutex
	emitEvent := func(msg string) {
		eventMu.Lock()
		_, _ = fmt.Fprintln(eventOut, msg)
		eventMu.Unlock()
	}

	sshCfg := &ssh.ServerConfig{
		MaxAuthTries: maxAuthTries,
		PasswordCallback: func(meta ssh.ConnMetadata, supplied []byte) (*ssh.Permissions, error) {
			if meta.User() != baseUser || subtle.ConstantTimeCompare(expected, supplied) != 1 {
				emitEvent("SSH_FIXTURE_PASSWORD_REJECTED")
				return nil, errors.New("synthetic authentication failed")
			}
			emitEvent("SSH_FIXTURE_PASSWORD_ACCEPTED")
			return nil, nil
		},
	}
	if rkUser != "" {
		expectedPubWire := cfg.RemoteKinitAuthorizedKey.Marshal()
		sshCfg.PublicKeyCallback = func(meta ssh.ConnMetadata, pub ssh.PublicKey) (*ssh.Permissions, error) {
			if meta.User() != rkUser || subtle.ConstantTimeCompare(expectedPubWire, pub.Marshal()) != 1 {
				emitEvent("SSH_FIXTURE_REMOTE_KINIT_PUBKEY_REJECTED")
				return nil, errors.New("synthetic public key authentication failed")
			}
			return &ssh.Permissions{Extensions: map[string]string{"mode": "remote-kinit"}}, nil
		}
	}
	sshCfg.AddHostKey(signer)

	ln, err := net.Listen("tcp4", cfg.ListenAddr)
	if err != nil {
		mem.ZeroBytes(expected)
		mem.ZeroBytes(expectedRemoteKinit)
		return nil, fmt.Errorf("listen on %s: %w", cfg.ListenAddr, err)
	}
	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		mem.ZeroBytes(expected)
		mem.ZeroBytes(expectedRemoteKinit)
		return nil, fmt.Errorf("unexpected listener address type %T", ln.Addr())
	}

	shutdownCtx, shutdownCancel := context.WithCancel(ctx)
	var (
		connMu      sync.Mutex
		activeConns = make(map[net.Conn]struct{})
		closed      bool
		wg          sync.WaitGroup
	)
	closeAllConns := func() {
		connMu.Lock()
		closed = true
		toClose := make([]net.Conn, 0, len(activeConns))
		for c := range activeConns {
			toClose = append(toClose, c)
		}
		connMu.Unlock()
		for _, c := range toClose {
			_ = c.Close()
		}
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		defer shutdownCancel()
		go func() {
			<-shutdownCtx.Done()
			_ = ln.Close()
			closeAllConns()
		}()
		for {
			conn, err := ln.Accept()
			if err != nil {
				break
			}
			connMu.Lock()
			if closed {
				connMu.Unlock()
				_ = conn.Close()
				break
			}
			activeConns[conn] = struct{}{}
			wg.Add(1)
			connMu.Unlock()
			go func(c net.Conn) {
				defer func() {
					connMu.Lock()
					delete(activeConns, c)
					connMu.Unlock()
					wg.Done()
				}()
				handleSSHConn(c, sshCfg, cfg.OKBanner, expectedRemoteKinit, emitEvent)
			}(conn)
		}
		closeAllConns()
		wg.Wait()
		mem.ZeroBytes(expected)
		mem.ZeroBytes(expectedRemoteKinit)
	}()

	hostKey := string(ssh.MarshalAuthorizedKey(signer.PublicKey()))
	if !strings.HasSuffix(hostKey, "\n") {
		hostKey += "\n"
	}

	return &runningSSHServer{
		Addr:           ln.Addr().String(),
		Port:           tcpAddr.Port,
		HostKey:        hostKey,
		listener:       ln,
		shutdownCancel: shutdownCancel,
		done:           done,
	}, nil
}

func runGenerateEphemeralKey(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("generate-ephemeral-key", flag.ContinueOnError)
	output := fs.String("output", "", "destination path for ephemeral Ed25519 private key (0600)")
	comment := fs.String("comment", "e2e-ephemeral@example.com", "key comment")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*output) == "" {
		return errors.New("--output is required")
	}

	pair, err := sshagent.GenerateKeyPair("ed25519", *comment, "")
	if err != nil {
		return err
	}
	defer mem.ZeroBytes(pair.PrivateKeyPEM)

	if err := writeAtomic(*output, pair.PrivateKeyPEM, 0o600); err != nil {
		return fmt.Errorf("write ephemeral key %s: %w", *output, err)
	}
	_, err = fmt.Fprintf(stdout, "EPHEMERAL_KEY_READY %s\n", pair.Fingerprint)
	return err
}

type sshSignResult struct {
	OK          bool   `json:"ok"`
	Fingerprint string `json:"fingerprint,omitempty"`
	Format      string `json:"format,omitempty"`
	Comment     string `json:"comment,omitempty"`
	Error       string `json:"error,omitempty"`
}

func writeSignResult(path string, res sshSignResult, stdout io.Writer) {
	raw, _ := json.Marshal(res)
	if strings.TrimSpace(path) != "" {
		_ = writeAtomic(path, append(raw, '\n'), 0o600)
	}
	_, _ = fmt.Fprintln(stdout, string(raw))
}

func normalizeKeyName(s string) string {
	low := strings.ToLower(strings.TrimSpace(s))
	low = strings.TrimPrefix(low, "id_")
	return strings.ReplaceAll(low, "-", "_")
}

func matchAgentKey(keys []*agent.Key, target string) *agent.Key {
	if len(keys) == 0 {
		return nil
	}
	clean := strings.TrimSpace(target)
	if clean == "" {
		return keys[0]
	}
	normTarget := normalizeKeyName(clean)
	for _, k := range keys {
		if normalizeKeyName(k.Comment) == normTarget {
			return k
		}
	}
	for _, k := range keys {
		if strings.Contains(normalizeKeyName(k.Comment), normTarget) {
			return k
		}
	}
	return nil
}

func runSSHAgentSign(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("ssh-agent-sign", flag.ContinueOnError)
	sockPath := fs.String("socket", "", "SSH agent Unix socket path")
	keyTitle := fs.String("key-title", "", "target key title or comment substring")
	timeout := fs.Duration("timeout", 20*time.Second, "signing timeout")
	resultFile := fs.String("result-file", "", "optional path to write JSON sign result atomically")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*sockPath) == "" {
		err := errors.New("--socket is required")
		writeSignResult(*resultFile, sshSignResult{OK: false, Error: err.Error()}, stdout)
		return err
	}

	conn, err := net.DialTimeout("unix", *sockPath, 5*time.Second)
	if err != nil {
		writeSignResult(*resultFile, sshSignResult{OK: false, Error: err.Error()}, stdout)
		return fmt.Errorf("dial ssh-agent socket %s: %w", *sockPath, err)
	}
	defer conn.Close()
	if *timeout > 0 {
		_ = conn.SetDeadline(time.Now().Add(*timeout))
	}

	client := agent.NewClient(conn)
	keys, err := client.List()
	if err != nil {
		writeSignResult(*resultFile, sshSignResult{OK: false, Error: err.Error()}, stdout)
		return fmt.Errorf("agent list failed: %w", err)
	}
	selected := matchAgentKey(keys, *keyTitle)
	if selected == nil {
		err := fmt.Errorf("key matching %q not found in agent (%d keys)", *keyTitle, len(keys))
		writeSignResult(*resultFile, sshSignResult{OK: false, Error: err.Error()}, stdout)
		return err
	}

	pubKey, err := ssh.ParsePublicKey(selected.Blob)
	if err != nil {
		writeSignResult(*resultFile, sshSignResult{OK: false, Error: err.Error()}, stdout)
		return fmt.Errorf("parse agent public key: %w", err)
	}
	fp := ssh.FingerprintSHA256(pubKey)

	challenge := make([]byte, 32)
	if _, err := rand.Read(challenge); err != nil {
		writeSignResult(*resultFile, sshSignResult{OK: false, Fingerprint: fp, Error: err.Error()}, stdout)
		return fmt.Errorf("generate challenge: %w", err)
	}

	sig, err := client.Sign(selected, challenge)
	if err != nil {
		writeSignResult(*resultFile, sshSignResult{
			OK:          false,
			Fingerprint: fp,
			Format:      pubKey.Type(),
			Comment:     selected.Comment,
			Error:       err.Error(),
		}, stdout)
		return fmt.Errorf("agent sign failed: %w", err)
	}
	if err := pubKey.Verify(challenge, sig); err != nil {
		writeSignResult(*resultFile, sshSignResult{
			OK:          false,
			Fingerprint: fp,
			Format:      pubKey.Type(),
			Comment:     selected.Comment,
			Error:       err.Error(),
		}, stdout)
		return fmt.Errorf("signature verification failed: %w", err)
	}

	writeSignResult(*resultFile, sshSignResult{
		OK:          true,
		Fingerprint: fp,
		Format:      pubKey.Type(),
		Comment:     selected.Comment,
	}, stdout)
	return nil
}

func handleSSHConn(raw net.Conn, cfg *ssh.ServerConfig, okBanner string, expectedRemoteKinit []byte, emitEvent func(string)) {
	defer raw.Close()
	_ = raw.SetDeadline(time.Now().Add(5 * time.Minute))
	conn, channels, requests, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		return
	}
	defer conn.Close()
	go ssh.DiscardRequests(requests)

	isRemoteKinit := conn.Permissions != nil && conn.Permissions.Extensions["mode"] == "remote-kinit"

	for newChan := range channels {
		if newChan.ChannelType() != "session" {
			_ = newChan.Reject(ssh.UnknownChannelType, "session only")
			continue
		}
		session, chReqs, err := newChan.Accept()
		if err != nil {
			return
		}
		func() {
			defer session.Close()
			if !isRemoteKinit {
				for req := range chReqs {
					_ = req.Reply(req.Type == "exec", nil)
					if req.Type == "exec" {
						_, _ = fmt.Fprintln(session, okBanner)
						_, _ = session.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{0}))
						return
					}
				}
				return
			}

			for req := range chReqs {
				switch req.Type {
				case "pty-req", "window-change", "env":
					if req.WantReply {
						_ = req.Reply(true, nil)
					}
				case "shell":
					if req.WantReply {
						_ = req.Reply(true, nil)
					}
					go func() {
						for extra := range chReqs {
							if extra.WantReply {
								_ = extra.Reply(extra.Type == "window-change" || extra.Type == "env" || extra.Type == "pty-req", nil)
							}
						}
					}()
					handleRemoteKinitShell(session, expectedRemoteKinit, emitEvent)
					return
				default:
					if req.WantReply {
						_ = req.Reply(false, nil)
					}
				}
			}
		}()
	}
}

func handleRemoteKinitShell(session ssh.Channel, expected []byte, emitEvent func(string)) {
	_, _ = io.WriteString(session, "\x1b]0;kinit\x07\r\nPassword for alice@EXAMPLE.COM: ")
	emitEvent("SSH_FIXTURE_REMOTE_KINIT_PROMPTED")

	supplied := make([]byte, maxSecretLineBytes)
	defer mem.ZeroBytes(supplied)
	one := make([]byte, 1)
	defer mem.ZeroBytes(one)
	length := 0
	for {
		n, err := session.Read(one)
		if n > 0 {
			b := one[0]
			one[0] = 0
			if b == 0x03 { // Ctrl-C
				_, _ = io.WriteString(session, "\r\nTERMVAULT_REMOTE_KINIT_DENIED\r\n")
				emitEvent("SSH_FIXTURE_REMOTE_KINIT_REJECTED")
				_, _ = session.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{130}))
				return
			}
			if b == '\r' || b == '\n' {
				break
			}
			if b == 0x7f || b == 0x08 {
				if length > 0 {
					length--
					supplied[length] = 0
				}
				continue
			}
			if length >= maxSecretLineBytes {
				_, _ = io.WriteString(session, "\r\nTERMVAULT_REMOTE_KINIT_DENIED\r\n")
				emitEvent("SSH_FIXTURE_REMOTE_KINIT_REJECTED")
				_, _ = session.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{1}))
				return
			}
			supplied[length] = b
			length++
		}
		if err != nil {
			_, _ = io.WriteString(session, "\r\nTERMVAULT_REMOTE_KINIT_DENIED\r\n")
			emitEvent("SSH_FIXTURE_REMOTE_KINIT_REJECTED")
			_, _ = session.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{1}))
			return
		}
	}

	for length > 0 && supplied[length-1] == '\r' {
		length--
		supplied[length] = 0
	}
	if len(expected) > 0 && subtle.ConstantTimeCompare(expected, supplied[:length]) == 1 {
		_, _ = io.WriteString(session, "\r\nTERMVAULT_REMOTE_KINIT_OK\r\n")
		emitEvent("SSH_FIXTURE_REMOTE_KINIT_ACCEPTED")
		_, _ = session.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{0}))
		return
	}
	_, _ = io.WriteString(session, "\r\nTERMVAULT_REMOTE_KINIT_DENIED\r\n")
	emitEvent("SSH_FIXTURE_REMOTE_KINIT_REJECTED")
	_, _ = session.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{1}))
}
