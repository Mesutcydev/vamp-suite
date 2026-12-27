package main

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakePortalMonitor struct {
	mu        sync.Mutex
	responses map[string][]string
	waited    []string
	closed    bool
	timeout   bool
}

func (m *fakePortalMonitor) wait(requestPath string, timeout time.Duration) (portalResponse, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.waited = append(m.waited, requestPath)
	if m.timeout {
		return portalResponse{}, errPortalTimeout
	}
	lines := m.responses[requestPath]
	if len(lines) == 0 {
		return portalResponse{}, errPortalTimeout
	}
	line := lines[0]
	m.responses[requestPath] = lines[1:]
	response, ok := parsePortalResponseLine(line, requestPath)
	if !ok {
		return portalResponse{}, errPortalDenied
	}
	return response, nil
}

func (m *fakePortalMonitor) close() {
	m.mu.Lock()
	m.closed = true
	m.mu.Unlock()
}

type fakePortalBus struct {
	mu      sync.Mutex
	stream  *fakePortalMonitor
	replies map[string]string
	calls   []string
	closed  []string
}

func (b *fakePortalBus) call(ctx context.Context, objectPath, method string, args ...string) (string, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.calls = append(b.calls, method)
	if strings.HasSuffix(method, ".Close") {
		b.closed = append(b.closed, objectPath)
		return "()", nil
	}
	if reply, ok := b.replies[method]; ok {
		return reply, nil
	}
	return "", errors.New("missing reply")
}

func (b *fakePortalBus) monitor(ctx context.Context) (portalMonitor, error) {
	return b.stream, nil
}

func portalTestPaths() (create, selectSources, start, session string) {
	base := "/org/freedesktop/portal/desktop"
	return base + "/request/1_1/create", base + "/request/1_1/select", base + "/request/1_1/start", base + "/session/1_1/vamp_s"
}

func TestPortalOpenAwaitsResponseSignals(t *testing.T) {
	create, selectSources, start, session := portalTestPaths()
	monitor := &fakePortalMonitor{responses: map[string][]string{
		create: {create + ": org.freedesktop.portal.Request.Response (uint32 0, {'session_handle': <'" + session + "'>})"},
		selectSources: {selectSources + ": org.freedesktop.portal.Request.Response (uint32 0, {})"},
		start: {start + ": org.freedesktop.portal.Request.Response (uint32 0, {'streams': <[(uint32 77, {'position': <(0, 0)>, 'size': <(1920, 1080)>})]>})"},
	}}
	bus := &fakePortalBus{stream: monitor, replies: map[string]string{
		screenCastInterface + ".CreateSession":    "(objectpath '" + create + "',)",
		screenCastInterface + ".SelectSources":    "(objectpath '" + selectSources + "',)",
		screenCastInterface + ".Start":            "(objectpath '" + start + "',)",
	}}
	portal := &gdbusPortalScreenCast{bus: bus, timeout: time.Second}
	stream, err := portal.Open(context.Background())
	if err != nil {
		t.Fatalf("Open failed: %v", err)
	}
	if stream.nodeID != 77 || stream.width != 1920 || stream.height != 1080 {
		t.Fatalf("unexpected stream: %+v", stream)
	}
	if len(monitor.waited) != 3 || monitor.waited[0] != create || monitor.waited[1] != selectSources || monitor.waited[2] != start {
		t.Fatalf("response signals not correlated by request path: %v", monitor.waited)
	}
	if len(bus.calls) != 3 || bus.calls[0] != screenCastInterface+".CreateSession" ||
		bus.calls[1] != screenCastInterface+".SelectSources" || bus.calls[2] != screenCastInterface+".Start" {
		t.Fatalf("unexpected portal calls: %v", bus.calls)
	}
	if !monitor.closed {
		t.Fatal("monitor was not closed")
	}
	portal.Close()
	if len(bus.closed) != 1 || bus.closed[0] != session {
		t.Fatalf("session handle was not closed: %v", bus.closed)
	}
}

func TestPortalOpenHandlesCancelledRequest(t *testing.T) {
	create, selectSources, _, session := portalTestPaths()
	monitor := &fakePortalMonitor{responses: map[string][]string{
		create:        {create + ": org.freedesktop.portal.Request.Response (uint32 0, {'session_handle': <'" + session + "'>})"},
		selectSources: {selectSources + ": org.freedesktop.portal.Request.Response (uint32 1, {})"},
	}}
	bus := &fakePortalBus{stream: monitor, replies: map[string]string{
		screenCastInterface + ".CreateSession": "(objectpath '" + create + "',)",
		screenCastInterface + ".SelectSources": "(objectpath '" + selectSources + "',)",
	}}
	portal := &gdbusPortalScreenCast{bus: bus, timeout: time.Second}
	if _, err := portal.Open(context.Background()); !errors.Is(err, errPortalCancelled) {
		t.Fatalf("expected cancellation error, got %v", err)
	}
	found := false
	for _, path := range bus.closed {
		if path == session {
			found = true
		}
	}
	if !found {
		t.Fatalf("cancelled portal session was not closed: %v", bus.closed)
	}
}

func TestPortalOpenTimesOutAndClosesRequest(t *testing.T) {
	create, _, _, _ := portalTestPaths()
	monitor := &fakePortalMonitor{timeout: true}
	bus := &fakePortalBus{stream: monitor, replies: map[string]string{
		screenCastInterface + ".CreateSession": "(objectpath '" + create + "',)",
	}}
	portal := &gdbusPortalScreenCast{bus: bus, timeout: time.Second}
	if _, err := portal.Open(context.Background()); !errors.Is(err, errPortalTimeout) {
		t.Fatalf("expected timeout error, got %v", err)
	}
	if len(bus.closed) != 1 || bus.closed[0] != create || bus.calls[len(bus.calls)-1] != portalRequestInterface+".Close" {
		t.Fatalf("timed-out request was not closed: calls=%v closed=%v", bus.calls, bus.closed)
	}
}

func TestPortalOpenRespectsContextCancellation(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	monitor := &fakePortalMonitor{timeout: true}
	bus := &fakePortalBus{stream: monitor}
	portal := &gdbusPortalScreenCast{bus: bus, timeout: time.Second}
	if _, err := portal.Open(ctx); err == nil {
		t.Fatal("expected error for cancelled context")
	}
}

func TestParsePortalResponseLineAndHandles(t *testing.T) {
	path := "/org/freedesktop/portal/desktop/request/1_42/vamp_1"
	response, ok := parsePortalResponseLine(path+": org.freedesktop.portal.Request.Response (uint32 2, {'a': <uint32 1>})", path)
	if !ok || response.Code != 2 || !strings.Contains(response.Results, "'a'") {
		t.Fatalf("unexpected response: %+v ok=%v", response, ok)
	}
	if _, ok := parsePortalResponseLine(path+": org.freedesktop.portal.Session.Closed ()", path); ok {
		t.Fatal("accepted a non-Response signal")
	}
	if _, ok := parsePortalResponseLine("/other: org.freedesktop.portal.Request.Response (uint32 0, {})", path); ok {
		t.Fatal("accepted a signal for another request path")
	}
	request, err := parsePortalRequestPath("(objectpath '" + path + "',)")
	if err != nil || request != path {
		t.Fatalf("unexpected request path: %q err=%v", request, err)
	}
	session, err := parsePortalSessionHandle("{'session_handle': <'/org/freedesktop/portal/desktop/session/1_42/vamp_1_s'>}")
	if err != nil || session != "/org/freedesktop/portal/desktop/session/1_42/vamp_1_s" {
		t.Fatalf("unexpected session handle: %q err=%v", session, err)
	}
	if _, err := parsePortalRequestPath("(objectpath '/org/freedesktop/portal/desktop/session/1_1/x',)"); !errors.Is(err, errPortalDenied) {
		t.Fatalf("accepted a non-request path, err=%v", err)
	}
}

func TestChooseSessionDesktopPrefersPortalOnWayland(t *testing.T) {
	waylandEnv := func(k string) string {
		switch k {
		case "XDG_SESSION_TYPE", "WAYLAND_DISPLAY":
			return "wayland"
		case "DISPLAY":
			return ":0"
		}
		return ""
	}
	x11Env := func(k string) string {
		if k == "XDG_SESSION_TYPE" {
			return "x11"
		}
		return ""
	}
	availEnv := makeWaylandEnv(map[string]string{
		"XDG_SESSION_TYPE":         "wayland",
		"WAYLAND_DISPLAY":          "wayland-0",
		"DISPLAY":                  ":0",
		"DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/1000/bus",
	}, map[string]bool{"gdbus": true, "gst-launch-1.0": true, "ffmpeg": true}, true)
	available := &waylandCaptureBackend{env: availEnv, deps: probeWaylandDependencies(availEnv)}
	unavailable := &waylandCaptureBackend{env: availEnv}

	x11Probed := false
	x11Ready := func() bool { x11Probed = true; return true }

	b, fellBack, err := chooseSessionDesktop(waylandEnv, "/usr/bin/ffmpeg", softwareEncoder(), true, available, x11Ready)
	if err != nil || fellBack || b.Name() != "wayland" {
		t.Fatalf("expected Wayland portal backend, got name=%q fellBack=%v err=%v", b.Name(), fellBack, err)
	}
	if x11Probed {
		t.Fatal("Wayland session probed X11 while the portal backend was available")
	}

	b, fellBack, err = chooseSessionDesktop(waylandEnv, "/usr/bin/ffmpeg", softwareEncoder(), true, unavailable, x11Ready)
	if err != nil || !fellBack || b.Name() != "x11" || !x11Probed {
		t.Fatalf("expected X11 fallback after portal failure, got name=%q fellBack=%v probed=%v err=%v", b.Name(), fellBack, x11Probed, err)
	}

	x11Probed = false
	alwaysFail := func() bool { x11Probed = true; return false }
	if _, _, err := chooseSessionDesktop(waylandEnv, "/usr/bin/ffmpeg", softwareEncoder(), true, unavailable, alwaysFail); !errors.Is(err, errWaylandUnavailable) {
		t.Fatalf("expected errWaylandUnavailable when X11 is not usable, got %v", err)
	}
	if !x11Probed {
		t.Fatal("expected X11 readiness check before X11 fallback")
	}

	x11Probed = false
	if _, _, err := chooseSessionDesktop(waylandEnv, "/usr/bin/ffmpeg", softwareEncoder(), false, unavailable, x11Ready); !errors.Is(err, errWaylandUnavailable) || x11Probed {
		t.Fatalf("expected no X11 fallback without DISPLAY, got probed=%v err=%v", x11Probed, err)
	}

	if b, fellBack, err := chooseSessionDesktop(x11Env, "/usr/bin/ffmpeg", softwareEncoder(), true, nil, x11Ready); err != nil || fellBack || b.Name() != "x11" {
		t.Fatalf("expected X11 backend for X11 session, got name=%q fellBack=%v err=%v", b.Name(), fellBack, err)
	}
}

func TestSessionUsesX11Desktop(t *testing.T) {
	if !sessionUsesX11Desktop(nil) || !sessionUsesX11Desktop(&x11CaptureBackend{}) {
		t.Fatal("X11 and legacy sessions must use the X11 desktop")
	}
	if sessionUsesX11Desktop(&waylandCaptureBackend{}) {
		t.Fatal("Wayland portal sessions must not use the X11 desktop")
	}
}

func TestWaylandDesktopGeometry(t *testing.T) {
	b := &waylandCaptureBackend{}
	if _, ok := b.DesktopGeometry(); ok {
		t.Fatal("geometry should be unknown before the portal stream starts")
	}
	b.geometry.Store(&geometry{Width: 1920, Height: 1080})
	if g, ok := b.DesktopGeometry(); !ok || g.Width != 1920 || g.Height != 1080 {
		t.Fatalf("unexpected geometry: %+v ok=%v", g, ok)
	}
}
