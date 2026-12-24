package main

import (
	"bufio"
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
	"syscall"
	"time"

	"github.com/tobischo/gokeepasslib/v3"
	w "github.com/tobischo/gokeepasslib/v3/wrappers"
	"golang.org/x/crypto/ssh"

	"termvault/core/internal/mem"
)

type vaultSpec struct {
	DatabaseName   string      `json:"databaseName"`
	MasterPassword string      `json:"masterPassword"`
	Entries        []entrySpec `json:"entries"`
}

type entrySpec struct {
	Title            string   `json:"title"`
	Username         string   `json:"username"`
	Password         string   `json:"password"`
	URL              string   `json:"url"`
	Tags             []string `json:"tags"`
	Notes            string   `json:"notes"`
	OTP              string   `json:"otp"`
	AutoTypeSequence string   `json:"autoTypeSequence"`
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: tv-e2e-fixture <create-vault|ssh-server> [flags]")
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
	default:
		fmt.Fprintf(os.Stderr, "unknown subcommand %q (expected create-vault or ssh-server)\n", os.Args[1])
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

	for i, item := range spec.Entries {
		title := strings.TrimSpace(item.Title)
		if title == "" {
			return 0, fmt.Errorf("entry[%d]: title is required", i)
		}
		pwBytes := []byte(item.Password)
		entry := gokeepasslib.NewEntry()
		if len(item.Tags) > 0 {
			entry.Tags = strings.Join(item.Tags, ";")
		}
		entry.Values = []gokeepasslib.ValueData{
			{Key: "Title", Value: gokeepasslib.V{Content: title}},
			{Key: "UserName", Value: gokeepasslib.V{Content: item.Username}},
			{Key: "Password", Value: gokeepasslib.V{Content: string(pwBytes), Protected: w.NewBoolWrapper(true)}},
			{Key: "URL", Value: gokeepasslib.V{Content: item.URL}},
			{Key: "Notes", Value: gokeepasslib.V{Content: item.Notes}},
		}
		mem.ZeroBytes(pwBytes)

		if strings.TrimSpace(item.OTP) != "" {
			otpBytes := []byte(item.OTP)
			entry.Values = append(entry.Values, gokeepasslib.ValueData{
				Key:   "otp",
				Value: gokeepasslib.V{Content: string(otpBytes), Protected: w.NewBoolWrapper(true)},
			})
			mem.ZeroBytes(otpBytes)
		}
		if strings.TrimSpace(item.AutoTypeSequence) != "" {
			entry.AutoType.Enabled = w.NewBoolWrapper(true)
			entry.AutoType.DefaultSequence = item.AutoTypeSequence
		}
		root.Entries = append(root.Entries, entry)
	}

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
	return len(spec.Entries), nil
}

type sshServerConfig struct {
	ListenAddr string
	User       string
	Timeout    time.Duration
	OKBanner   string
	ReadyFile  string
	Password   []byte
}

type runningSSHServer struct {
	Addr     string
	Port     int
	HostKey  string
	listener net.Listener
	done     chan struct{}
}

func (s *runningSSHServer) Close() error {
	err := s.listener.Close()
	<-s.done
	return err
}

func runSSHServer(args []string, stdin io.Reader, stdout io.Writer) error {
	fs := flag.NewFlagSet("ssh-server", flag.ContinueOnError)
	listenAddr := fs.String("listen", "127.0.0.1:0", "listen address")
	user := fs.String("user", "alice", "expected SSH username")
	timeout := fs.Duration("timeout", 12*time.Minute, "server auto-shutdown timeout")
	okBanner := fs.String("ok-banner", "TERMVAULT_SSH_OK", "banner printed on exec channel")
	readyFile := fs.String("ready-file", "", "optional path to write SSH_FIXTURE_READY line atomically")
	if err := fs.Parse(args); err != nil {
		return err
	}

	line, err := bufio.NewReader(stdin).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return fmt.Errorf("read expected password from stdin: %w", err)
	}
	pw := []byte(strings.TrimRight(line, "\r\n"))
	defer mem.ZeroBytes(pw)
	if len(pw) == 0 {
		return errors.New("expected non-empty password on stdin")
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if *timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, *timeout)
		defer cancel()
	}

	srv, err := startSSHServer(ctx, sshServerConfig{
		ListenAddr: *listenAddr,
		User:       *user,
		Timeout:    *timeout,
		OKBanner:   *okBanner,
		ReadyFile:  *readyFile,
		Password:   pw,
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
		return err
	}
	return os.Rename(tmp, path)
}

func startSSHServer(ctx context.Context, cfg sshServerConfig, eventOut io.Writer) (*runningSSHServer, error) {
	expected := append([]byte(nil), cfg.Password...)
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		mem.ZeroBytes(expected)
		return nil, fmt.Errorf("generate ephemeral ed25519 host key: %w", err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		mem.ZeroBytes(expected)
		return nil, fmt.Errorf("build SSH host signer: %w", err)
	}

	sshCfg := &ssh.ServerConfig{
		MaxAuthTries: 1,
		PasswordCallback: func(meta ssh.ConnMetadata, supplied []byte) (*ssh.Permissions, error) {
			if meta.User() != cfg.User || subtle.ConstantTimeCompare(expected, supplied) != 1 {
				_, _ = fmt.Fprintln(eventOut, "SSH_FIXTURE_PASSWORD_REJECTED")
				return nil, errors.New("synthetic authentication failed")
			}
			_, _ = fmt.Fprintln(eventOut, "SSH_FIXTURE_PASSWORD_ACCEPTED")
			return nil, nil
		},
	}
	sshCfg.AddHostKey(signer)

	ln, err := net.Listen("tcp4", cfg.ListenAddr)
	if err != nil {
		mem.ZeroBytes(expected)
		return nil, fmt.Errorf("listen on %s: %w", cfg.ListenAddr, err)
	}
	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		mem.ZeroBytes(expected)
		return nil, fmt.Errorf("unexpected listener address type %T", ln.Addr())
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		defer mem.ZeroBytes(expected)
		go func() {
			<-ctx.Done()
			_ = ln.Close()
		}()
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go handleSSHConn(conn, sshCfg, cfg.OKBanner)
		}
	}()

	hostKey := string(ssh.MarshalAuthorizedKey(signer.PublicKey()))
	if !strings.HasSuffix(hostKey, "\n") {
		hostKey += "\n"
	}

	return &runningSSHServer{
		Addr:     ln.Addr().String(),
		Port:     tcpAddr.Port,
		HostKey:  hostKey,
		listener: ln,
		done:     done,
	}, nil
}

func handleSSHConn(raw net.Conn, cfg *ssh.ServerConfig, okBanner string) {
	defer raw.Close()
	_ = raw.SetDeadline(time.Now().Add(5 * time.Minute))
	conn, channels, requests, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		return
	}
	defer conn.Close()
	go ssh.DiscardRequests(requests)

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
			for req := range chReqs {
				_ = req.Reply(req.Type == "exec", nil)
				if req.Type == "exec" {
					_, _ = fmt.Fprintln(session, okBanner)
					_, _ = session.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{0}))
					return
				}
			}
		}()
	}
}
