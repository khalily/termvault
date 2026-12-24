package main

import "testing"

func TestBuildInjectionPlan(t *testing.T) {
	steps := buildInjectionPlan("{PASSWORD}{ENTER}{DELAY 1500}{TOTP}{ENTER}", "alice", "pw!1", "123456", "default")
	if len(steps) != 5 {
		t.Fatalf("expected 5 steps, got %d: %+v", len(steps), steps)
	}
	if steps[0].Type != "text" || steps[0].Value != "pw!1" {
		t.Fatalf("unexpected step 0: %+v", steps[0])
	}
	if steps[1].Type != "enter" {
		t.Fatalf("unexpected step 1: %+v", steps[1])
	}
	if steps[2].Type != "delay" || steps[2].DelayMS != 1500 {
		t.Fatalf("unexpected step 2: %+v", steps[2])
	}
	if steps[3].Type != "text" || steps[3].Value != "123456" {
		t.Fatalf("unexpected step 3: %+v", steps[3])
	}
	if steps[4].Type != "enter" {
		t.Fatalf("unexpected step 4: %+v", steps[4])
	}

	otpOnly := buildInjectionPlan("{PASSWORD}{ENTER}", "alice", "pw!1", "654321", "otp_only")
	if len(otpOnly) != 2 || otpOnly[0].Value != "654321" || otpOnly[1].Type != "enter" {
		t.Fatalf("unexpected otp_only plan: %+v", otpOnly)
	}
}
