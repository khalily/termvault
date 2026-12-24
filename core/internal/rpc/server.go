package rpc

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
	"sync/atomic"
)

type HandlerFunc func(ctx context.Context, params json.RawMessage) (any, error)

// Conn supports bidirectional NDJSON JSON-RPC so vaultcore can handle requests and invoke UI callbacks simultaneously.
type Conn struct {
	r        io.Reader
	w        io.Writer
	writeMu  sync.Mutex
	mu       sync.Mutex
	handlers map[string]HandlerFunc
	pending  map[int64]chan Message
	nextID   atomic.Int64
}

func NewConn(r io.Reader, w io.Writer) *Conn {
	return &Conn{
		r:        r,
		w:        w,
		handlers: make(map[string]HandlerFunc),
		pending:  make(map[int64]chan Message),
	}
}

func (c *Conn) Handle(method string, fn HandlerFunc) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.handlers[method] = fn
}

func (c *Conn) send(msg Message) error {
	line, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	line = append(line, '\n')
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	_, err = c.w.Write(line)
	return err
}

func (c *Conn) Notify(method string, params any) error {
	var raw json.RawMessage
	if params != nil {
		b, err := json.Marshal(params)
		if err != nil {
			return err
		}
		raw = b
	}
	return c.send(Message{Method: method, Params: raw})
}

func (c *Conn) Call(ctx context.Context, method string, params any, resultOut any) error {
	id := c.nextID.Add(1)
	var raw json.RawMessage
	if params != nil {
		b, err := json.Marshal(params)
		if err != nil {
			return err
		}
		raw = b
	}
	ch := make(chan Message, 1)
	c.mu.Lock()
	c.pending[id] = ch
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
	}()

	if err := c.send(Message{ID: id, Method: method, Params: raw}); err != nil {
		return err
	}
	select {
	case <-ctx.Done():
		return ctx.Err()
	case resp, ok := <-ch:
		if !ok {
			return io.EOF
		}
		if resp.Error != nil {
			return resp.Error
		}
		if resultOut != nil && len(resp.Result) > 0 {
			return json.Unmarshal(resp.Result, resultOut)
		}
		return nil
	}
}

func (c *Conn) failAllPending(err error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for id, ch := range c.pending {
		ch <- Message{ID: id, Error: &RPCError{Code: -32000, Message: err.Error()}}
		close(ch)
		delete(c.pending, id)
	}
}

func (c *Conn) Serve(ctx context.Context) error {
	scanner := bufio.NewScanner(c.r)
	scanner.Buffer(make([]byte, 64*1024), 16*1024*1024)

	for scanner.Scan() {
		select {
		case <-ctx.Done():
			c.failAllPending(ctx.Err())
			return ctx.Err()
		default:
		}
		var msg Message
		if err := json.Unmarshal(scanner.Bytes(), &msg); err != nil {
			continue
		}
		if msg.Method == "" {
			// Response to a pending outgoing Call.
			c.mu.Lock()
			ch, ok := c.pending[msg.ID]
			c.mu.Unlock()
			if ok {
				select {
				case ch <- msg:
				default:
				}
			}
			continue
		}

		c.mu.Lock()
		handler := c.handlers[msg.Method]
		c.mu.Unlock()
		if handler == nil {
			if msg.ID != 0 {
				_ = c.send(Message{
					ID:    msg.ID,
					Error: &RPCError{Code: -32601, Message: fmt.Sprintf("unknown method %q", msg.Method)},
				})
			}
			continue
		}

		// Handle requests concurrently so handlers may issue reverse callbacks without deadlocking the read loop.
		go func(req Message, h HandlerFunc) {
			res, err := h(ctx, req.Params)
			if req.ID == 0 {
				return
			}
			if err != nil {
				_ = c.send(Message{
					ID:    req.ID,
					Error: &RPCError{Code: -32001, Message: err.Error()},
				})
				return
			}
			var raw json.RawMessage
			if res != nil {
				b, merr := json.Marshal(res)
				if merr != nil {
					_ = c.send(Message{
						ID:    req.ID,
						Error: &RPCError{Code: -32603, Message: merr.Error()},
					})
					return
				}
				raw = b
			}
			_ = c.send(Message{ID: req.ID, Result: raw})
		}(msg, handler)
	}
	err := scanner.Err()
	if err == nil {
		err = io.EOF
	}
	c.failAllPending(err)
	if errors.Is(err, io.EOF) {
		return nil
	}
	return err
}
