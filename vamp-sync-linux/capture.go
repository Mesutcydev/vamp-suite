package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"os/exec"
	"sync/atomic"
	"time"
)

const (
	defaultKeyframeCooldown = 500 * time.Millisecond
	maxCapturePixels        = 4096 * 2304
)

type encodedFrame struct {
	parameters, sample        []byte
	key                       bool
	width, height             int
	sourceWidth, sourceHeight int
}

var nalStart = []byte{0, 0, 1}

func splitNAL(data []byte, eof bool) (int, []byte, error) {
	start := bytes.Index(data, nalStart)
	if start < 0 {
		if eof {
			if len(data) != 0 {
				return 0, nil, invalidWire
			}
			return 0, nil, nil
		}
		return 0, nil, nil
	}
	start += len(nalStart)
	next := bytes.Index(data[start:], nalStart)
	if next >= 0 {
		end := start + next
		return end, bytes.TrimRight(data[start:end], "\x00"), nil
	}
	if eof {
		return len(data), bytes.TrimRight(data[start:], "\x00"), nil
	}
	return 0, nil, nil
}

func readH264(reader io.Reader, deliver func(encodedFrame) error) error {
	scanner := bufio.NewScanner(reader)
	scanner.Buffer(make([]byte, 32<<10), 4<<20)
	scanner.Split(splitNAL)
	var frame encodedFrame
	var hasVCL bool
	emit := func() error {
		if !hasVCL {
			return nil
		}
		err := deliver(frame)
		frame, hasVCL = encodedFrame{}, false
		return err
	}
	for scanner.Scan() {
		unit := scanner.Bytes()
		if len(unit) == 0 {
			continue
		}
		switch unit[0] & 31 {
		case 9: // AUD marks an access unit, including multi-slice frames.
			if err := emit(); err != nil {
				return err
			}
		case 7, 8:
			if len(frame.parameters)+4+len(unit) > 65535 {
				return invalidWire
			}
			frame.parameters = append(frame.parameters, 0, 0, 0, 1)
			frame.parameters = append(frame.parameters, unit...)
		case 1, 5:
			if len(frame.sample)+4+len(unit) > 8<<20 {
				return invalidWire
			}
			hasVCL = true
			frame.key = frame.key || unit[0]&31 == 5
			frame.sample = binary.BigEndian.AppendUint32(frame.sample, uint32(len(unit)))
			frame.sample = append(frame.sample, unit...)
		}
	}
	if err := scanner.Err(); err != nil {
		return err
	}
	return emit()
}

type capture struct {
	stop             context.CancelFunc
	frames           <-chan encodedFrame
	done             <-chan struct{}
	width, height    atomic.Int64
	keyframeReq      chan struct{}
	lastKeyframe     atomic.Int64
	keyframeCooldown time.Duration
	now              func() time.Time
}

func (c *capture) setDimensions(w, h int) {
	c.width.Store(int64(w))
	c.height.Store(int64(h))
}

func (c *capture) dimensions() (int, int) {
	return int(c.width.Load()), int(c.height.Load())
}

// requestKeyframe triggers an on-demand IDR keyframe with SPS/PPS headers by
// cleanly restarting the active encoder generation in place. Calls arriving
// within keyframeCooldown of the previous accepted request are debounced.
func (c *capture) requestKeyframe() bool {
	if c == nil || c.keyframeReq == nil {
		return false
	}
	nowFn := c.now
	if nowFn == nil {
		nowFn = time.Now
	}
	cooldown := c.keyframeCooldown
	if cooldown <= 0 {
		cooldown = defaultKeyframeCooldown
	}
	now := nowFn().UnixNano()
	for {
		prev := c.lastKeyframe.Load()
		if prev != 0 && time.Duration(now-prev) < cooldown {
			return false
		}
		if c.lastKeyframe.CompareAndSwap(prev, now) {
			select {
			case c.keyframeReq <- struct{}{}:
			default:
			}
			return true
		}
	}
}

func dimensions(g geometry, preset string) (int, int) {
	w, h := 1920, 1080
	switch preset {
	case "performance":
		w, h = 1280, 720
	case "quality", "ultra":
		w, h = 2560, 1440
	}
	if g.Width*w == 0 || g.Height*h == 0 {
		return 0, 0
	}
	scale := min(1.0, float64(w)/float64(g.Width), float64(h)/float64(g.Height))
	return max(2, int(float64(g.Width)*scale)/2*2), max(2, int(float64(g.Height)*scale)/2*2)
}

func validCaptureGeometry(g geometry, preset string) (int, int, bool) {
	// Bound raw allocation and readback work. The native capture backends
	// deliberately support up to a 4K-class source in this version.
	srcW, srcH := g.pixelSize()
	if srcW <= 0 || srcH <= 0 || srcW*srcH > maxCapturePixels {
		return 0, 0, false
	}
	w, h := dimensions(geometry{Width: srcW, Height: srcH}, preset)
	if w == 0 || h == 0 {
		return 0, 0, false
	}
	return w, h, true
}

type captureGenerationResult struct {
	resized   bool
	newBounds geometry
	keyframe  bool
	emitted   bool
	err       error
}

type captureGenerationFn func(
	ctx context.Context,
	enc videoEncoder,
	g geometry,
	dstW, dstH int,
	keyframeReq <-chan struct{},
	emit func(encodedFrame) error,
) captureGenerationResult

type captureLoopOptions struct {
	encoder          videoEncoder
	initial          geometry
	preset           string
	active           func() bool
	keyframeCooldown time.Duration
	now              func() time.Time
	onFallback       func()
	runGeneration    captureGenerationFn
}

func startCaptureLoop(parent context.Context, opts captureLoopOptions) (*capture, error) {
	initW, initH, ok := validCaptureGeometry(opts.initial, opts.preset)
	if !ok {
		return nil, errX11
	}
	enc := opts.encoder
	if enc.name == "" {
		enc = softwareEncoder()
	}
	active := opts.active
	if active == nil {
		active = func() bool { return true }
	}
	cooldown := opts.keyframeCooldown
	if cooldown <= 0 {
		cooldown = defaultKeyframeCooldown
	}

	ctx, cancel := context.WithCancel(parent)
	frames := make(chan encodedFrame, 2)
	done := make(chan struct{})
	c := &capture{
		stop:             cancel,
		frames:           frames,
		done:             done,
		keyframeReq:      make(chan struct{}, 1),
		keyframeCooldown: cooldown,
		now:              opts.now,
	}
	c.setDimensions(initW, initH)

	go func() {
		defer close(done)
		defer close(frames)
		currentG := opts.initial
		currentEnc := enc
		triedFallback := false

		for ctx.Err() == nil && active() {
			dstW, dstH, ok := validCaptureGeometry(currentG, opts.preset)
			if !ok {
				return
			}
			c.setDimensions(dstW, dstH)

			emit := func(frame encodedFrame) error {
				frame.width, frame.height = dstW, dstH
				frame.sourceWidth, frame.sourceHeight = currentG.pixelSize()
				select {
				case <-ctx.Done():
					return ctx.Err()
				case frames <- frame:
					return nil
				}
			}

			res := opts.runGeneration(ctx, currentEnc, currentG, dstW, dstH, c.keyframeReq, emit)
			if ctx.Err() != nil || !active() {
				return
			}
			if res.resized {
				if _, _, ok := validCaptureGeometry(res.newBounds, opts.preset); !ok {
					return
				}
				currentG = res.newBounds
				continue
			}
			if res.keyframe {
				continue
			}
			if !res.emitted && currentEnc.kind != encoderX264 && !triedFallback {
				triedFallback = true
				currentEnc = softwareEncoder()
				if opts.onFallback != nil {
					opts.onFallback()
				}
				continue
			}
			return
		}
	}()

	return c, nil
}

func startCapture(parent context.Context, ffmpeg string, window uint32, g geometry, preset string, active func() bool) (*capture, error) {
	return startCaptureWithEncoder(parent, ffmpeg, softwareEncoder(), window, g, preset, active)
}

func startCaptureWithEncoder(parent context.Context, ffmpeg string, enc videoEncoder, window uint32, g geometry, preset string, active func() bool) (*capture, error) {
	return startCaptureBackend(parent, ffmpeg, enc, false, window, g, preset, false, active)
}

// startCaptureBackend streams a display or window from the native X11 or
// Hyprland desktop.
func startCaptureBackend(parent context.Context, ffmpeg string, enc videoEncoder, wayland bool, window uint32, g geometry, preset string, showCursor bool, active func() bool) (*capture, error) {
	return startCaptureLoop(parent, captureLoopOptions{
		encoder: enc,
		initial: g,
		preset:  preset,
		active:  active,
		runGeneration: func(ctx context.Context, currentEnc videoEncoder, currentG geometry, dstW, dstH int, keyframeReq <-chan struct{}, emit func(encodedFrame) error) captureGenerationResult {
			return runDesktopGeneration(ctx, ffmpeg, currentEnc, wayland, window, currentG, showCursor, dstW, dstH, active, keyframeReq, emit)
		},
	})
}

// currentBounds re-reads the geometry being captured. A display is found again
// by its origin because geometry does not carry the display ID.
func currentBounds(d desktopBackend, window uint32, g geometry) (geometry, error) {
	if window != 0 {
		return d.bounds(window)
	}
	displays, err := d.displays()
	if err != nil {
		return geometry{}, err
	}
	for _, info := range displays {
		if info.Geometry.X == g.X && info.Geometry.Y == g.Y {
			return info.Geometry, nil
		}
	}
	return geometry{}, errX11
}

// framePump copies captured pictures to the encoder. On a static screen it
// keeps the encoder idle instead of re-encoding an identical picture.
// The H.264 parser only knows a frame is complete when the next one starts, so
// the last picture is repeated once or it would never reach the client.
type framePump struct{ pending bool }

func (p *framePump) next(read func([]byte) error, encoder io.Writer, buffer []byte) error {
	err := read(buffer)
	if errors.Is(err, errFrameUnchanged) {
		if !p.pending {
			return nil
		}
		p.pending = false
	} else if err != nil {
		return err
	} else {
		p.pending = true
	}
	_, err = encoder.Write(buffer)
	return err
}

func runDesktopGeneration(
	parent context.Context,
	ffmpeg string,
	enc videoEncoder,
	wayland bool,
	window uint32,
	g geometry,
	showCursor bool,
	dstW, dstH int,
	active func() bool,
	keyframeReq <-chan struct{},
	emit func(encodedFrame) error,
) captureGenerationResult {
	d, err := openCaptureBackend(wayland)
	if err != nil {
		return captureGenerationResult{err: err}
	}
	defer d.close()
	resizedTo := func() (geometry, bool) {
		current, err := currentBounds(d, window, g)
		return current, err == nil && (current.Width != g.Width || current.Height != g.Height)
	}
	source, err := d.openCapture(window, g, showCursor)
	if err != nil {
		if current, changed := resizedTo(); changed {
			return captureGenerationResult{resized: true, newBounds: current}
		}
		return captureGenerationResult{err: err}
	}
	defer source.release()
	if w, h := g.pixelSize(); source.width != w || source.height != h {
		// The compositor decides the buffer size. Restart with it so the
		// output keeps the right aspect ratio.
		g.PixelWidth, g.PixelHeight = source.width, source.height
		return captureGenerationResult{resized: true, newBounds: g}
	}

	ctx, cancel := context.WithCancel(parent)
	defer cancel()

	cmd := exec.CommandContext(ctx, ffmpeg, enc.ffmpegArgs(source.width, source.height, dstW, dstH)...)
	input, err := cmd.StdinPipe()
	if err != nil {
		return captureGenerationResult{err: err}
	}
	output, err := cmd.StdoutPipe()
	if err != nil {
		input.Close()
		return captureGenerationResult{err: err}
	}
	if err := cmd.Start(); err != nil {
		input.Close()
		output.Close()
		return captureGenerationResult{err: err}
	}

	var newBounds atomic.Pointer[geometry]
	var kfTriggered atomic.Bool
	var emitted atomic.Bool

	kfDone := make(chan struct{})
	go func() {
		defer close(kfDone)
		select {
		case <-ctx.Done():
		case <-keyframeReq:
			kfTriggered.Store(true)
			cancel()
		}
	}()

	captureDone := make(chan struct{})
	go func() {
		defer close(captureDone)
		defer input.Close()
		rate := enc.rate()
		tick := time.NewTicker(time.Second / time.Duration(rate))
		defer tick.Stop()
		buffer := make([]byte, source.width*source.height*4)
		var pump framePump
		for count := 0; ; count++ {
			if ctx.Err() != nil || !active() || !d.unlocked() {
				return
			}
			// Displays change size rarely, so look once a second; windows more often.
			every := rate
			if window != 0 {
				every = max(1, rate/24)
			}
			if count%every == 0 {
				current, err := currentBounds(d, window, g)
				if err != nil {
					return
				}
				if current.Width != g.Width || current.Height != g.Height {
					newBounds.Store(&current)
					return
				}
			}
			err := pump.next(source.read, input, buffer)
			if err != nil {
				if latest, changed := resizedTo(); changed {
					newBounds.Store(&latest)
				}
				return
			}
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
			}
		}
	}()

	readErr := readH264(output, func(frame encodedFrame) error {
		emitted.Store(true)
		return emit(frame)
	})
	cancel()
	_ = cmd.Wait()
	<-captureDone
	<-kfDone

	res := captureGenerationResult{
		keyframe: kfTriggered.Load(),
		emitted:  emitted.Load(),
		err:      readErr,
	}
	if nb := newBounds.Load(); nb != nil {
		res.resized, res.newBounds = true, *nb
	}
	return res
}

func (c *capture) first() (encodedFrame, error) {
	timer := time.NewTimer(4 * time.Second)
	defer timer.Stop()
	select {
	case frame, open := <-c.frames:
		if open && frame.key && len(frame.parameters) > 0 {
			return frame, nil
		}
		return encodedFrame{}, errors.New("encoder did not produce an initial keyframe")
	case <-timer.C:
		return encodedFrame{}, errors.New("encoder startup timed out")
	}
}
