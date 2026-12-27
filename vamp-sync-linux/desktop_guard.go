package main

import (
	"bufio"
	"context"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

const (
	dbusReconcileInterval = 15 * time.Second
	fallbackPollInterval  = 5 * time.Second
)

type dbusEvent int

const (
	dbusEventNone dbusEvent = iota
	dbusEventLock
	dbusEventRecheck
)

type desktopGuard struct {
	id, display, loginctl string
	sessionType           string // defaults to "x11" when empty
	dbusMonitor           string // optional path to dbus-monitor
	sessionPath           string // optional /org/freedesktop/login1/session/... path
	pollInterval          time.Duration
	reconcileInterval     time.Duration
	active                atomic.Bool
}

func (g *desktopGuard) expectedType() string {
	if g.sessionType != "" {
		return g.sessionType
	}
	return "x11"
}

func (g *desktopGuard) check(parent context.Context) bool {
	ctx, cancel := context.WithTimeout(parent, 450*time.Millisecond)
	defer cancel()
	output, err := exec.CommandContext(ctx, g.loginctl, "show-session", g.id,
		"-p", "Active", "-p", "LockedHint", "-p", "Remote", "-p", "Type", "-p", "User", "-p", "Display").Output()
	if err != nil {
		return false
	}
	return g.evaluateProps(string(output), strconv.Itoa(os.Getuid()))
}

func (g *desktopGuard) evaluateProps(output, uid string) bool {
	props := map[string]string{}
	for _, line := range strings.Split(output, "\n") {
		key, value, ok := strings.Cut(line, "=")
		if ok {
			props[key] = value
		}
	}
	expected := g.expectedType()
	displayOK := expected != "x11" || props["Display"] == "" ||
		strings.TrimSuffix(props["Display"], ".0") == strings.TrimSuffix(g.display, ".0")
	return props["Active"] == "yes" && props["LockedHint"] == "no" && props["Remote"] == "no" &&
		props["Type"] == expected && props["User"] == uid && displayOK
}

// lookupLoginSessionPath resolves the org.freedesktop.login1 object path for g.id
// using busctl when available. An empty return value is safe and falls back to
// rechecking on any session signal.
func lookupLoginSessionPath(ctx context.Context, sessionID string) string {
	busctl, err := exec.LookPath("busctl")
	if err != nil {
		return ""
	}
	lookupCtx, cancel := context.WithTimeout(ctx, 450*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(lookupCtx, busctl, "--system", "call",
		"org.freedesktop.login1", "/org/freedesktop/login1",
		"org.freedesktop.login1.Manager", "GetSession", "s", sessionID).Output()
	if err != nil {
		return ""
	}
	// Output format: `o "/org/freedesktop/login1/session/_32"`
	_, rest, ok := strings.Cut(strings.TrimSpace(string(out)), `"`)
	if !ok {
		return ""
	}
	path, _, ok := strings.Cut(rest, `"`)
	if !ok || !strings.HasPrefix(path, "/org/freedesktop/login1/session/") {
		return ""
	}
	return path
}

func parseDBusSignalLine(line, sessionPath string) dbusEvent {
	if !strings.HasPrefix(line, "signal ") {
		return dbusEventNone
	}
	extract := func(key string) string {
		prefix := key + "="
		idx := strings.Index(line, prefix)
		if idx < 0 {
			return ""
		}
		rest := line[idx+len(prefix):]
		if end := strings.IndexAny(rest, "; "); end >= 0 {
			return rest[:end]
		}
		return rest
	}
	path := extract("path")
	iface := extract("interface")
	member := extract("member")

	if iface == "org.freedesktop.login1.Manager" && member == "PrepareForSleep" {
		return dbusEventRecheck
	}
	if strings.HasPrefix(path, "/org/freedesktop/login1/session/") && sessionPath != "" && path != sessionPath {
		return dbusEventNone
	}
	switch iface {
	case "org.freedesktop.login1.Session":
		switch member {
		case "Lock":
			if sessionPath != "" && path == sessionPath {
				return dbusEventLock
			}
			return dbusEventRecheck
		case "Unlock":
			return dbusEventRecheck
		}
	case "org.freedesktop.DBus.Properties":
		if member == "PropertiesChanged" {
			return dbusEventRecheck
		}
	}
	return dbusEventNone
}

func (g *desktopGuard) dbusMatchArgs() []string {
	return []string{
		"--system",
		"type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Session',member='Lock'",
		"type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Session',member='Unlock'",
		"type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',arg0='org.freedesktop.login1.Session'",
		"type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'",
	}
}

func (g *desktopGuard) watch(ctx context.Context, onChange func(available bool), onDBusUnavailable func()) {
	update := func(ok bool) {
		if previous := g.active.Swap(ok); ok != previous && onChange != nil {
			onChange(ok)
		}
	}

	reconcile := g.reconcileInterval
	if reconcile <= 0 {
		reconcile = dbusReconcileInterval
	}
	poll := g.pollInterval
	if poll <= 0 {
		poll = fallbackPollInterval
	}

	dbusPath := g.dbusMonitor
	if dbusPath == "" {
		if found, err := exec.LookPath("dbus-monitor"); err == nil {
			dbusPath = found
		}
	}

	if dbusPath != "" {
		if g.watchDBus(ctx, dbusPath, reconcile, update) {
			return
		}
		if ctx.Err() != nil {
			return
		}
		if onDBusUnavailable != nil {
			onDBusUnavailable()
		}
	} else if onDBusUnavailable != nil {
		onDBusUnavailable()
	}

	// Fallback: low-frequency loginctl polling when D-Bus monitoring is unavailable.
	ticker := time.NewTicker(poll)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			update(g.check(ctx))
		}
	}
}

func (g *desktopGuard) watchDBus(ctx context.Context, dbusPath string, reconcile time.Duration, update func(bool)) bool {
	if g.sessionPath == "" {
		g.sessionPath = lookupLoginSessionPath(ctx, g.id)
	}
	cmd := exec.CommandContext(ctx, dbusPath, g.dbusMatchArgs()...)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return false
	}
	if err := cmd.Start(); err != nil {
		return false
	}

	events := make(chan dbusEvent, 16)
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		defer close(events)
		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 4096), 64<<10)
		for scanner.Scan() {
			ev := parseDBusSignalLine(scanner.Text(), g.sessionPath)
			if ev == dbusEventNone {
				continue
			}
			select {
			case events <- ev:
			case <-ctx.Done():
				return
			}
		}
	}()

	defer func() {
		_ = cmd.Wait()
		<-readDone
	}()

	ticker := time.NewTicker(reconcile)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return true
		case ev, open := <-events:
			if !open {
				return ctx.Err() != nil
			}
			switch ev {
			case dbusEventLock:
				// Fail closed immediately on explicit Lock signal for our session.
				update(false)
			case dbusEventRecheck:
				// Always re-verify full loginctl properties before unlocking or changing state.
				update(g.check(ctx))
			}
		case <-ticker.C:
			update(g.check(ctx))
		}
	}
}
