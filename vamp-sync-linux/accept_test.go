package main

import (
	"context"
	"errors"
	"net"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

type fakeTimeoutError struct{ msg string }

func (e fakeTimeoutError) Error() string   { return e.msg }
func (e fakeTimeoutError) Timeout() bool   { return true }
func (e fakeTimeoutError) Temporary() bool { return true }

type fakeAccepter struct {
	results []error
	index   atomic.Int64
	calls   atomic.Int64
	onDone  func()
}

func (f *fakeAccepter) AcceptTCP() (*net.TCPConn, error) {
	f.calls.Add(1)
	i := int(f.index.Add(1) - 1)
	if i < len(f.results) {
		return nil, f.results[i]
	}
	if f.onDone != nil {
		f.onDone()
	}
	return nil, net.ErrClosed
}

func TestIsTransientAcceptError(t *testing.T) {
	for _, err := range []error{
		syscall.EMFILE,
		syscall.ENFILE,
		syscall.ECONNABORTED,
		syscall.EAGAIN,
		syscall.EWOULDBLOCK,
		syscall.EINTR,
		syscall.ENOBUFS,
		syscall.ENOMEM,
		syscall.EPROTO,
		fakeTimeoutError{msg: "timeout"},
		&net.OpError{Op: "accept", Err: syscall.EMFILE},
	} {
		if !isTransientAcceptError(err) {
			t.Errorf("expected %v to be classified as transient", err)
		}
	}

	for _, err := range []error{
		nil,
		net.ErrClosed,
		syscall.EINVAL,
		syscall.EACCES,
		errors.New("fatal accept failure"),
	} {
		if isTransientAcceptError(err) {
			t.Errorf("expected %v to NOT be classified as transient", err)
		}
	}
}

func TestAcceptBackoff(t *testing.T) {
	prev := time.Duration(0)
	for attempt := 0; attempt < 10; attempt++ {
		d := acceptBackoff(attempt)
		if d <= 0 || d > 250*time.Millisecond {
			t.Fatalf("attempt %d: backoff %v out of bounds", attempt, d)
		}
		if d < prev {
			t.Fatalf("attempt %d: backoff decreased from %v to %v", attempt, prev, d)
		}
		prev = d
	}
	if got := acceptBackoff(20); got != 250*time.Millisecond {
		t.Fatalf("expected capped backoff 250ms, got %v", got)
	}
}

func TestAcceptLoopRetriesTransientErrors(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h := &host{
		ctx:    ctx,
		cancel: cancel,
		debug:  &debugger{start: time.Now()},
	}
	accepter := &fakeAccepter{
		results: []error{syscall.EMFILE, syscall.ECONNABORTED, fakeTimeoutError{msg: "temp"}},
		onDone:  func() {},
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		h.acceptLoop(accepter, func(*net.TCPConn) {})
	}()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("acceptLoop did not exit after net.ErrClosed")
	}
	if ctx.Err() != nil {
		t.Fatalf("host context should NOT be canceled on transient errors or net.ErrClosed, got %v", ctx.Err())
	}
	if got := accepter.calls.Load(); got != 4 {
		t.Fatalf("expected 4 accept calls (3 transient + 1 closed), got %d", got)
	}
	snap := h.debug.snapshot()
	transientCount := 0
	for _, ev := range snap.Breadcrumbs {
		if ev.Event == "signal.accept_transient" {
			transientCount++
		}
	}
	if transientCount != 3 {
		t.Fatalf("expected 3 signal.accept_transient events, got %d", transientCount)
	}
}

func TestAcceptLoopCancelsOnPermanentError(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h := &host{
		ctx:    ctx,
		cancel: cancel,
		debug:  &debugger{start: time.Now()},
	}
	accepter := &fakeAccepter{
		results: []error{syscall.EINVAL},
	}
	h.acceptLoop(accepter, func(*net.TCPConn) {})
	if ctx.Err() == nil {
		t.Fatal("expected permanent accept error to cancel host context")
	}
	if got := accepter.calls.Load(); got != 1 {
		t.Fatalf("expected 1 accept call, got %d", got)
	}
	snap := h.debug.snapshot()
	if len(snap.Breadcrumbs) != 1 || snap.Breadcrumbs[0].Event != "signal.accept_failed" {
		t.Fatalf("expected signal.accept_failed event, got %+v", snap.Breadcrumbs)
	}
}
