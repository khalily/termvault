package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/khalily/termvault/core/internal/kdbx"
	"github.com/khalily/termvault/core/internal/mem"
	"github.com/khalily/termvault/core/internal/rpc"
	"github.com/khalily/termvault/core/internal/sshagent"
)

type Engine struct {
	mu       sync.Mutex
	store    *kdbx.VaultStore
	agentSrv *sshagent.Server
	conn     *rpc.Conn
	dataDir  string
	cliLn    net.Listener
}

func defaultDataDir() string {
	home, err := os.UserHomeDir()
	if err != nil {
		return "/tmp/termvault"
	}
	return filepath.Join(home, "Library", "Application Support", "TermVault")
}

func (e *Engine) syncSSHKeysFromStoreLocked() error {
	if !e.store.IsUnlocked() {
		e.agentSrv.Lock()
		return nil
	}
	mats, err := e.store.ListSSHKeyMaterials()
	if err != nil {
		return err
	}
	agentMats := make([]sshagent.KeyMaterial, 0, len(mats))
	for _, m := range mats {
		agentMats = append(agentMats, sshagent.KeyMaterial{
			UUID:             m.UUID,
			Title:            m.Title,
			Comment:          m.AttachmentName,
			PrivateKeyPEM:    m.PrivateKey,
			Passphrase:       m.Passphrase,
			AllowUse:         m.Settings.AllowUseOfSshKey,
			ConfirmBeforeUse: m.Settings.UseConfirmConstraintWhenAdding,
		})
	}
	return e.agentSrv.LoadKeys(agentMats)
}

func (e *Engine) statusPayload() map[string]any {
	total, pwCount, sshCount := e.store.Stats()
	managed := e.agentSrv.ManagedKeys()
	return map[string]any{
		"unlocked":       e.store.IsUnlocked(),
		"vaultPath":      e.store.Path(),
		"databaseName":   e.store.DatabaseName(),
		"totalCount":     total,
		"passwordCount":  pwCount,
		"sshKeyCount":    sshCount,
		"managedKeys":    managed,
		"sshPolicy":      e.agentSrv.Policy(),
		"sshSocketPath":  filepath.Join(e.dataDir, "ssh-agent.sock"),
		"cliSocketPath":  filepath.Join(e.dataDir, "cli.sock"),
		"publicKeyCache": filepath.Join(e.dataDir, "public-keys-cache.json"),
	}
}

func (e *Engine) unlockInternal(path, password, keyFile string) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if err := e.store.Open(path, password, keyFile); err != nil {
		return err
	}
	if err := e.syncSSHKeysFromStoreLocked(); err != nil {
		log.Printf("[vaultcore] warning syncing SSH keys after unlock: %v", err)
	}
	log.Printf("[vaultcore] unlocked vault=%s name=%q", path, e.store.DatabaseName())
	return nil
}

func (e *Engine) createInternal(path, password, keyFile, databaseName string) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if err := e.store.Create(path, password, keyFile, databaseName); err != nil {
		return err
	}
	if err := e.syncSSHKeysFromStoreLocked(); err != nil {
		log.Printf("[vaultcore] warning syncing SSH keys after create: %v", err)
	}
	log.Printf("[vaultcore] created vault=%s name=%q", path, e.store.DatabaseName())
	return nil
}

type authCallbackResponse struct {
	Approved      bool   `json:"approved"`
	VaultPath     string `json:"vaultPath,omitempty"`
	MasterPass    string `json:"masterPassword,omitempty"`
	KeyFilePath   string `json:"keyFilePath,omitempty"`
	RememberAgent string `json:"rememberPolicy,omitempty"`
}

func (e *Engine) handleSSHAuthorize(ctx context.Context, req sshagent.AuthRequest) (bool, error) {
	if e.conn == nil {
		return false, errors.New("UI bridge not connected")
	}
	log.Printf("[vaultcore] requesting SSH authorization key=%q fp=%s pid=%d cmd=%q app=%q locked=%v",
		req.KeyTitle, req.Fingerprint, req.CallerPID, req.CallerCommand, req.CallerApp, req.VaultLocked)

	var resp authCallbackResponse
	if err := e.conn.Call(ctx, "auth.ssh_sign", req, &resp); err != nil {
		return false, err
	}
	if !resp.Approved {
		return false, nil
	}
	if resp.RememberAgent != "" {
		e.agentSrv.SetPolicy(resp.RememberAgent)
	}
	if !e.store.IsUnlocked() && resp.MasterPass != "" {
		pass := []byte(resp.MasterPass)
		defer mem.ZeroBytes(pass)
		vaultPath := resp.VaultPath
		if vaultPath == "" {
			vaultPath = e.store.Path()
		}
		if err := e.unlockInternal(vaultPath, string(pass), resp.KeyFilePath); err != nil {
			return false, fmt.Errorf("unlock vault during SSH authorization: %w", err)
		}
		_ = e.conn.Notify("event.vault_changed", e.statusPayload())
	}
	return e.store.IsUnlocked(), nil
}

func (e *Engine) requestUIUnlockForCLI(ctx context.Context, commandSummary string) error {
	if e.store.IsUnlocked() {
		return nil
	}
	if e.conn == nil {
		return kdbx.ErrLocked
	}
	var resp authCallbackResponse
	if err := e.conn.Call(ctx, "auth.cli_unlock", map[string]string{"command": commandSummary}, &resp); err != nil {
		return err
	}
	if !resp.Approved {
		return errors.New("unlock denied by user")
	}
	if !e.store.IsUnlocked() && resp.MasterPass != "" {
		pass := []byte(resp.MasterPass)
		defer mem.ZeroBytes(pass)
		if err := e.unlockInternal(resp.VaultPath, string(pass), resp.KeyFilePath); err != nil {
			return err
		}
		_ = e.conn.Notify("event.vault_changed", e.statusPayload())
	}
	if !e.store.IsUnlocked() {
		return kdbx.ErrLocked
	}
	return nil
}

var tokenRegex = regexp.MustCompile(`(?i)\{(PASSWORD|USERNAME|TOTP|ENTER|TAB|DELAY\s+\d+)\}`)

type InjectionStep struct {
	Type    string `json:"type"` // "text" | "enter" | "tab" | "delay"
	Value   string `json:"value,omitempty"`
	DelayMS int    `json:"delayMS,omitempty"`
}

func buildInjectionPlan(seq, username, password, totpVal string, mode string) []InjectionStep {
	if mode == "otp_only" {
		if totpVal == "" {
			return nil
		}
		return []InjectionStep{{Type: "text", Value: totpVal}, {Type: "enter"}}
	}
	if strings.TrimSpace(seq) == "" {
		seq = "{PASSWORD}{ENTER}"
	}
	matches := tokenRegex.FindAllStringSubmatchIndex(seq, -1)
	if len(matches) == 0 {
		return []InjectionStep{{Type: "text", Value: seq}}
	}
	var steps []InjectionStep
	cursor := 0
	for _, m := range matches {
		if m[0] > cursor {
			steps = append(steps, InjectionStep{Type: "text", Value: seq[cursor:m[0]]})
		}
		rawTok := strings.ToUpper(strings.TrimSpace(seq[m[2]:m[3]]))
		switch {
		case rawTok == "PASSWORD":
			if password != "" {
				steps = append(steps, InjectionStep{Type: "text", Value: password})
			}
		case rawTok == "USERNAME":
			if username != "" {
				steps = append(steps, InjectionStep{Type: "text", Value: username})
			}
		case rawTok == "TOTP":
			if totpVal != "" {
				steps = append(steps, InjectionStep{Type: "text", Value: totpVal})
			}
		case rawTok == "ENTER":
			steps = append(steps, InjectionStep{Type: "enter"})
		case rawTok == "TAB":
			steps = append(steps, InjectionStep{Type: "tab"})
		case strings.HasPrefix(rawTok, "DELAY"):
			fields := strings.Fields(rawTok)
			if len(fields) == 2 {
				if ms, err := strconv.Atoi(fields[1]); err == nil && ms > 0 {
					steps = append(steps, InjectionStep{Type: "delay", DelayMS: ms})
				}
			}
		}
		cursor = m[1]
	}
	if cursor < len(seq) {
		steps = append(steps, InjectionStep{Type: "text", Value: seq[cursor:]})
	}
	return steps
}

func (e *Engine) registerHandlers() {
	c := e.conn

	c.Handle("vault.status", func(_ context.Context, _ json.RawMessage) (any, error) {
		return e.statusPayload(), nil
	})

	c.Handle("vault.open", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			Path        string `json:"path"`
			Password    string `json:"password"`
			KeyFilePath string `json:"keyFilePath"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, fmt.Errorf("invalid vault.open params: %w", err)
		}
		if err := e.unlockInternal(p.Path, p.Password, p.KeyFilePath); err != nil {
			log.Printf("[vaultcore] vault.open failed path=%s: %v", p.Path, err)
			return nil, err
		}
		return e.statusPayload(), nil
	})

	c.Handle("vault.create", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			Path         string `json:"path"`
			Password     string `json:"password"`
			KeyFilePath  string `json:"keyFilePath"`
			DatabaseName string `json:"databaseName"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, fmt.Errorf("invalid vault.create params: %w", err)
		}
		if err := e.createInternal(p.Path, p.Password, p.KeyFilePath, p.DatabaseName); err != nil {
			log.Printf("[vaultcore] vault.create failed path=%s: %v", p.Path, err)
			return nil, err
		}
		return e.statusPayload(), nil
	})

	c.Handle("vault.lock", func(_ context.Context, _ json.RawMessage) (any, error) {
		e.mu.Lock()
		e.store.Lock()
		e.agentSrv.Lock()
		e.mu.Unlock()
		log.Printf("[vaultcore] vault locked")
		return e.statusPayload(), nil
	})

	c.Handle("vault.reload", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			Path        string `json:"path"`
			Password    string `json:"password"`
			KeyFilePath string `json:"keyFilePath"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, fmt.Errorf("invalid vault.reload params: %w", err)
		}
		if p.Path == "" {
			p.Path = e.store.Path()
		}
		if err := e.unlockInternal(p.Path, p.Password, p.KeyFilePath); err != nil {
			return nil, err
		}
		return e.statusPayload(), nil
	})

	c.Handle("vault.backup", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			Destination string `json:"destination"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		if err := e.store.BackupSnapshot(p.Destination); err != nil {
			log.Printf("[vaultcore] backup failed dst=%s: %v", p.Destination, err)
			return nil, err
		}
		log.Printf("[vaultcore] backup snapshot written dst=%s", p.Destination)
		return map[string]any{"ok": true, "destination": p.Destination}, nil
	})

	c.Handle("vault.merge_file", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			ConflictPath string `json:"conflictPath"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		e.mu.Lock()
		defer e.mu.Unlock()
		report, err := e.store.MergeFromFile(p.ConflictPath)
		if err != nil {
			log.Printf("[vaultcore] merge failed path=%s: %v", p.ConflictPath, err)
			return nil, err
		}
		if err := e.store.SaveAtomic(""); err != nil {
			return nil, err
		}
		if err := e.syncSSHKeysFromStoreLocked(); err != nil {
			log.Printf("[vaultcore] warning syncing SSH keys after merge: %v", err)
		}
		log.Printf("[vaultcore] merged conflict=%s report=%+v", p.ConflictPath, report)
		return report, nil
	})

	c.Handle("entries.list", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			IncludeRecycleBin bool `json:"includeRecycleBin"`
		}
		_ = json.Unmarshal(params, &p)
		return e.store.ListEntries(p.IncludeRecycleBin)
	})

	c.Handle("entry.get_secret", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			UUID string `json:"uuid"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		return e.store.GetEntrySecret(p.UUID, time.Now())
	})

	c.Handle("entry.get_injection_plan", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			UUID string `json:"uuid"`
			Mode string `json:"mode"` // "default" | "otp_only"
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		sec, err := e.store.GetEntrySecret(p.UUID, time.Now())
		if err != nil {
			return nil, err
		}
		otpVal := ""
		if sec.TOTP != nil {
			otpVal = sec.TOTP.Value
		}
		steps := buildInjectionPlan(sec.AutoTypeSequence, sec.Username, sec.Password, otpVal, p.Mode)
		log.Printf("[vaultcore] prepared injection plan uuid=%s title=%q mode=%s steps=%d", sec.UUID, sec.Title, p.Mode, len(steps))
		return map[string]any{"steps": steps, "title": sec.Title}, nil
	})

	c.Handle("entry.upsert_password", func(_ context.Context, params json.RawMessage) (any, error) {
		var in kdbx.UpsertPasswordInput
		if err := json.Unmarshal(params, &in); err != nil {
			return nil, err
		}
		e.mu.Lock()
		defer e.mu.Unlock()
		sum, err := e.store.UpsertPasswordEntry(in)
		if err != nil {
			return nil, err
		}
		if err := e.store.SaveAtomic(""); err != nil {
			return nil, err
		}
		log.Printf("[vaultcore] saved password entry uuid=%s title=%q", sum.UUID, sum.Title)
		return sum, nil
	})

	c.Handle("entry.upsert_ssh_key", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			UUID             string   `json:"uuid"`
			Title            string   `json:"title"`
			Username         string   `json:"username"`
			URL              string   `json:"url"`
			Notes            string   `json:"notes"`
			Tags             []string `json:"tags"`
			AttachmentName   string   `json:"attachmentName"`
			PrivateKeyPEM    string   `json:"privateKeyPEM"`
			Passphrase       string   `json:"passphrase"`
			Favorite         bool     `json:"favorite"`
			AddAtOpen        bool     `json:"addAtOpen"`
			RemoveAtClose    bool     `json:"removeAtClose"`
			ConfirmBeforeUse bool     `json:"confirmBeforeUse"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		privBytes := []byte(p.PrivateKeyPEM)
		defer mem.ZeroBytes(privBytes)

		if len(privBytes) > 0 {
			if _, _, err := sshagent.ParsePrivateKey(privBytes, []byte(p.Passphrase)); err != nil {
				return nil, fmt.Errorf("invalid SSH private key or passphrase: %w", err)
			}
		}

		e.mu.Lock()
		defer e.mu.Unlock()
		sum, err := e.store.UpsertSSHKeyEntry(kdbx.UpsertSSHKeyInput{
			UUID:             p.UUID,
			Title:            p.Title,
			Username:         p.Username,
			URL:              p.URL,
			Notes:            p.Notes,
			Tags:             p.Tags,
			AttachmentName:   p.AttachmentName,
			PrivateKeyPEM:    privBytes,
			Passphrase:       p.Passphrase,
			Favorite:         p.Favorite,
			AddAtOpen:        p.AddAtOpen,
			RemoveAtClose:    p.RemoveAtClose,
			ConfirmBeforeUse: p.ConfirmBeforeUse,
		})
		if err != nil {
			return nil, err
		}
		if err := e.store.SaveAtomic(""); err != nil {
			return nil, err
		}
		if err := e.syncSSHKeysFromStoreLocked(); err != nil {
			log.Printf("[vaultcore] warning syncing SSH keys after upsert: %v", err)
		}
		log.Printf("[vaultcore] saved SSH key entry uuid=%s title=%q", sum.UUID, sum.Title)
		return sum, nil
	})

	c.Handle("entry.generate_ssh_key", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			Title            string   `json:"title"`
			Username         string   `json:"username"`
			URL              string   `json:"url"`
			Notes            string   `json:"notes"`
			Tags             []string `json:"tags"`
			KeyType          string   `json:"keyType"` // ed25519 | rsa-4096 | rsa-2048
			Comment          string   `json:"comment"`
			Passphrase       string   `json:"passphrase"`
			Favorite         bool     `json:"favorite"`
			AddAtOpen        bool     `json:"addAtOpen"`
			RemoveAtClose    bool     `json:"removeAtClose"`
			ConfirmBeforeUse bool     `json:"confirmBeforeUse"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		comment := strings.TrimSpace(p.Comment)
		if comment == "" {
			comment = p.Title
		}
		pair, err := sshagent.GenerateKeyPair(p.KeyType, comment, p.Passphrase)
		if err != nil {
			return nil, err
		}
		defer mem.ZeroBytes(pair.PrivateKeyPEM)

		e.mu.Lock()
		defer e.mu.Unlock()
		sum, err := e.store.UpsertSSHKeyEntry(kdbx.UpsertSSHKeyInput{
			Title:            p.Title,
			Username:         p.Username,
			URL:              p.URL,
			Notes:            p.Notes,
			Tags:             p.Tags,
			PrivateKeyPEM:    pair.PrivateKeyPEM,
			Passphrase:       p.Passphrase,
			Favorite:         p.Favorite,
			AddAtOpen:        p.AddAtOpen,
			RemoveAtClose:    p.RemoveAtClose,
			ConfirmBeforeUse: p.ConfirmBeforeUse,
		})
		if err != nil {
			return nil, err
		}
		if err := e.store.SaveAtomic(""); err != nil {
			return nil, err
		}
		if err := e.syncSSHKeysFromStoreLocked(); err != nil {
			log.Printf("[vaultcore] warning syncing SSH keys after generate: %v", err)
		}
		log.Printf("[vaultcore] generated SSH key uuid=%s title=%q alg=%s fp=%s", sum.UUID, sum.Title, pair.Algorithm, pair.Fingerprint)
		return map[string]any{
			"entry":       sum,
			"publicKey":   pair.PublicKey,
			"fingerprint": pair.Fingerprint,
			"algorithm":   pair.Algorithm,
		}, nil
	})

	c.Handle("entry.get_public_key", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			UUID string `json:"uuid"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		mat, err := e.store.GetSSHKeyMaterial(p.UUID)
		if err != nil {
			return nil, err
		}
		defer mat.Zero()
		_, pub, err := sshagent.ParsePrivateKey(mat.PrivateKey, mat.Passphrase)
		if err != nil {
			return nil, err
		}
		for _, ck := range e.agentSrv.ManagedKeys() {
			if ck.UUID == p.UUID {
				return map[string]any{
					"authorized":  strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub))) + " " + ck.Comment,
					"fingerprint": ck.Fingerprint,
					"format":      ck.Format,
				}, nil
			}
		}
		return map[string]any{
			"authorized":  strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub))) + " " + mat.AttachmentName,
			"fingerprint": ssh.FingerprintSHA256(pub),
			"format":      pub.Type(),
		}, nil
	})

	c.Handle("entry.delete", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			UUID string `json:"uuid"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		e.mu.Lock()
		defer e.mu.Unlock()
		if err := e.store.DeleteEntry(p.UUID); err != nil {
			return nil, err
		}
		if err := e.store.SaveAtomic(""); err != nil {
			return nil, err
		}
		_ = e.syncSSHKeysFromStoreLocked()
		log.Printf("[vaultcore] deleted entry uuid=%s", p.UUID)
		return map[string]any{"ok": true}, nil
	})

	c.Handle("entry.restore", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			UUID string `json:"uuid"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		e.mu.Lock()
		defer e.mu.Unlock()
		if err := e.store.RestoreEntry(p.UUID); err != nil {
			return nil, err
		}
		if err := e.store.SaveAtomic(""); err != nil {
			return nil, err
		}
		_ = e.syncSSHKeysFromStoreLocked()
		log.Printf("[vaultcore] restored entry uuid=%s", p.UUID)
		return map[string]any{"ok": true}, nil
	})

	c.Handle("ssh.set_policy", func(_ context.Context, params json.RawMessage) (any, error) {
		var p struct {
			Policy string `json:"policy"`
		}
		if err := json.Unmarshal(params, &p); err != nil {
			return nil, err
		}
		e.agentSrv.SetPolicy(p.Policy)
		return map[string]any{"policy": e.agentSrv.Policy()}, nil
	})

	c.Handle("ssh.status", func(_ context.Context, _ json.RawMessage) (any, error) {
		return map[string]any{
			"policy":      e.agentSrv.Policy(),
			"socketPath":  filepath.Join(e.dataDir, "ssh-agent.sock"),
			"managedKeys": e.agentSrv.ManagedKeys(),
		}, nil
	})
}

func base64Pub(pub interface{ Marshal() []byte }) string {
	const table = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	src := pub.Marshal()
	if len(src) == 0 {
		return ""
	}
	var out strings.Builder
	for i := 0; i < len(src); i += 3 {
		var val uint32
		rem := len(src) - i
		val |= uint32(src[i]) << 16
		if rem > 1 {
			val |= uint32(src[i+1]) << 8
		}
		if rem > 2 {
			val |= uint32(src[i+2])
		}
		out.WriteByte(table[(val>>18)&0x3f])
		out.WriteByte(table[(val>>12)&0x3f])
		if rem > 1 {
			out.WriteByte(table[(val>>6)&0x3f])
		} else {
			out.WriteByte('=')
		}
		if rem > 2 {
			out.WriteByte(table[val&0x3f])
		} else {
			out.WriteByte('=')
		}
	}
	return out.String()
}

type cliRequest struct {
	Command string `json:"command"`
	Ref     string `json:"ref,omitempty"`
	Field   string `json:"field,omitempty"`
	Kind    string `json:"kind,omitempty"`
}

type cliResponse struct {
	OK    bool   `json:"ok"`
	Data  any    `json:"data,omitempty"`
	Error string `json:"error,omitempty"`
}

func (e *Engine) startCLIServer(ctx context.Context) error {
	sockPath := filepath.Join(e.dataDir, "cli.sock")
	if err := os.MkdirAll(e.dataDir, 0o700); err != nil {
		return err
	}
	_ = os.Remove(sockPath)
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return err
	}
	if err := os.Chmod(sockPath, 0o600); err != nil {
		_ = ln.Close()
		return err
	}
	e.cliLn = ln
	log.Printf("[vaultcore] CLI server listening on %s", sockPath)

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				if errors.Is(err, net.ErrClosed) {
					return
				}
				continue
			}
			peer, err := sshagent.InspectPeer(conn)
			if err != nil {
				log.Printf("[vaultcore] rejected CLI peer: %v", err)
				_ = conn.Close()
				continue
			}
			go e.handleCLIConn(ctx, conn, peer)
		}
	}()
	return nil
}

func (e *Engine) handleCLIConn(ctx context.Context, conn net.Conn, peer sshagent.PeerInfo) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(65 * time.Second))
	scanner := bufio.NewScanner(conn)
	if !scanner.Scan() {
		return
	}
	var req cliRequest
	if err := json.Unmarshal(scanner.Bytes(), &req); err != nil {
		e.writeCLIResp(conn, cliResponse{OK: false, Error: "invalid request JSON"})
		return
	}

	switch req.Command {
	case "status":
		e.writeCLIResp(conn, cliResponse{OK: true, Data: e.statusPayload()})
	case "lock":
		e.mu.Lock()
		e.store.Lock()
		e.agentSrv.Lock()
		e.mu.Unlock()
		_ = e.conn.Notify("event.vault_changed", e.statusPayload())
		e.writeCLIResp(conn, cliResponse{OK: true, Data: map[string]bool{"locked": true}})
	case "ssh-list":
		e.writeCLIResp(conn, cliResponse{OK: true, Data: e.agentSrv.ManagedKeys()})
	case "list":
		if err := e.requestUIUnlockForCLI(ctx, fmt.Sprintf("tv list (%s)", peer.Command)); err != nil {
			e.writeCLIResp(conn, cliResponse{OK: false, Error: err.Error()})
			return
		}
		entries, err := e.store.ListEntries(false)
		if err != nil {
			e.writeCLIResp(conn, cliResponse{OK: false, Error: err.Error()})
			return
		}
		if req.Kind != "" {
			var filtered []kdbx.EntrySummary
			for _, en := range entries {
				if (req.Kind == "password" && en.Kind == kdbx.EntryKindPassword) ||
					(req.Kind == "ssh" && en.Kind == kdbx.EntryKindSSHKey) {
					filtered = append(filtered, en)
				}
			}
			entries = filtered
		}
		e.writeCLIResp(conn, cliResponse{OK: true, Data: entries})
	case "get":
		if err := e.requestUIUnlockForCLI(ctx, fmt.Sprintf("tv get %s", req.Ref)); err != nil {
			e.writeCLIResp(conn, cliResponse{OK: false, Error: err.Error()})
			return
		}
		uuidStr, err := e.store.FindEntryUUID(req.Ref)
		if err != nil {
			e.writeCLIResp(conn, cliResponse{OK: false, Error: err.Error()})
			return
		}
		sec, err := e.store.GetEntrySecret(uuidStr, time.Now())
		if err != nil {
			e.writeCLIResp(conn, cliResponse{OK: false, Error: err.Error()})
			return
		}
		field := strings.ToLower(strings.TrimSpace(req.Field))
		if field == "" {
			field = "password"
		}
		switch field {
		case "password":
			e.writeCLIResp(conn, cliResponse{OK: true, Data: sec.Password})
		case "username":
			e.writeCLIResp(conn, cliResponse{OK: true, Data: sec.Username})
		case "otp", "totp":
			if sec.TOTP == nil {
				e.writeCLIResp(conn, cliResponse{OK: false, Error: "entry has no TOTP configured"})
				return
			}
			e.writeCLIResp(conn, cliResponse{OK: true, Data: sec.TOTP.Value})
		default:
			e.writeCLIResp(conn, cliResponse{OK: false, Error: fmt.Sprintf("unsupported field %q", field)})
		}
	case "backup":
		if err := e.requestUIUnlockForCLI(ctx, "tv backup"); err != nil {
			e.writeCLIResp(conn, cliResponse{OK: false, Error: err.Error()})
			return
		}
		srcPath := e.store.Path()
		stamp := time.Now().Format("20060102-150405")
		dst := filepath.Join(filepath.Dir(srcPath), "Backups", fmt.Sprintf("terminal-%s.kdbx", stamp))
		if err := e.store.BackupSnapshot(dst); err != nil {
			e.writeCLIResp(conn, cliResponse{OK: false, Error: err.Error()})
			return
		}
		e.writeCLIResp(conn, cliResponse{OK: true, Data: dst})
	default:
		e.writeCLIResp(conn, cliResponse{OK: false, Error: fmt.Sprintf("unknown command %q", req.Command)})
	}
}

func (e *Engine) writeCLIResp(conn net.Conn, resp cliResponse) {
	b, _ := json.Marshal(resp)
	_, _ = conn.Write(append(b, '\n'))
}

func main() {
	dataDir := flag.String("data-dir", defaultDataDir(), "TermVault runtime data directory")
	flag.Parse()

	log.SetOutput(os.Stderr)
	log.SetFlags(log.LstdFlags | log.Lmicroseconds)

	if err := os.MkdirAll(*dataDir, 0o700); err != nil {
		log.Fatalf("[vaultcore] failed to create data dir %s: %v", *dataDir, err)
	}

	eng := &Engine{
		store:   kdbx.NewVaultStore(),
		dataDir: *dataDir,
	}
	eng.conn = rpc.NewConn(os.Stdin, os.Stdout)
	eng.agentSrv = sshagent.NewServer(sshagent.Config{
		SocketPath: filepath.Join(*dataDir, "ssh-agent.sock"),
		CachePath:  filepath.Join(*dataDir, "public-keys-cache.json"),
		Policy:     sshagent.PolicySession,
		Authorize:  eng.handleSSHAuthorize,
	})
	eng.registerHandlers()

	if err := eng.agentSrv.Start(); err != nil {
		log.Fatalf("[vaultcore] failed to start SSH agent: %v", err)
	}
	defer eng.agentSrv.Stop()

	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer cancel()

	if err := eng.startCLIServer(ctx); err != nil {
		log.Fatalf("[vaultcore] failed to start CLI socket: %v", err)
	}
	defer func() {
		if eng.cliLn != nil {
			_ = eng.cliLn.Close()
		}
		_ = os.Remove(filepath.Join(*dataDir, "cli.sock"))
	}()

	log.Printf("[vaultcore] ready dataDir=%s", *dataDir)
	if err := eng.conn.Serve(ctx); err != nil && !errors.Is(err, context.Canceled) {
		log.Printf("[vaultcore] RPC loop exited: %v", err)
	}
}
