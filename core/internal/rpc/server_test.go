package rpc

import (
	"context"
	"encoding/json"
	"io"
	"testing"
	"time"
)

func TestBidirectionalJSONRPCAndReverseCall(t *testing.T) {
	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()

	srv := NewConn(c2sR, s2cW)
	cli := NewConn(s2cR, c2sW)

	srv.Handle("echo", func(ctx context.Context, params json.RawMessage) (any, error) {
		// Trigger a reverse callback to the client while handling the request!
		var cbRes struct {
			Approved bool `json:"approved"`
		}
		if err := srv.Call(ctx, "auth.confirm", map[string]string{"key": "ecs"}, &cbRes); err != nil {
			return nil, err
		}
		return map[string]any{"approved": cbRes.Approved}, nil
	})
	cli.Handle("auth.confirm", func(ctx context.Context, params json.RawMessage) (any, error) {
		return map[string]bool{"approved": true}, nil
	})

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	go func() { _ = srv.Serve(ctx) }()
	go func() { _ = cli.Serve(ctx) }()

	var out struct {
		Approved bool `json:"approved"`
	}
	if err := cli.Call(ctx, "echo", map[string]string{"hi": "1"}, &out); err != nil {
		t.Fatalf("cli.Call failed: %v", err)
	}
	if !out.Approved {
		t.Fatalf("expected approved=true from reverse callback")
	}
}
