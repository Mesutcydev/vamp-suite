package main

import (
	"errors"
	"os"
	"slices"
	"testing"
)

func TestDetectSessionBackend(t *testing.T) {
	cases := []struct {
		name string
		env  map[string]string
		want sessionBackend
	}{
		{"explicit wayland", map[string]string{"XDG_SESSION_TYPE": "wayland"}, backendWayland},
		{"explicit wayland upper", map[string]string{"XDG_SESSION_TYPE": " WAYLAND "}, backendWayland},
		{"explicit x11", map[string]string{"XDG_SESSION_TYPE": "x11", "WAYLAND_DISPLAY": "wayland-0"}, backendX11},
		{"wayland display only", map[string]string{"WAYLAND_DISPLAY": "wayland-0"}, backendWayland},
		{"both empty defaults x11", map[string]string{}, backendX11},
		{"display set defaults x11", map[string]string{"DISPLAY": ":0"}, backendX11},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := detectSessionBackend(func(k string) string { return tc.env[k] })
			if got != tc.want {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
		})
	}
}

func makeWaylandEnv(envMap map[string]string, bins map[string]bool, hasPipeWire bool) waylandProbeEnv {
	return waylandProbeEnv{
		getenv: func(k string) string { return envMap[k] },
		lookPath: func(name string) (string, error) {
			if bins[name] {
				return "/usr/bin/" + name, nil
			}
			return "", errors.New("not found")
		},
		stat: func(path string) (os.FileInfo, error) {
			if hasPipeWire {
				return fakeFileInfo{}, nil
			}
			return nil, os.ErrNotExist
		},
		uid: func() int { return 1000 },
	}
}

func TestWaylandBackendAvailability(t *testing.T) {
	fullEnv := map[string]string{
		"XDG_SESSION_TYPE":         "wayland",
		"DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/1000/bus",
		"XDG_RUNTIME_DIR":          "/run/user/1000",
	}
	fullBins := map[string]bool{"gdbus": true, "gst-launch-1.0": true, "ffmpeg": true}

	makeBackend := func(env waylandProbeEnv) *waylandCaptureBackend {
		return &waylandCaptureBackend{env: env, deps: probeWaylandDependencies(env)}
	}

	if !makeBackend(makeWaylandEnv(fullEnv, fullBins, true)).Available() {
		t.Fatal("expected complete Wayland backend to be available")
	}
	if makeBackend(makeWaylandEnv(fullEnv, fullBins, false)).Available() {
		t.Fatal("expected missing PipeWire socket to make Wayland unavailable")
	}
	if makeBackend(makeWaylandEnv(map[string]string{"XDG_SESSION_TYPE": "wayland"}, fullBins, true)).Available() {
		t.Fatal("expected missing DBUS_SESSION_BUS_ADDRESS to make Wayland unavailable")
	}
	for _, missing := range []string{"gdbus", "gst-launch-1.0", "ffmpeg"} {
		bins := map[string]bool{"gdbus": true, "gst-launch-1.0": true, "ffmpeg": true}
		delete(bins, missing)
		if makeBackend(makeWaylandEnv(fullEnv, bins, true)).Available() {
			t.Fatalf("expected missing %s to make Wayland unavailable", missing)
		}
	}
}

func TestSelectCaptureBackendFallback(t *testing.T) {
	waylandEnv := func(k string) string {
		if k == "XDG_SESSION_TYPE" {
			return "wayland"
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
		"DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/1000/bus",
	}, map[string]bool{"gdbus": true, "gst-launch-1.0": true, "ffmpeg": true}, true)
	availWayland := &waylandCaptureBackend{env: availEnv, deps: probeWaylandDependencies(availEnv)}

	b, fellBack, err := selectCaptureBackend(waylandEnv, "/usr/bin/ffmpeg", softwareEncoder(), availWayland, true)
	if err != nil || fellBack || b.Name() != "wayland" {
		t.Fatalf("expected wayland backend without fallback, got name=%q fellBack=%v err=%v", b.Name(), fellBack, err)
	}

	unavailWayland := &waylandCaptureBackend{env: availEnv}
	b, fellBack, err = selectCaptureBackend(waylandEnv, "/usr/bin/ffmpeg", softwareEncoder(), unavailWayland, true)
	if err != nil || !fellBack || b.Name() != "x11" {
		t.Fatalf("expected fallback to x11, got name=%q fellBack=%v err=%v", b.Name(), fellBack, err)
	}

	if _, _, err := selectCaptureBackend(waylandEnv, "/usr/bin/ffmpeg", softwareEncoder(), unavailWayland, false); !errors.Is(err, errWaylandUnavailable) {
		t.Fatalf("expected errWaylandUnavailable without XWayland fallback, got %v", err)
	}

	b, fellBack, err = selectCaptureBackend(x11Env, "/usr/bin/ffmpeg", softwareEncoder(), nil, true)
	if err != nil || fellBack || b.Name() != "x11" {
		t.Fatalf("expected x11 backend, got name=%q fellBack=%v err=%v", b.Name(), fellBack, err)
	}
}

func TestParsePortalHandle(t *testing.T) {
	handle, err := parsePortalHandle("(objectpath '/org/freedesktop/portal/desktop/request/1_42/vamp_1',)")
	if err != nil || handle != "/org/freedesktop/portal/desktop/request/1_42/vamp_1" {
		t.Fatalf("unexpected handle: %q, err=%v", handle, err)
	}
	if _, err := parsePortalHandle("(objectpath '/invalid/path',)"); !errors.Is(err, errPortalDenied) {
		t.Fatalf("expected errPortalDenied, got %v", err)
	}
}

func TestParsePortalStreams(t *testing.T) {
	s, err := parsePortalStreams("(uint32 0, {'streams': <[(uint32 77, {'position': <(0, 0)>, 'size': <(1920, 1080)>})]>})")
	if err != nil || s.nodeID != 77 || s.width != 1920 || s.height != 1080 {
		t.Fatalf("unexpected stream: %+v, err=%v", s, err)
	}
	s, err = parsePortalStreams("[(uint32 42, {})]")
	if err != nil || s.nodeID != 42 || s.width != 0 || s.height != 0 {
		t.Fatalf("unexpected minimal stream: %+v, err=%v", s, err)
	}
	if _, err := parsePortalStreams("[(uint32 0, {})]"); !errors.Is(err, errPortalDenied) {
		t.Fatalf("expected errPortalDenied for nodeID 0, got %v", err)
	}
}

func TestPipewireSourceArgs(t *testing.T) {
	args := pipewireSourceArgs(77, 1280, 720)
	for _, want := range []string{"pipewiresrc", "path=77", "video/x-raw,format=BGRx,framerate=24/1,width=1280,height=720", "fdsink", "fd=1"} {
		if !slices.Contains(args, want) {
			t.Errorf("missing %q in %v", want, args)
		}
	}
}
