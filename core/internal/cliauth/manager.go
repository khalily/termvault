package cliauth

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/khalily/termvault/core/internal/peer"
)

const (
	PolicyDisabled   = "disabled"
	PolicyAlways     = "always"
	PolicyTTYSession = "tty_session"

	DefaultSessionTTL      = 5 * time.Minute
	BurstWindow            = 60 * time.Second
	BurstMaxUniqueEntries  = 5
	MaxPendingAuthRequests = 4
)

type Decision string

const (
	DecisionApproved Decision = "approved"
	DecisionCached   Decision = "cached"
	DecisionDenied   Decision = "denied"
)

var (
	ErrCLIDisabled            = errors.New("CLI access is disabled in TermVault Settings")
	ErrUntrustedClient        = errors.New("untrusted CLI client binary")
	ErrAuthDenied             = errors.New("CLI request denied by user")
	ErrTooManyPendingRequests = errors.New("too many pending CLI authorization requests")
	ErrInvalidPolicy          = errors.New("invalid CLI policy")
)

// AuthRequest is the JSON-RPC payload sent to TermVault.app via auth.cli_request.
type AuthRequest struct {
	Command        string   `json:"command"`
	ActionSummary  string   `json:"actionSummary"`
	TargetTitle    string   `json:"targetTitle,omitempty"`
	TargetRef      string   `json:"targetRef,omitempty"`
	Field          string   `json:"field,omitempty"`
	CallerPID      int      `json:"callerPID"`
	CallerExecPath string   `json:"callerExecPath"`
	CallerCommand  string   `json:"callerCommand"`
	CallerChain    []string `json:"callerChain,omitempty"`
	CallerApp      string   `json:"callerApp,omitempty"`
	HasTTY         bool     `json:"hasTTY"`
	VaultLocked    bool     `json:"vaultLocked"`
	Policy         string   `json:"policy"`
}

// PromptFunc asks the desktop UI (and Touch ID / master password) to authorize a CLI request.
type PromptFunc func(ctx context.Context, req AuthRequest) (bool, error)

// VerifierFunc checks whether the peer process is an authentic tv CLI binary.
type VerifierFunc func(info peer.Info) error

type Config struct {
	Policy     string
	Verifier   VerifierFunc
	SessionTTL time.Duration
	BurstWin   time.Duration
	BurstMax   int
	MaxPending int
	Now        func() time.Time
}

type sessionKey struct {
	uid              uint32
	ttyDev           int32
	sessionPID       int
	sessionStartSec  int64
	sessionStartUsec int32
	realExecPath     string
}

type sessionRecord struct {
	expiresAt     time.Time
	recentEntries map[string]time.Time
}

// Manager enforces zero-trust authorization for cli.sock sensitive commands.
type Manager struct {
	verifier   VerifierFunc
	sessionTTL time.Duration
	burstWin   time.Duration
	burstMax   int
	now        func() time.Time

	pendingSem chan struct{}
	authGate   chan struct{}

	mu        sync.Mutex
	policy    string
	sessions  map[sessionKey]*sessionRecord
	revokeGen uint64
}

func IsValidPolicy(p string) bool {
	switch p {
	case PolicyDisabled, PolicyAlways, PolicyTTYSession:
		return true
	default:
		return false
	}
}

func NewManager(cfg Config) *Manager {
	policy := strings.TrimSpace(cfg.Policy)
	if !IsValidPolicy(policy) {
		policy = PolicyAlways
	}
	ttl := cfg.SessionTTL
	if ttl <= 0 {
		ttl = DefaultSessionTTL
	}
	burstWin := cfg.BurstWin
	if burstWin <= 0 {
		burstWin = BurstWindow
	}
	burstMax := cfg.BurstMax
	if burstMax <= 0 {
		burstMax = BurstMaxUniqueEntries
	}
	maxPending := cfg.MaxPending
	if maxPending <= 0 {
		maxPending = MaxPendingAuthRequests
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	return &Manager{
		verifier:   cfg.Verifier,
		sessionTTL: ttl,
		burstWin:   burstWin,
		burstMax:   burstMax,
		now:        nowFn,
		pendingSem: make(chan struct{}, maxPending),
		authGate:   make(chan struct{}, 1),
		policy:     policy,
		sessions:   make(map[sessionKey]*sessionRecord),
	}
}

func (m *Manager) Policy() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.policy
}

func (m *Manager) SetPolicy(policy string) error {
	if !IsValidPolicy(policy) {
		return fmt.Errorf("%w: %q", ErrInvalidPolicy, policy)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.policy = policy
	m.sessions = make(map[sessionKey]*sessionRecord)
	m.revokeGen++
	return nil
}

func (m *Manager) RevokeAllSessions() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.sessions = make(map[sessionKey]*sessionRecord)
	m.revokeGen++
}

func (m *Manager) ActiveSessionCount() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.now()
	m.pruneExpiredLocked(now)
	return len(m.sessions)
}

func (m *Manager) VerifyClient(info peer.Info) error {
	if m.verifier == nil {
		return fmt.Errorf("%w: client verifier not configured", ErrUntrustedClient)
	}
	if err := m.verifier(info); err != nil {
		return fmt.Errorf("%w: %v", ErrUntrustedClient, err)
	}
	return nil
}

func (m *Manager) AuthorizeSensitive(
	ctx context.Context,
	peerInfo peer.Info,
	req AuthRequest,
	promptFn PromptFunc,
) (Decision, error) {
	// 1. Check disabled policy first without prompting.
	m.mu.Lock()
	policy := m.policy
	m.mu.Unlock()
	if policy == PolicyDisabled {
		return DecisionDenied, ErrCLIDisabled
	}

	// 2. Mandatory A3 client verification before any UI prompt or cache check.
	if err := m.VerifyClient(peerInfo); err != nil {
		return DecisionDenied, err
	}

	entryKey := burstTargetKey(req)

	// 3. Fast path: tty_session cache lookup (only when peer has valid TTY + shell anchor).
	if policy == PolicyTTYSession {
		if sk, ok := buildSessionKey(peerInfo); ok {
			if m.tryConsumeSessionCache(sk, entryKey) {
				return DecisionCached, nil
			}
		}
	}

	// 4. Queue admission (non-blocking bounded semaphore) + cancellable serialization lock.
	select {
	case m.pendingSem <- struct{}{}:
		defer func() { <-m.pendingSem }()
	default:
		return DecisionDenied, ErrTooManyPendingRequests
	}

	select {
	case m.authGate <- struct{}{}:
		defer func() { <-m.authGate }()
	case <-ctx.Done():
		return DecisionDenied, ctx.Err()
	}

	// Re-check policy after acquiring serialization gate.
	m.mu.Lock()
	policy = m.policy
	genBeforePrompt := m.revokeGen
	m.mu.Unlock()
	if policy == PolicyDisabled {
		return DecisionDenied, ErrCLIDisabled
	}

	if promptFn == nil {
		return DecisionDenied, errors.New("CLI authorization handler unavailable")
	}

	enriched := enrichRequest(peerInfo, req, policy)
	approved, err := promptFn(ctx, enriched)
	if err != nil {
		return DecisionDenied, err
	}
	if !approved {
		return DecisionDenied, ErrAuthDenied
	}

	// 5. Grant temporary TTY session cache only if policy is still tty_session,
	//    no revocation happened during prompt, and peer has a valid TTY anchor.
	if sk, ok := buildSessionKey(peerInfo); ok {
		m.mu.Lock()
		if m.policy == PolicyTTYSession && m.revokeGen == genBeforePrompt {
			now := m.now()
			m.pruneExpiredLocked(now)
			m.sessions[sk] = &sessionRecord{
				expiresAt: now.Add(m.sessionTTL),
				recentEntries: map[string]time.Time{
					entryKey: now,
				},
			}
		}
		m.mu.Unlock()
	}

	return DecisionApproved, nil
}

func (m *Manager) tryConsumeSessionCache(sk sessionKey, entryKey string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.policy != PolicyTTYSession {
		return false
	}
	now := m.now()
	m.pruneExpiredLocked(now)

	rec, ok := m.sessions[sk]
	if !ok || !now.Before(rec.expiresAt) {
		delete(m.sessions, sk)
		return false
	}

	cutoff := now.Add(-m.burstWin)
	for k, ts := range rec.recentEntries {
		if ts.Before(cutoff) {
			delete(rec.recentEntries, k)
		}
	}

	if _, alreadySeen := rec.recentEntries[entryKey]; !alreadySeen {
		if len(rec.recentEntries) >= m.burstMax {
			// Burst fuse tripped: force interactive re-authentication.
			return false
		}
	}
	rec.recentEntries[entryKey] = now
	return true
}

func (m *Manager) pruneExpiredLocked(now time.Time) {
	for k, rec := range m.sessions {
		if !now.Before(rec.expiresAt) {
			delete(m.sessions, k)
		}
	}
}

func buildSessionKey(info peer.Info) (sessionKey, bool) {
	if !info.HasTTY || info.SessionPID <= 0 || info.SessionStartSec <= 0 || strings.TrimSpace(info.RealExecPath) == "" {
		return sessionKey{}, false
	}
	return sessionKey{
		uid:              info.UID,
		ttyDev:           info.TTYDevice,
		sessionPID:       info.SessionPID,
		sessionStartSec:  info.SessionStartSec,
		sessionStartUsec: info.SessionStartUsec,
		realExecPath:     info.RealExecPath,
	}, true
}

func burstTargetKey(req AuthRequest) string {
	cmd := strings.ToLower(strings.TrimSpace(req.Command))
	if cmd == "get" {
		target := strings.TrimSpace(req.TargetTitle)
		if target == "" {
			target = strings.TrimSpace(req.TargetRef)
		}
		return "get:" + strings.ToLower(target)
	}
	return cmd
}

func enrichRequest(info peer.Info, req AuthRequest, policy string) AuthRequest {
	req.Policy = policy
	if req.CallerPID == 0 {
		req.CallerPID = info.PID
	}
	if req.CallerExecPath == "" {
		if info.RealExecPath != "" {
			req.CallerExecPath = info.RealExecPath
		} else {
			req.CallerExecPath = info.ExecPath
		}
	}
	if req.CallerCommand == "" {
		req.CallerCommand = info.Command
	}
	if len(req.CallerChain) == 0 && len(info.ProcessChain) > 0 {
		req.CallerChain = append([]string(nil), info.ProcessChain...)
	}
	if req.CallerApp == "" {
		req.CallerApp = info.App
	}
	req.HasTTY = info.HasTTY
	return req
}
