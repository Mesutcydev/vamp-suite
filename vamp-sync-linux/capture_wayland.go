package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type sessionBackend string

const (
	backendX11     sessionBackend = "x11"
	backendWayland sessionBackend = "wayland"
)

var (
	errWaylandUnavailable = errors.New("Wayland capture backend is unavailable")
	errPortalDenied       = errors.New("XDG Desktop Portal ScreenCast request was denied or invalid")
	portalHandlePattern   = regexp.MustCompile(`/org/freedesktop/portal/desktop/[a-zA-Z0-9_/-]+`)
	portalStreamPattern   = regexp.MustCompile(`\(\s*uint32\s+([0-9]+)\s*,\s*\{([^{}]*)\}\s*\)`)
	portalSizePattern     = regexp.MustCompile(`'size'\s*:\s*<\(\s*([0-9]+)\s*,\s*([0-9]+)\s*\)>`)
)

func detectSessionBackend(getenv func(string) string) sessionBackend {
	sessionType := strings.ToLower(strings.TrimSpace(getenv("XDG_SESSION_TYPE")))
	switch sessionType {
	case "wayland":
		return backendWayland
	case "x11":
		return backendX11
	}
	if strings.TrimSpace(getenv("WAYLAND_DISPLAY")) != "" && strings.TrimSpace(getenv("DISPLAY")) == "" {
		return backendWayland
	}
	return backendX11
}

type captureBackend interface {
	Name() string
	Available() bool
	Start(ctx context.Context, target uint32, g geometry, preset string, active func() bool) (*capture, error)
}

type x11CaptureBackend struct {
	ffmpeg  string
	encoder videoEncoder
}

func (b *x11CaptureBackend) Name() string    { return string(backendX11) }
func (b *x11CaptureBackend) Available() bool { return b.ffmpeg != "" }
func (b *x11CaptureBackend) Start(ctx context.Context, target uint32, g geometry, preset string, active func() bool) (*capture, error) {
	enc := b.encoder
	if enc.name == "" {
		enc = softwareEncoder()
	}
	return startCaptureWithEncoder(ctx, b.ffmpeg, enc, target, g, preset, active)
}

type waylandProbeEnv struct {
	getenv   func(string) string
	lookPath func(string) (string, error)
	stat     func(string) (os.FileInfo, error)
	uid      func() int
}

func defaultWaylandProbeEnv() waylandProbeEnv {
	return waylandProbeEnv{
		getenv:   os.Getenv,
		lookPath: exec.LookPath,
		stat:     os.Stat,
		uid:      os.Getuid,
	}
}

type waylandDependencies struct {
	gdbus      string
	gstLaunch  string
	ffmpeg     string
	pipewireOK bool
	portalOK   bool
}

func probeWaylandDependencies(env waylandProbeEnv) waylandDependencies {
	deps := waylandDependencies{}
	if env.getenv == nil || env.lookPath == nil || env.stat == nil || env.uid == nil {
		return deps
	}
	deps.portalOK = strings.TrimSpace(env.getenv("DBUS_SESSION_BUS_ADDRESS")) != ""
	if path, err := env.lookPath("gdbus"); err == nil {
		deps.gdbus = path
	}
	if path, err := env.lookPath("gst-launch-1.0"); err == nil {
		deps.gstLaunch = path
	}
	if path, err := env.lookPath("ffmpeg"); err == nil {
		deps.ffmpeg = path
	}
	runtimeDir := strings.TrimSpace(env.getenv("XDG_RUNTIME_DIR"))
	if runtimeDir == "" {
		runtimeDir = filepath.Join("/run/user", strconv.Itoa(env.uid()))
	}
	if info, err := env.stat(filepath.Join(runtimeDir, "pipewire-0")); err == nil && !info.IsDir() {
		deps.pipewireOK = true
	}
	return deps
}

type portalStream struct {
	nodeID uint32
	width  int
	height int
}

type portalScreenCast interface {
	Open(ctx context.Context) (portalStream, error)
	Close()
}

type gdbusPortalScreenCast struct {
	gdbus         string
	sessionHandle string
	mu            sync.Mutex
}

func (p *gdbusPortalScreenCast) Open(ctx context.Context) (portalStream, error) {
	token := fmt.Sprintf("vamp_%d", time.Now().UnixNano())
	// 1. CreateSession
	createOut, err := exec.CommandContext(ctx, p.gdbus, "call", "--session",
		"--dest", "org.freedesktop.portal.Desktop",
		"--object-path", "/org/freedesktop/portal/desktop",
		"--method", "org.freedesktop.portal.ScreenCast.CreateSession",
		fmt.Sprintf("{'handle_token': <'%s'>, 'session_handle_token': <'%s_s'>}", token, token),
	).Output()
	if err != nil {
		return portalStream{}, errPortalDenied
	}
	sessionHandle, err := parsePortalHandle(string(createOut))
	if err != nil {
		return portalStream{}, err
	}
	p.mu.Lock()
	p.sessionHandle = sessionHandle
	p.mu.Unlock()

	// 2. SelectSources (monitor or window, embedded cursor)
	if _, err := exec.CommandContext(ctx, p.gdbus, "call", "--session",
		"--dest", "org.freedesktop.portal.Desktop",
		"--object-path", "/org/freedesktop/portal/desktop",
		"--method", "org.freedesktop.portal.ScreenCast.SelectSources",
		sessionHandle,
		fmt.Sprintf("{'handle_token': <'%s_sel'>, 'types': <uint32 3>, 'cursor_mode': <uint32 2>, 'multiple': <false>}", token),
	).Output(); err != nil {
		p.Close()
		return portalStream{}, errPortalDenied
	}

	// 3. Start ScreenCast session
	startOut, err := exec.CommandContext(ctx, p.gdbus, "call", "--session",
		"--dest", "org.freedesktop.portal.Desktop",
		"--object-path", "/org/freedesktop/portal/desktop",
		"--method", "org.freedesktop.portal.ScreenCast.Start",
		sessionHandle, "",
		fmt.Sprintf("{'handle_token': <'%s_start'>}", token),
	).Output()
	if err != nil {
		p.Close()
		return portalStream{}, errPortalDenied
	}
	stream, err := parsePortalStreams(string(startOut))
	if err != nil {
		p.Close()
		return portalStream{}, err
	}
	return stream, nil
}

func (p *gdbusPortalScreenCast) Close() {
	p.mu.Lock()
	handle := p.sessionHandle
	p.sessionHandle = ""
	p.mu.Unlock()
	if handle == "" || p.gdbus == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = exec.CommandContext(ctx, p.gdbus, "call", "--session",
		"--dest", "org.freedesktop.portal.Desktop",
		"--object-path", handle,
		"--method", "org.freedesktop.portal.Session.Close",
	).Run()
}

func parsePortalHandle(output string) (string, error) {
	match := portalHandlePattern.FindString(output)
	if match == "" {
		return "", errPortalDenied
	}
	return match, nil
}

func parsePortalStreams(output string) (portalStream, error) {
	target := output
	if _, rest, ok := strings.Cut(output, "'streams'"); ok {
		target = rest
	}
	match := portalStreamPattern.FindStringSubmatch(target)
	if len(match) < 3 {
		return portalStream{}, errPortalDenied
	}
	nodeID, err := strconv.ParseUint(match[1], 10, 32)
	if err != nil || nodeID == 0 {
		return portalStream{}, errPortalDenied
	}
	stream := portalStream{nodeID: uint32(nodeID)}
	if sizeMatch := portalSizePattern.FindStringSubmatch(match[2]); len(sizeMatch) == 3 {
		w, errW := strconv.Atoi(sizeMatch[1])
		h, errH := strconv.Atoi(sizeMatch[2])
		if errW == nil && errH == nil && w > 0 && h > 0 {
			stream.width, stream.height = w, h
		}
	}
	return stream, nil
}

func pipewireSourceArgs(nodeID uint32, width, height int) []string {
	caps := "video/x-raw,format=BGRx,framerate=24/1"
	if width > 0 && height > 0 {
		caps += fmt.Sprintf(",width=%d,height=%d", width, height)
	}
	return []string{
		"-q",
		"pipewiresrc", "path=" + strconv.FormatUint(uint64(nodeID), 10), "do-timestamp=true",
		"!", "videoconvert",
		"!", caps,
		"!", "fdsink", "fd=1",
	}
}

type waylandCaptureBackend struct {
	env      waylandProbeEnv
	deps     waylandDependencies
	encoder  videoEncoder
	portal   func() portalScreenCast
	fallback captureBackend
}

func newWaylandCaptureBackend(ffmpeg string, encoder videoEncoder, fallback captureBackend) *waylandCaptureBackend {
	env := defaultWaylandProbeEnv()
	deps := probeWaylandDependencies(env)
	if ffmpeg != "" {
		deps.ffmpeg = ffmpeg
	}
	return &waylandCaptureBackend{
		env:     env,
		deps:    deps,
		encoder: encoder,
		portal: func() portalScreenCast {
			return &gdbusPortalScreenCast{gdbus: deps.gdbus}
		},
		fallback: fallback,
	}
}

func (b *waylandCaptureBackend) Name() string { return string(backendWayland) }

func (b *waylandCaptureBackend) Available() bool {
	if detectSessionBackend(b.env.getenv) != backendWayland {
		return false
	}
	return b.deps.portalOK && b.deps.pipewireOK && b.deps.gdbus != "" && b.deps.gstLaunch != "" && b.deps.ffmpeg != ""
}

func (b *waylandCaptureBackend) Start(ctx context.Context, target uint32, g geometry, preset string, active func() bool) (*capture, error) {
	if !b.Available() {
		if b.fallback != nil && b.fallback.Available() {
			return b.fallback.Start(ctx, target, g, preset, active)
		}
		return nil, errWaylandUnavailable
	}
	portal := b.portal()
	stream, err := portal.Open(ctx)
	if err != nil {
		if b.fallback != nil && b.fallback.Available() {
			return b.fallback.Start(ctx, target, g, preset, active)
		}
		return nil, err
	}
	srcW, srcH := g.Width, g.Height
	if stream.width > 0 && stream.height > 0 {
		srcW, srcH = stream.width, stream.height
	}
	if srcW <= 0 || srcH <= 0 || srcW*srcH > 4096*2304 {
		portal.Close()
		return nil, errWaylandUnavailable
	}
	dstW, dstH := dimensions(geometry{Width: srcW, Height: srcH}, preset)
	if dstW == 0 {
		portal.Close()
		return nil, errWaylandUnavailable
	}

	enc := b.encoder
	if enc.name == "" {
		enc = softwareEncoder()
	}

	capCtx, cancel := context.WithCancel(ctx)
	frames := make(chan encodedFrame, 2)
	done := make(chan struct{})
	c := &capture{
		stop:             cancel,
		frames:           frames,
		done:             done,
		keyframeReq:      make(chan struct{}, 1),
		keyframeCooldown: defaultKeyframeCooldown,
	}
	c.setDimensions(dstW, dstH)

	go func() {
		defer close(done)
		defer close(frames)
		defer portal.Close()
		activeEnc := enc
		triedFallback := false
		for capCtx.Err() == nil && active() {
			emitted, keyframeRestart, err := runPipeWireGeneration(capCtx, b.deps.gstLaunch, b.deps.ffmpeg, activeEnc, stream.nodeID, srcW, srcH, dstW, dstH, c.keyframeReq, frames, &c.width, &c.height)
			if keyframeRestart && capCtx.Err() == nil && active() {
				continue
			}
			if !emitted && activeEnc.kind != encoderX264 && !triedFallback && capCtx.Err() == nil {
				triedFallback = true
				activeEnc = softwareEncoder()
				continue
			}
			_ = err
			return
		}
	}()

	return c, nil
}

func runPipeWireGeneration(
	parent context.Context,
	gstLaunch, ffmpeg string,
	enc videoEncoder,
	nodeID uint32,
	srcW, srcH, dstW, dstH int,
	keyframeReq <-chan struct{},
	frames chan<- encodedFrame,
	outW, outH *atomic.Int64,
) (emitted bool, keyframeRestart bool, err error) {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()

	outW.Store(int64(dstW))
	outH.Store(int64(dstH))

	pwCmd := exec.CommandContext(ctx, gstLaunch, pipewireSourceArgs(nodeID, srcW, srcH)...)
	pwOut, err := pwCmd.StdoutPipe()
	if err != nil {
		return false, false, err
	}

	ffCmd := exec.CommandContext(ctx, ffmpeg, enc.ffmpegArgs(srcW, srcH, dstW, dstH)...)
	ffIn, err := ffCmd.StdinPipe()
	if err != nil {
		pwOut.Close()
		return false, false, err
	}
	ffOut, err := ffCmd.StdoutPipe()
	if err != nil {
		pwOut.Close()
		ffIn.Close()
		return false, false, err
	}

	if err := pwCmd.Start(); err != nil {
		pwOut.Close()
		ffIn.Close()
		ffOut.Close()
		return false, false, err
	}
	if err := ffCmd.Start(); err != nil {
		cancel()
		pwOut.Close()
		ffIn.Close()
		ffOut.Close()
		_ = pwCmd.Wait()
		return false, false, err
	}

	var kfFlag atomic.Bool
	kfDone := make(chan struct{})
	go func() {
		defer close(kfDone)
		select {
		case <-ctx.Done():
		case <-keyframeReq:
			kfFlag.Store(true)
			cancel()
		}
	}()

	copyDone := make(chan struct{})
	go func() {
		defer close(copyDone)
		defer ffIn.Close()
		_, _ = io.Copy(ffIn, pwOut)
		pwOut.Close()
	}()

	readErr := readH264(ffOut, func(frame encodedFrame) error {
		emitted = true
		frame.width, frame.height = dstW, dstH
		frame.sourceWidth, frame.sourceHeight = srcW, srcH
		select {
		case <-ctx.Done():
			return ctx.Err()
		case frames <- frame:
			return nil
		}
	})

	cancel()
	_ = pwCmd.Wait()
	_ = ffCmd.Wait()
	<-copyDone
	<-kfDone
	return emitted, kfFlag.Load(), readErr
}

func selectCaptureBackend(getenv func(string) string, ffmpeg string, enc videoEncoder, wayland *waylandCaptureBackend, x11Allowed bool) (captureBackend, bool, error) {
	x11 := &x11CaptureBackend{ffmpeg: ffmpeg, encoder: enc}
	if detectSessionBackend(getenv) == backendWayland {
		if wayland == nil {
			var fallback captureBackend
			if x11Allowed {
				fallback = x11
			}
			wayland = newWaylandCaptureBackend(ffmpeg, enc, fallback)
		}
		if wayland.Available() {
			return wayland, false, nil
		}
		if x11Allowed && x11.Available() {
			return x11, true, nil
		}
		return nil, false, errWaylandUnavailable
	}
	return x11, false, nil
}
