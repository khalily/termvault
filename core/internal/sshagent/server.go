package sshagent

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"

	"github.com/khalily/termvault/core/internal/mem"
	"github.com/khalily/termvault/core/internal/peer"
)

const (
	PolicySession       = "session"
	PolicyAlwaysConfirm = "always"
)

type KeyMaterial struct {
	UUID             string
	Title            string
	Comment          string
	PrivateKeyPEM    []byte
	Passphrase       []byte
	AllowUse         bool
	ConfirmBeforeUse bool
}

type CachedPublicKey struct {
	UUID        string `json:"uuid"`
	Title       string `json:"title"`
	Comment     string `json:"comment"`
	Format      string `json:"format"`
	Fingerprint string `json:"fingerprint"`
	BlobBase64  string `json:"blobBase64"`
}

type AuthRequest struct {
	KeyUUID        string   `json:"keyUUID"`
	KeyTitle       string   `json:"keyTitle"`
	Fingerprint    string   `json:"fingerprint"`
	CallerPID      int      `json:"callerPID"`
	CallerExecPath string   `json:"callerExecPath,omitempty"`
	CallerCommand  string   `json:"callerCommand"`
	CallerChain    []string `json:"callerChain,omitempty"`
	CallerApp      string   `json:"callerApp"`
	VaultLocked    bool     `json:"vaultLocked"`
}

type AuthorizeFunc func(ctx context.Context, req AuthRequest) (bool, error)

type Config struct {
	SocketPath string
	CachePath  string
	Policy     string
	Authorize  AuthorizeFunc
}

type loadedKey struct {
	uuid        string
	title       string
	comment     string
	fingerprint string
	confirm     bool
	pub         ssh.PublicKey
	signer      ssh.Signer
}

type Server struct {
	mu       sync.RWMutex
	cfg      Config
	ln       net.Listener
	wg       sync.WaitGroup
	stopCh   chan struct{}
	unlocked bool
	keys     []loadedKey
	cached   []CachedPublicKey
}

func NewServer(cfg Config) *Server {
	if cfg.Policy == "" {
		cfg.Policy = PolicyAlwaysConfirm
	}
	s := &Server{
		cfg:    cfg,
		stopCh: make(chan struct{}),
	}
	s.loadCacheFromDisk()
	return s
}

func (s *Server) SetPolicy(policy string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if policy == PolicyAlwaysConfirm || policy == PolicySession {
		s.cfg.Policy = policy
	}
}

func (s *Server) Policy() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.cfg.Policy
}

func (s *Server) ManagedKeys() []CachedPublicKey {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]CachedPublicKey, len(s.cached))
	copy(out, s.cached)
	return out
}

func (s *Server) loadCacheFromDisk() {
	if strings.TrimSpace(s.cfg.CachePath) == "" {
		return
	}
	data, err := os.ReadFile(s.cfg.CachePath)
	if err != nil {
		return
	}
	var cached []CachedPublicKey
	if err := json.Unmarshal(data, &cached); err != nil {
		log.Printf("[sshagent] warning: ignore invalid public key cache %s: %v", s.cfg.CachePath, err)
		return
	}
	s.cached = cached
}

func (s *Server) saveCacheToDiskLocked() {
	if strings.TrimSpace(s.cfg.CachePath) == "" {
		return
	}
	dir := filepath.Dir(s.cfg.CachePath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		log.Printf("[sshagent] error creating cache dir %s: %v", dir, err)
		return
	}
	raw, err := json.MarshalIndent(s.cached, "", "  ")
	if err != nil {
		return
	}
	tmp, err := os.CreateTemp(dir, ".pkcache-*.tmp")
	if err != nil {
		return
	}
	tmpPath := tmp.Name()
	_ = tmp.Chmod(0o600)
	if _, err := tmp.Write(raw); err == nil {
		_ = tmp.Close()
		if err := os.Rename(tmpPath, s.cfg.CachePath); err == nil {
			_ = os.Chmod(s.cfg.CachePath, 0o600)
			return
		}
	} else {
		_ = tmp.Close()
	}
	_ = os.Remove(tmpPath)
}

func (s *Server) LoadKeys(materials []KeyMaterial) error {
	loaded := make([]loadedKey, 0, len(materials))
	cached := make([]CachedPublicKey, 0, len(materials))

	for _, m := range materials {
		if !m.AllowUse || len(m.PrivateKeyPEM) == 0 {
			continue
		}
		signer, pub, err := ParsePrivateKey(m.PrivateKeyPEM, m.Passphrase)
		mem.ZeroBytes(m.PrivateKeyPEM)
		mem.ZeroBytes(m.Passphrase)
		if err != nil {
			log.Printf("[sshagent] skip unreadable key title=%q uuid=%s: %v", m.Title, m.UUID, err)
			continue
		}
		comment := strings.TrimSpace(m.Comment)
		if comment == "" {
			comment = m.Title
		}
		fp := ssh.FingerprintSHA256(pub)
		loaded = append(loaded, loadedKey{
			uuid:        m.UUID,
			title:       m.Title,
			comment:     comment,
			fingerprint: fp,
			confirm:     m.ConfirmBeforeUse,
			pub:         pub,
			signer:      signer,
		})
		cached = append(cached, CachedPublicKey{
			UUID:        m.UUID,
			Title:       m.Title,
			Comment:     comment,
			Format:      pub.Type(),
			Fingerprint: fp,
			BlobBase64:  base64.StdEncoding.EncodeToString(pub.Marshal()),
		})
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	s.keys = loaded
	s.cached = cached
	s.unlocked = true
	s.saveCacheToDiskLocked()
	log.Printf("[sshagent] loaded %d SSH key(s)", len(loaded))
	return nil
}

func (s *Server) Lock() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.keys = nil
	s.unlocked = false
	log.Printf("[sshagent] locked; cleared in-memory signers (cached=%d)", len(s.cached))
}

func (s *Server) Start() error {
	dir := filepath.Dir(s.cfg.SocketPath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create socket dir %s: %w", dir, err)
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return fmt.Errorf("chmod socket dir %s: %w", dir, err)
	}
	_ = os.Remove(s.cfg.SocketPath)

	ln, err := net.Listen("unix", s.cfg.SocketPath)
	if err != nil {
		return fmt.Errorf("listen %s: %w", s.cfg.SocketPath, err)
	}
	if err := os.Chmod(s.cfg.SocketPath, 0o600); err != nil {
		_ = ln.Close()
		return fmt.Errorf("chmod socket %s: %w", s.cfg.SocketPath, err)
	}
	s.ln = ln
	s.wg.Add(1)
	go s.acceptLoop()
	log.Printf("[sshagent] listening on %s", s.cfg.SocketPath)
	return nil
}

func (s *Server) Stop() {
	select {
	case <-s.stopCh:
	default:
		close(s.stopCh)
	}
	if s.ln != nil {
		_ = s.ln.Close()
	}
	s.wg.Wait()
	_ = os.Remove(s.cfg.SocketPath)
}

func (s *Server) acceptLoop() {
	defer s.wg.Done()
	for {
		conn, err := s.ln.Accept()
		if err != nil {
			select {
			case <-s.stopCh:
				return
			default:
				if errors.Is(err, net.ErrClosed) {
					return
				}
				log.Printf("[sshagent] accept error: %v", err)
				continue
			}
		}
		peerInfo, err := peer.InspectConn(conn)
		if err != nil {
			log.Printf("[sshagent] rejected peer connection: %v", err)
			_ = conn.Close()
			continue
		}
		s.wg.Add(1)
		go func(c net.Conn, p peer.Info) {
			defer s.wg.Done()
			defer c.Close()
			handler := &connAgent{srv: s, peer: p}
			if err := agent.ServeAgent(handler, c); err != nil && !errors.Is(err, io.EOF) {
				log.Printf("[sshagent] session ended (pid=%d): %v", p.PID, err)
			}
		}(conn, peerInfo)
	}
}

type connAgent struct {
	srv  *Server
	peer peer.Info
}

func (a *connAgent) List() ([]*agent.Key, error) {
	a.srv.mu.RLock()
	defer a.srv.mu.RUnlock()

	if a.srv.unlocked {
		out := make([]*agent.Key, 0, len(a.srv.keys))
		for _, k := range a.srv.keys {
			out = append(out, &agent.Key{
				Format:  k.pub.Type(),
				Blob:    k.pub.Marshal(),
				Comment: k.comment,
			})
		}
		return out, nil
	}

	// Locked: return non-sensitive cached public keys so non-managed hosts never trigger Touch ID.
	out := make([]*agent.Key, 0, len(a.srv.cached))
	for _, c := range a.srv.cached {
		blob, err := base64.StdEncoding.DecodeString(c.BlobBase64)
		if err != nil {
			continue
		}
		out = append(out, &agent.Key{
			Format:  c.Format,
			Blob:    blob,
			Comment: c.Comment,
		})
	}
	return out, nil
}

func (a *connAgent) Sign(key ssh.PublicKey, data []byte) (*ssh.Signature, error) {
	return a.SignWithFlags(key, data, 0)
}

func (a *connAgent) findLoadedKey(blob []byte) (loadedKey, bool) {
	for _, k := range a.srv.keys {
		if bytes.Equal(k.pub.Marshal(), blob) {
			return k, true
		}
	}
	return loadedKey{}, false
}

func (a *connAgent) findCachedKey(blob []byte) (CachedPublicKey, bool) {
	for _, c := range a.srv.cached {
		decoded, err := base64.StdEncoding.DecodeString(c.BlobBase64)
		if err != nil {
			continue
		}
		if bytes.Equal(decoded, blob) {
			return c, true
		}
	}
	return CachedPublicKey{}, false
}

func (a *connAgent) SignWithFlags(key ssh.PublicKey, data []byte, flags agent.SignatureFlags) (*ssh.Signature, error) {
	blob := key.Marshal()
	a.srv.mu.RLock()
	unlocked := a.srv.unlocked
	policy := a.srv.cfg.Policy
	authFn := a.srv.cfg.Authorize
	lk, foundLoaded := a.findLoadedKey(blob)
	ck, foundCached := a.findCachedKey(blob)
	a.srv.mu.RUnlock()

	if !foundLoaded && !foundCached {
		return nil, fmt.Errorf("requested SSH key is not managed by TermVault")
	}

	req := AuthRequest{
		CallerPID:      a.peer.PID,
		CallerExecPath: a.peer.RealExecPath,
		CallerCommand:  a.peer.Command,
		CallerChain:    a.peer.ProcessChain,
		CallerApp:      a.peer.App,
		VaultLocked:    !unlocked,
	}
	if req.CallerExecPath == "" {
		req.CallerExecPath = a.peer.ExecPath
	}
	if foundLoaded {
		req.KeyUUID = lk.uuid
		req.KeyTitle = lk.title
		req.Fingerprint = lk.fingerprint
	} else {
		req.KeyUUID = ck.UUID
		req.KeyTitle = ck.Title
		req.Fingerprint = ck.Fingerprint
	}

	needAuth := !unlocked || policy == PolicyAlwaysConfirm || (foundLoaded && lk.confirm)
	if needAuth {
		if authFn == nil {
			return nil, errors.New("SSH authorization handler unavailable while locked or confirmation required")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
		defer cancel()
		approved, err := authFn(ctx, req)
		if err != nil {
			log.Printf("[sshagent] auth error key=%q fp=%s pid=%d: %v", req.KeyTitle, req.Fingerprint, req.CallerPID, err)
			return nil, fmt.Errorf("SSH authorization failed: %w", err)
		}
		if !approved {
			log.Printf("[sshagent] auth denied key=%q fp=%s pid=%d", req.KeyTitle, req.Fingerprint, req.CallerPID)
			return nil, errors.New("SSH signature denied by user")
		}
		// Refresh loaded key after unlock callback.
		a.srv.mu.RLock()
		lk, foundLoaded = a.findLoadedKey(blob)
		a.srv.mu.RUnlock()
		if !foundLoaded {
			return nil, errors.New("SSH key unavailable after unlock")
		}
	}

	var sig *ssh.Signature
	var err error
	if algSigner, ok := lk.signer.(ssh.AlgorithmSigner); ok && lk.pub.Type() == ssh.KeyAlgoRSA {
		alg := ssh.KeyAlgoRSA
		switch {
		case flags&agent.SignatureFlagRsaSha512 != 0:
			alg = ssh.KeyAlgoRSASHA512
		case flags&agent.SignatureFlagRsaSha256 != 0:
			alg = ssh.KeyAlgoRSASHA256
		}
		sig, err = algSigner.SignWithAlgorithm(rand.Reader, data, alg)
	} else {
		sig, err = lk.signer.Sign(rand.Reader, data)
	}
	if err != nil {
		log.Printf("[sshagent] sign error key=%q fp=%s: %v", lk.title, lk.fingerprint, err)
		return nil, fmt.Errorf("sign challenge: %w", err)
	}
	log.Printf("[sshagent] signed challenge key=%q fp=%s alg=%s pid=%d cmd=%q", lk.title, lk.fingerprint, sig.Format, a.peer.PID, a.peer.Command)
	return sig, nil
}

func (a *connAgent) Add(_ agent.AddedKey) error {
	return errors.New("TermVault manages SSH keys inside terminal.kdbx; add keys via the TermVault UI")
}

func (a *connAgent) Remove(_ ssh.PublicKey) error {
	return errors.New("remove keys via TermVault UI")
}

func (a *connAgent) RemoveAll() error {
	a.srv.Lock()
	return nil
}

func (a *connAgent) Lock(_ []byte) error {
	a.srv.Lock()
	return nil
}

func (a *connAgent) Unlock(_ []byte) error {
	return errors.New("unlock via TermVault Touch ID")
}

func (a *connAgent) Signers() ([]ssh.Signer, error) {
	a.srv.mu.RLock()
	defer a.srv.mu.RUnlock()
	if !a.srv.unlocked {
		return nil, errors.New("vault is locked")
	}
	out := make([]ssh.Signer, 0, len(a.srv.keys))
	for _, k := range a.srv.keys {
		out = append(out, k.signer)
	}
	return out, nil
}

func (a *connAgent) Extension(_ string, _ []byte) ([]byte, error) {
	return nil, agent.ErrExtensionUnsupported
}
