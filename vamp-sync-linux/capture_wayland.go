package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
)

type sessionBackend string

const (
	backendX11     sessionBackend = "x11"
	backendWayland sessionBackend = "wayland"
)

var errWaylandUnavailable = errors.New("Wayland capture backend is unavailable")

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

func pipewireSourceArgs(nodeID uint32, width, height int) []string {
	caps := fmt.Sprintf("video/x-raw,format=BGRx,framerate=%d/1", portalFPS)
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
	geometry atomic.Pointer[geometry]
}

// desktopGeometrySource is implemented by capture backends that know the
// desktop pixel size without an X11 connection.
type desktopGeometrySource interface {
	DesktopGeometry() (geometry, bool)
}

func (b *waylandCaptureBackend) DesktopGeometry() (geometry, bool) {
	if g := b.geometry.Load(); g != nil && g.Width > 0 && g.Height > 0 {
		return *g, true
	}
	return geometry{}, false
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
	b.geometry.Store(&geometry{Width: srcW, Height: srcH})
	dstW, dstH := dimensions(geometry{Width: srcW, Height: srcH}, preset)
	if dstW == 0 {
		portal.Close()
		return nil, errWaylandUnavailable
	}

	enc := b.encoder
	if enc.name == "" {
		enc = softwareEncoder()
	}
	enc = enc.withFPS(portalFPS)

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
				activeEnc = softwareEncoder().withFPS(portalFPS)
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

// chooseSessionDesktop selects the capture backend for a session. On Wayland it
// prefers the portal backend and does not probe X11 while the portal is usable.
// X11 is considered only when the portal is unavailable, an X11 display is
// present, and the caller's readiness check confirms X11 is actually usable.
func chooseSessionDesktop(getenv func(string) string, ffmpeg string, enc videoEncoder, hasDisplay bool, wayland *waylandCaptureBackend, x11Ready func() bool) (captureBackend, bool, error) {
	if detectSessionBackend(getenv) == backendWayland {
		backend, fellBack, err := selectCaptureBackend(getenv, ffmpeg, enc, wayland, false)
		if err == nil {
			return backend, fellBack, nil
		}
		if hasDisplay && (x11Ready == nil || x11Ready()) {
			if fallback, fallbackFell, fallbackErr := selectCaptureBackend(getenv, ffmpeg, enc, wayland, true); fallbackErr == nil {
				return fallback, fallbackFell, nil
			}
		}
		return nil, false, err
	}
	return selectCaptureBackend(getenv, ffmpeg, enc, wayland, hasDisplay)
}

// sessionUsesX11Desktop reports whether a session with the selected backend
// needs a native X11 display for bounds, window enumeration and input. A Wayland
// portal backend must not open X11.
func sessionUsesX11Desktop(backend captureBackend) bool {
	return backend == nil || backend.Name() == string(backendX11)
}

// nativeDesktop reports whether the session talks to X11 or Hyprland directly.
// Other Wayland desktops only offer the portal: a view-only desktop stream.
func (h *host) nativeDesktop() bool {
	return h.wayland || sessionUsesX11Desktop(h.backend)
}
