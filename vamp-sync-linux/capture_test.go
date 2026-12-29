package main

import (
	"bytes"
	"context"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestCaptureResizeReconfigure(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var gen atomic.Int32
	c, err := startCaptureLoop(ctx, captureLoopOptions{
		encoder: softwareEncoder(),
		initial: geometry{Width: 640, Height: 480},
		preset:  "balanced",
		runGeneration: func(ctx context.Context, enc videoEncoder, g geometry, dstW, dstH int, keyframeReq <-chan struct{}, emit func(encodedFrame) error) captureGenerationResult {
			n := gen.Add(1)
			if err := emit(encodedFrame{parameters: []byte{0, 0, 0, 1, 0x67}, sample: []byte{1, 2, 3}, key: true}); err != nil {
				return captureGenerationResult{emitted: true, err: err}
			}
			if n == 1 {
				return captureGenerationResult{
					resized:   true,
					newBounds: geometry{Width: 800, Height: 600},
					emitted:   true,
				}
			}
			<-ctx.Done()
			return captureGenerationResult{emitted: true}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { c.stop(); <-c.done }()

	f1, ok := <-c.frames
	if !ok {
		t.Fatal("frames channel closed before first frame")
	}
	if f1.width != 640 || f1.height != 480 || f1.sourceWidth != 640 || f1.sourceHeight != 480 {
		t.Fatalf("unexpected first frame dimensions: %+v", f1)
	}

	f2, ok := <-c.frames
	if !ok {
		t.Fatal("frames channel closed on resize instead of reconfiguring in place")
	}
	if f2.width != 800 || f2.height != 600 || f2.sourceWidth != 800 || f2.sourceHeight != 600 {
		t.Fatalf("unexpected resized frame dimensions: %+v", f2)
	}
	w, h := c.dimensions()
	if w != 800 || h != 600 {
		t.Fatalf("expected capture dimensions 800x600, got %dx%d", w, h)
	}
	if got := gen.Load(); got != 2 {
		t.Fatalf("expected 2 generations across resize, got %d", got)
	}
}

func TestCaptureClosesOnWindowDisappear(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	c, err := startCaptureLoop(ctx, captureLoopOptions{
		encoder: softwareEncoder(),
		initial: geometry{Width: 640, Height: 480},
		preset:  "balanced",
		runGeneration: func(ctx context.Context, enc videoEncoder, g geometry, dstW, dstH int, keyframeReq <-chan struct{}, emit func(encodedFrame) error) captureGenerationResult {
			return captureGenerationResult{emitted: true}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-c.done:
	case <-time.After(2 * time.Second):
		t.Fatal("capture did not terminate after non-resize exit")
	}
	if _, open := <-c.frames; open {
		t.Fatal("expected frames channel to be closed after capture exit")
	}
}

func TestCaptureKeyframeTriggerAndDebounce(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var clockMu sync.Mutex
	now := time.Unix(1000, 0)
	nowFn := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return now
	}
	advance := func(d time.Duration) {
		clockMu.Lock()
		now = now.Add(d)
		clockMu.Unlock()
	}

	var gen atomic.Int32
	c, err := startCaptureLoop(ctx, captureLoopOptions{
		encoder:          softwareEncoder(),
		initial:          geometry{Width: 640, Height: 480},
		preset:           "balanced",
		keyframeCooldown: 500 * time.Millisecond,
		now:              nowFn,
		runGeneration: func(ctx context.Context, enc videoEncoder, g geometry, dstW, dstH int, keyframeReq <-chan struct{}, emit func(encodedFrame) error) captureGenerationResult {
			gen.Add(1)
			_ = emit(encodedFrame{parameters: []byte{0, 0, 0, 1, 0x67}, sample: []byte{1}, key: true})
			select {
			case <-ctx.Done():
				return captureGenerationResult{emitted: true}
			case <-keyframeReq:
				return captureGenerationResult{keyframe: true, emitted: true}
			}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { c.stop(); <-c.done }()

	<-c.frames

	// Concurrent burst should trigger exactly once.
	var accepted atomic.Int32
	var wg sync.WaitGroup
	for range 16 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if c.requestKeyframe() {
				accepted.Add(1)
			}
		}()
	}
	wg.Wait()
	if got := accepted.Load(); got != 1 {
		t.Fatalf("expected exactly 1 accepted keyframe request in burst, got %d", got)
	}
	// Immediate follow-up inside cooldown must be debounced.
	advance(200 * time.Millisecond)
	if c.requestKeyframe() {
		t.Fatal("expected keyframe request within cooldown to be debounced")
	}

	// Drain forced IDR frame from generation 2.
	select {
	case frame, ok := <-c.frames:
		if !ok || !frame.key {
			t.Fatalf("expected forced IDR frame, got ok=%v key=%v", ok, frame.key)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for forced keyframe")
	}

	// After cooldown elapses, request succeeds again.
	advance(400 * time.Millisecond)
	if !c.requestKeyframe() {
		t.Fatal("expected keyframe request after cooldown to succeed")
	}
	select {
	case frame, ok := <-c.frames:
		if !ok || !frame.key {
			t.Fatalf("expected second forced IDR frame, got ok=%v key=%v", ok, frame.key)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for second forced keyframe")
	}
	if got := gen.Load(); got < 3 {
		t.Fatalf("expected at least 3 encoder generations, got %d", got)
	}
}

func TestCaptureHardwareFallbackToX264(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var used []encoderKind
	var mu sync.Mutex
	var fallbackCalled atomic.Bool
	c, err := startCaptureLoop(ctx, captureLoopOptions{
		encoder:    videoEncoder{kind: encoderVAAPI, name: "h264_vaapi", device: "/dev/dri/renderD128"},
		initial:    geometry{Width: 640, Height: 480},
		preset:     "balanced",
		onFallback: func() { fallbackCalled.Store(true) },
		runGeneration: func(ctx context.Context, enc videoEncoder, g geometry, dstW, dstH int, keyframeReq <-chan struct{}, emit func(encodedFrame) error) captureGenerationResult {
			mu.Lock()
			used = append(used, enc.kind)
			mu.Unlock()
			if enc.kind == encoderVAAPI {
				// Simulate HW encoder failing before emitting any frame.
				return captureGenerationResult{emitted: false}
			}
			_ = emit(encodedFrame{parameters: []byte{0, 0, 0, 1, 0x67}, sample: []byte{1}, key: true})
			<-ctx.Done()
			return captureGenerationResult{emitted: true}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { c.stop(); <-c.done }()

	frame, ok := <-c.frames
	if !ok || !frame.key {
		t.Fatalf("expected fallback libx264 keyframe, got ok=%v key=%v", ok, frame.key)
	}
	if !fallbackCalled.Load() {
		t.Fatal("expected onFallback callback to be invoked")
	}
	mu.Lock()
	defer mu.Unlock()
	if len(used) != 2 || used[0] != encoderVAAPI || used[1] != encoderX264 {
		t.Fatalf("expected [vaapi x264], got %v", used)
	}
}

func TestStaticScreenRepeatsLastPictureOnce(t *testing.T) {
	var pump framePump
	var encoder bytes.Buffer
	buffer := make([]byte, 1)
	for _, step := range []struct {
		picture byte
		err     error
	}{{1, nil}, {2, nil}, {0, errFrameUnchanged}, {0, errFrameUnchanged}, {3, nil}, {0, errFrameUnchanged}} {
		read := func(b []byte) error {
			if step.err == nil {
				b[0] = step.picture
			}
			return step.err
		}
		if err := pump.next(read, &encoder, buffer); err != nil {
			t.Fatal(err)
		}
	}
	if want := []byte{1, 2, 2, 3, 3}; !bytes.Equal(encoder.Bytes(), want) {
		t.Fatalf("encoder received %v, want %v", encoder.Bytes(), want)
	}
	if pump.next(func([]byte) error { return errX11 }, &encoder, buffer) == nil {
		t.Fatal("a capture failure was ignored")
	}
}
