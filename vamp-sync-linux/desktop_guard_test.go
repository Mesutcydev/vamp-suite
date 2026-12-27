package main

import (
	"context"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

func TestParseDBusSignalLine(t *testing.T) {
	sessionPath := "/org/freedesktop/login1/session/_32"
	cases := []struct {
		name string
		line string
		path string
		want dbusEvent
	}{
		{
			name: "matching session Lock fails closed",
			line: "signal time=1.0 sender=:1.5 -> destination=(null destination) serial=9 path=/org/freedesktop/login1/session/_32; interface=org.freedesktop.login1.Session; member=Lock",
			path: sessionPath,
			want: dbusEventLock,
		},
		{
			name: "other session Lock ignored",
			line: "signal time=1.0 sender=:1.5 -> destination=(null destination) serial=9 path=/org/freedesktop/login1/session/_99; interface=org.freedesktop.login1.Session; member=Lock",
			path: sessionPath,
			want: dbusEventNone,
		},
		{
			name: "unknown session path Lock rechecks",
			line: "signal time=1.0 sender=:1.5 -> destination=(null destination) serial=9 path=/org/freedesktop/login1/session/_32; interface=org.freedesktop.login1.Session; member=Lock",
			path: "",
			want: dbusEventRecheck,
		},
		{
			name: "Unlock always rechecks",
			line: "signal time=1.0 sender=:1.5 -> destination=(null destination) serial=10 path=/org/freedesktop/login1/session/_32; interface=org.freedesktop.login1.Session; member=Unlock",
			path: sessionPath,
			want: dbusEventRecheck,
		},
		{
			name: "PropertiesChanged rechecks",
			line: "signal time=1.0 sender=:1.5 -> destination=(null destination) serial=11 path=/org/freedesktop/login1/session/_32; interface=org.freedesktop.DBus.Properties; member=PropertiesChanged",
			path: sessionPath,
			want: dbusEventRecheck,
		},
		{
			name: "PrepareForSleep rechecks",
			line: "signal time=1.0 sender=:1.5 -> destination=(null destination) serial=12 path=/org/freedesktop/login1; interface=org.freedesktop.login1.Manager; member=PrepareForSleep",
			path: sessionPath,
			want: dbusEventRecheck,
		},
		{
			name: "non-signal line ignored",
			line: "   boolean true",
			path: sessionPath,
			want: dbusEventNone,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := parseDBusSignalLine(tc.line, tc.path); got != tc.want {
				t.Fatalf("got %v, want %v", got, tc.want)
			}
		})
	}
}

func TestDesktopGuardEvaluateProps(t *testing.T) {
	g := &desktopGuard{id: "2", display: ":0"}
	valid := "Active=yes\nLockedHint=no\nRemote=no\nType=x11\nUser=1000\nDisplay=:0.0\n"
	if !g.evaluateProps(valid, "1000") {
		t.Fatal("expected valid x11 props to be accepted")
	}
	for name, props := range map[string]string{
		"locked":        "Active=yes\nLockedHint=yes\nRemote=no\nType=x11\nUser=1000\nDisplay=:0\n",
		"inactive":      "Active=no\nLockedHint=no\nRemote=no\nType=x11\nUser=1000\nDisplay=:0\n",
		"remote":        "Active=yes\nLockedHint=no\nRemote=yes\nType=x11\nUser=1000\nDisplay=:0\n",
		"wrong type":    "Active=yes\nLockedHint=no\nRemote=no\nType=tty\nUser=1000\nDisplay=:0\n",
		"wrong uid":     "Active=yes\nLockedHint=no\nRemote=no\nType=x11\nUser=1001\nDisplay=:0\n",
		"wrong display": "Active=yes\nLockedHint=no\nRemote=no\nType=x11\nUser=1000\nDisplay=:1\n",
	} {
		if g.evaluateProps(props, "1000") {
			t.Errorf("%s: expected props to be rejected", name)
		}
	}

	wg := &desktopGuard{id: "3", sessionType: "wayland"}
	waylandValid := "Active=yes\nLockedHint=no\nRemote=no\nType=wayland\nUser=1000\nDisplay=\n"
	if !wg.evaluateProps(waylandValid, "1000") {
		t.Fatal("expected valid wayland props to be accepted")
	}
}

func TestDesktopGuardWatchFallback(t *testing.T) {
	dir := t.TempDir()
	fakeLoginctl := filepath.Join(dir, "loginctl")
	// Script returns locked session immediately.
	script := "#!/bin/sh\necho Active=no\n"
	if err := os.WriteFile(fakeLoginctl, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	g := &desktopGuard{
		id:           "2",
		display:      ":0",
		loginctl:     fakeLoginctl,
		dbusMonitor:  filepath.Join(dir, "missing-dbus-monitor"),
		pollInterval: 20 * time.Millisecond,
	}
	g.active.Store(true)

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	var dbusUnavailable atomic.Bool
	changed := make(chan bool, 1)
	done := make(chan struct{})
	go func() {
		defer close(done)
		g.watch(ctx, func(ok bool) {
			select {
			case changed <- ok:
			default:
			}
		}, func() {
			dbusUnavailable.Store(true)
		})
	}()

	select {
	case ok := <-changed:
		if ok {
			t.Fatal("expected fallback poll to mark desktop unavailable")
		}
	case <-time.After(1 * time.Second):
		t.Fatal("timed out waiting for fallback poll transition")
	}
	if !dbusUnavailable.Load() {
		t.Fatal("expected onDBusUnavailable callback")
	}
	cancel()
	<-done
}
