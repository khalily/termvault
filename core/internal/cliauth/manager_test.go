package cliauth

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/khalily/termvault/core/internal/peer"
)

func allowVerifier(info peer.Info) error {
	if info.RealExecPath == "/usr/local/bin/tv" {
		return nil
	}
	return errors.New("not tv binary")
}

func validTTYPeer() peer.Info {
	return peer.Info{
		UID:              501,
		PID:              1234,
		ExecPath:         "/usr/local/bin/tv",
		RealExecPath:     "/usr/local/bin/tv",
		Command:          "tv get bastion",
		App:              "Ghostty",
		ProcessChain:     []string{"Ghostty", "zsh", "tv"},
		TTYDevice:        16777219,
		HasTTY:           true,
		SessionPID:       1200,
		SessionStartSec:  1700000000,
		SessionStartUsec: 42000,
	}
}

func TestDefaultPolicyAlwaysAndDisabled(t *testing.T) {
	mgr := NewManager(Config{Verifier: allowVerifier})
	if mgr.Policy() != PolicyAlways {
		t.Fatalf("expected default policy %q, got %q", PolicyAlways, mgr.Policy())
	}

	var prompts atomic.Int32
	promptOK := func(ctx context.Context, req AuthRequest) (bool, error) {
		prompts.Add(1)
		if req.Policy != PolicyAlways {
			t.Errorf("expected req.Policy=%q, got %q", PolicyAlways, req.Policy)
		}
		return true, nil
	}

	// Under always, every request prompts (no caching).
	for i := 0; i < 2; i++ {
		dec, err := mgr.AuthorizeSensitive(context.Background(), validTTYPeer(), AuthRequest{
			Command:   "get",
			TargetRef: "bastion",
		}, promptOK)
		if err != nil || dec != DecisionApproved {
			t.Fatalf("call %d: expected approved, got dec=%q err=%v", i, dec, err)
		}
	}
	if prompts.Load() != 2 {
		t.Fatalf("expected 2 prompts under always, got %d", prompts.Load())
	}
	if mgr.ActiveSessionCount() != 0 {
		t.Fatalf("expected 0 cached sessions under always, got %d", mgr.ActiveSessionCount())
	}

	// Switch to disabled -> rejected without prompting.
	if err := mgr.SetPolicy(PolicyDisabled); err != nil {
		t.Fatalf("SetPolicy disabled: %v", err)
	}
	dec, err := mgr.AuthorizeSensitive(context.Background(), validTTYPeer(), AuthRequest{Command: "list"}, promptOK)
	if !errors.Is(err, ErrCLIDisabled) || dec != DecisionDenied {
		t.Fatalf("expected ErrCLIDisabled, got dec=%q err=%v", dec, err)
	}
	if prompts.Load() != 2 {
		t.Fatalf("disabled policy must not invoke prompt, got %d prompts", prompts.Load())
	}
}

func TestUntrustedClientHardRejectedInAllEnabledPolicies(t *testing.T) {
	for _, policy := range []string{PolicyAlways, PolicyTTYSession} {
		mgr := NewManager(Config{Policy: policy, Verifier: allowVerifier})
		var prompts atomic.Int32
		badPeer := validTTYPeer()
		badPeer.RealExecPath = "/usr/bin/python3"

		dec, err := mgr.AuthorizeSensitive(context.Background(), badPeer, AuthRequest{Command: "get", TargetRef: "bastion"}, func(ctx context.Context, req AuthRequest) (bool, error) {
			prompts.Add(1)
			return true, nil
		})
		if !errors.Is(err, ErrUntrustedClient) || dec != DecisionDenied {
			t.Fatalf("policy=%s: expected ErrUntrustedClient, got dec=%q err=%v", policy, dec, err)
		}
		if prompts.Load() != 0 {
			t.Fatalf("policy=%s: untrusted client must never trigger prompt", policy)
		}
	}
}

func TestTTYSessionIsolationTTLExpiryNoTTYAndBurstFuse(t *testing.T) {
	now := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)
	mgr := NewManager(Config{
		Policy:   PolicyTTYSession,
		Verifier: allowVerifier,
		Now:      func() time.Time { return now },
	})

	var prompts atomic.Int32
	promptOK := func(ctx context.Context, req AuthRequest) (bool, error) {
		prompts.Add(1)
		return true, nil
	}

	p := validTTYPeer()

	// 1. First request prompts and caches session.
	dec, err := mgr.AuthorizeSensitive(context.Background(), p, AuthRequest{Command: "get", TargetRef: "entry-1"}, promptOK)
	if err != nil || dec != DecisionApproved {
		t.Fatalf("expected DecisionApproved, got dec=%q err=%v", dec, err)
	}
	if mgr.ActiveSessionCount() != 1 {
		t.Fatalf("expected 1 active session, got %d", mgr.ActiveSessionCount())
	}

	// 2. Same session within TTL hits cache without prompting.
	now = now.Add(30 * time.Second)
	dec, err = mgr.AuthorizeSensitive(context.Background(), p, AuthRequest{Command: "get", TargetRef: "entry-1"}, promptOK)
	if err != nil || dec != DecisionCached {
		t.Fatalf("expected DecisionCached, got dec=%q err=%v", dec, err)
	}
	if prompts.Load() != 1 {
		t.Fatalf("expected 1 prompt after cache hit, got %d", prompts.Load())
	}

	// 3. Different TTY or PID reuse (SessionStartSec changed) must NOT share cache.
	otherTTY := p
	otherTTY.TTYDevice++
	dec, err = mgr.AuthorizeSensitive(context.Background(), otherTTY, AuthRequest{Command: "get", TargetRef: "entry-1"}, promptOK)
	if err != nil || dec != DecisionApproved || prompts.Load() != 2 {
		t.Fatalf("different TTY must prompt: dec=%q err=%v prompts=%d", dec, err, prompts.Load())
	}

	reusedPID := p
	reusedPID.SessionStartSec++
	dec, err = mgr.AuthorizeSensitive(context.Background(), reusedPID, AuthRequest{Command: "get", TargetRef: "entry-1"}, promptOK)
	if err != nil || dec != DecisionApproved || prompts.Load() != 3 {
		t.Fatalf("reused SessionPID with different StartSec must prompt: dec=%q err=%v prompts=%d", dec, err, prompts.Load())
	}

	// 4. Background process with HasTTY=false NEVER uses cache.
	noTTY := p
	noTTY.HasTTY = false
	for i := 0; i < 2; i++ {
		dec, err = mgr.AuthorizeSensitive(context.Background(), noTTY, AuthRequest{Command: "get", TargetRef: "entry-1"}, promptOK)
		if err != nil || dec != DecisionApproved {
			t.Fatalf("no-TTY call %d must prompt: dec=%q err=%v", i, dec, err)
		}
	}
	if prompts.Load() != 5 {
		t.Fatalf("expected 5 prompts after 2 no-TTY calls, got %d", prompts.Load())
	}

	// 5. Burst fuse: entries 2..5 cached (total 5 unique entries in 60s), 6th unique entry forces re-prompt.
	for i := 2; i <= 5; i++ {
		dec, err = mgr.AuthorizeSensitive(context.Background(), p, AuthRequest{
			Command:   "get",
			TargetRef: fmt.Sprintf("entry-%d", i),
		}, promptOK)
		if err != nil || dec != DecisionCached {
			t.Fatalf("entry-%d should be cached, got dec=%q err=%v", i, dec, err)
		}
	}
	dec, err = mgr.AuthorizeSensitive(context.Background(), p, AuthRequest{
		Command:   "get",
		TargetRef: "entry-6",
	}, promptOK)
	if err != nil || dec != DecisionApproved {
		t.Fatalf("6th unique entry within 60s must trip burst fuse and prompt: dec=%q err=%v", dec, err)
	}
	if prompts.Load() != 6 {
		t.Fatalf("expected 6 prompts after burst fuse, got %d", prompts.Load())
	}

	// 6. Hard TTL expiration: advance 4m (cached), then 2m more (total 6m > 5m -> expired even though accessed at 4m).
	now = now.Add(4 * time.Minute)
	dec, err = mgr.AuthorizeSensitive(context.Background(), p, AuthRequest{Command: "get", TargetRef: "entry-6"}, promptOK)
	if err != nil || dec != DecisionCached {
		t.Fatalf("at +4m should still be cached: dec=%q err=%v", dec, err)
	}
	now = now.Add(2 * time.Minute)
	if mgr.ActiveSessionCount() != 0 {
		t.Fatalf("expected all sessions expired after hard TTL, got %d", mgr.ActiveSessionCount())
	}
	dec, err = mgr.AuthorizeSensitive(context.Background(), p, AuthRequest{Command: "get", TargetRef: "entry-6"}, promptOK)
	if err != nil || dec != DecisionApproved || prompts.Load() != 7 {
		t.Fatalf("after hard TTL must re-prompt: dec=%q err=%v prompts=%d", dec, err, prompts.Load())
	}

	// 7. RevokeAllSessions (e.g. vault lock) clears sessions immediately.
	mgr.RevokeAllSessions()
	if mgr.ActiveSessionCount() != 0 {
		t.Fatalf("expected 0 sessions after RevokeAllSessions, got %d", mgr.ActiveSessionCount())
	}
	dec, err = mgr.AuthorizeSensitive(context.Background(), p, AuthRequest{Command: "get", TargetRef: "entry-6"}, promptOK)
	if err != nil || dec != DecisionApproved || prompts.Load() != 8 {
		t.Fatalf("after revoke must re-prompt: dec=%q err=%v prompts=%d", dec, err, prompts.Load())
	}
}

func TestConcurrentSerializationAndQueueLimit(t *testing.T) {
	mgr := NewManager(Config{
		Policy:     PolicyAlways,
		Verifier:   allowVerifier,
		MaxPending: 2,
	})

	gate := make(chan struct{})
	started := make(chan struct{}, 2)
	var inFlight atomic.Int32
	var maxInFlight atomic.Int32

	blockingPrompt := func(ctx context.Context, req AuthRequest) (bool, error) {
		cur := inFlight.Add(1)
		for {
			prev := maxInFlight.Load()
			if cur <= prev || maxInFlight.CompareAndSwap(prev, cur) {
				break
			}
		}
		defer inFlight.Add(-1)
		started <- struct{}{}
		select {
		case <-gate:
			return true, nil
		case <-ctx.Done():
			return false, ctx.Err()
		}
	}

	var wg sync.WaitGroup
	// Request 1 enters prompt and blocks.
	wg.Add(1)
	go func() {
		defer wg.Done()
		dec, err := mgr.AuthorizeSensitive(context.Background(), validTTYPeer(), AuthRequest{Command: "list"}, blockingPrompt)
		if err != nil || dec != DecisionApproved {
			t.Errorf("req1 failed: dec=%q err=%v", dec, err)
		}
	}()
	<-started

	// Request 2 fills the 2nd pending slot and waits on authGate.
	req2Done := make(chan error, 1)
	wg.Add(1)
	go func() {
		defer wg.Done()
		_, err := mgr.AuthorizeSensitive(context.Background(), validTTYPeer(), AuthRequest{Command: "list"}, blockingPrompt)
		req2Done <- err
	}()
	time.Sleep(20 * time.Millisecond)

	// Request 3 exceeds MaxPending=2 and fails immediately with ErrTooManyPendingRequests.
	dec, err := mgr.AuthorizeSensitive(context.Background(), validTTYPeer(), AuthRequest{Command: "list"}, blockingPrompt)
	if !errors.Is(err, ErrTooManyPendingRequests) || dec != DecisionDenied {
		t.Fatalf("req3 expected ErrTooManyPendingRequests, got dec=%q err=%v", dec, err)
	}

	close(gate)
	wg.Wait()
	if err := <-req2Done; err != nil {
		t.Fatalf("req2 failed: %v", err)
	}
	if maxInFlight.Load() != 1 {
		t.Fatalf("expected strictly serialized prompts (maxInFlight=1), got %d", maxInFlight.Load())
	}
}
