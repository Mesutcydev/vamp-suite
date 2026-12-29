package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

const waylandTestWindow = `import gi, json, sys
gi.require_version("Gtk", "3.0")
from gi.repository import Gtk, Gdk

out = sys.argv[1]

class Window(Gtk.Window):
    def __init__(self):
        super().__init__(title="Vamp Wayland Input Test")
        self.set_default_size(640, 360)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        self.entry = Gtk.Entry()
        self.entry.set_placeholder_text("type here")
        self.entry.connect("activate", self.activate)
        box.pack_start(self.entry, True, True, 12)
        area = Gtk.DrawingArea()
        area.set_size_request(600, 180)
        area.add_events(Gdk.EventMask.BUTTON_PRESS_MASK | Gdk.EventMask.SCROLL_MASK | Gdk.EventMask.SMOOTH_SCROLL_MASK)
        area.connect("button-press-event", lambda w, e: self.log("button", int(e.button), round(e.x), round(e.y)))
        area.connect("scroll-event", lambda w, e: self.log("scroll", int(e.direction)))
        box.pack_start(area, True, True, 0)
        self.add(box)
        self.connect("destroy", Gtk.main_quit)

    def log(self, *parts):
        with open(out, "a", encoding="utf-8") as f:
            f.write(json.dumps(parts, ensure_ascii=False) + "\n")

    def activate(self, entry):
        self.log("activate", entry.get_text())
        entry.set_text("")

w = Window()
w.show_all()
w.entry.grab_focus()
Gtk.main()
`

func waitForFileContains(t *testing.T, path, needle string, timeout time.Duration) string {
	t.Helper()
	deadline := time.Now().Add(timeout)
	var last string
	for time.Now().Before(deadline) {
		data, _ := os.ReadFile(path)
		last = string(data)
		if strings.Contains(last, needle) {
			return last
		}
		time.Sleep(40 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %q in %s; got %q", needle, path, last)
	return ""
}

func TestWaylandHostFlow(t *testing.T) {
	if os.Getenv("VAMP_TEST_WAYLAND") != "1" {
		t.Skip("requires a live unlocked Hyprland Wayland desktop and FFmpeg")
	}
	if hyprSocketPath() == "" {
		t.Fatal("Hyprland IPC socket unavailable")
	}
	inputFile := filepath.Join(t.TempDir(), "events")
	script := filepath.Join(t.TempDir(), "window.py")
	if err := os.WriteFile(script, []byte(waylandTestWindow), 0600); err != nil {
		t.Fatal(err)
	}
	windowCmd := exec.Command("/usr/bin/python3", script, inputFile)
	windowCmd.Env = append(os.Environ(), "GDK_BACKEND=wayland")
	if err := windowCmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { windowCmd.Process.Kill(); windowCmd.Wait() })

	var testClient hyprClient
	var targetID uint32
	until := time.Now().Add(8 * time.Second)
	for time.Now().Before(until) {
		clients, _ := hyprClients()
		for _, client := range clients {
			if client.Title == "Vamp Wayland Input Test" {
				if id, ok := clientWindowID(client); ok {
					testClient, targetID = client, id
				}
			}
		}
		if targetID != 0 {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if targetID == 0 {
		t.Fatal("GTK Wayland test window did not appear")
	}
	if err := hyprDispatch(`hl.dsp.focus({ window = "address:` + testClient.Address + `" })`); err != nil {
		t.Fatal(err)
	}
	time.Sleep(250 * time.Millisecond)

	d, err := openBackend(true)
	if err != nil {
		t.Fatal(err)
	}
	if !d.unlocked() || !d.inputAvailable() {
		d.close()
		t.Fatal("Wayland desktop is not unlocked or virtual input is unavailable")
	}
	d.close()

	hostStore, err := loadState(filepath.Join(t.TempDir(), "host"))
	if err != nil {
		t.Fatal(err)
	}
	clientStore, err := loadState(filepath.Join(t.TempDir(), "client"))
	if err != nil {
		t.Fatal(err)
	}
	hostID, err := hostStore.identity("Test Wayland Host")
	if err != nil {
		t.Fatal(err)
	}
	client, err := clientStore.identity("Test iOS")
	if err != nil {
		t.Fatal(err)
	}
	client.peer.Role = "client"
	tlsLayer, err := newTLSContext()
	if err != nil {
		t.Fatal(err)
	}
	defer tlsLayer.close()
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	scope, err := scopeFor("127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	host := host{ctx: ctx, cancel: cancel, id: hostID, store: hostStore, tls: tlsLayer, net: scope,
		desktop: &desktopGuard{}, debug: &debugger{start: time.Now(), input: true}, input: true,
		ffmpeg: "ffmpeg", replay: replayCache{ids: map[string]time.Time{}}, wayland: true, clipboard: "wl"}
	host.desktop.active.Store(true) // The live test bypasses only the logind ticker; the backend still checks logind lock state.
	ln := testListen(t)
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		if c, err := ln.AcceptTCP(); err == nil {
			host.signaling(c, false, nil)
		}
	}()
	defer func() { cancel(); ln.Close(); <-finished }()

	signaling, err := net.Dial("tcp4", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer signaling.Close()
	signaling.SetDeadline(time.Now().Add(20 * time.Second))
	sessionID := uuid()
	sign := func(kind string, body fields) {
		t.Helper()
		raw, err := client.signed(sessionID, kind, body)
		if err != nil {
			t.Fatal(err)
		}
		if err := sendPacket(signaling, 0, raw, false); err != nil {
			t.Fatal(err)
		}
	}
	signal := func(kind string) json.RawMessage {
		t.Helper()
		_, raw, err := packet(signaling, false, 16<<10)
		if err != nil {
			t.Fatal(err)
		}
		var m signalMessage
		if err := json.Unmarshal(raw, &m); err != nil || m.Envelope.Event[kind] == nil || m.Envelope.Sender.Fingerprint != hostID.peer.Fingerprint {
			t.Fatalf("expected %s, got %v: %v", kind, m.Envelope.Event, err)
		}
		return m.Envelope.Event[kind]["_0"]
	}
	sign("hostKeyRequest", fields{"nonce": make([]byte, 32)})
	signal("hostKeyBundle")
	token := make([]byte, 32)
	rand.Read(token)
	sdp, _ := json.Marshal(descriptor{SessionID: uuid(), Channels: []string{}})
	capabilities := 1<<1 | 1<<4 | 1<<14 | 1<<15 | 1<<16
	sign("offer", fields{"sessionID": sessionID, "sdp": string(sdp), "qualityPreset": "performance",
		"sealedSessionToken": sealForTest(t, hostID.agreement.PublicKey(), token), "clientCapabilities": capabilities,
		"clientProductRole": "remoteControl"})
	// The host waits for a separate local approval; drive the same console path a user uses.
	console, consoleWriter := io.Pipe()
	defer consoleWriter.Close()
	go host.console(console)
	time.Sleep(150 * time.Millisecond)
	if _, err := io.WriteString(consoleWriter, "approve "+client.peer.Fingerprint+"\n"); err != nil {
		t.Fatal(err)
	}
	signal("answer")
	ready := signal("sessionReady")
	if !strings.Contains(string(ready), `"supportsCursorlessCapture":true`) || !strings.Contains(string(ready), `"supportsMultiDisplay":true`) {
		t.Fatalf("unexpected negotiated capabilities: %s", ready)
	}
	var readyBody struct {
		SelectedDisplayID string `json:"selectedDisplayID"`
	}
	if err := json.Unmarshal(ready, &readyBody); err != nil || readyBody.SelectedDisplayID == "" {
		t.Fatalf("sessionReady missing selectedDisplayID: %s", ready)
	}

	link := pskClient(t, net.JoinHostPort("127.0.0.1", strconv.Itoa(dataPort)), "vamp-data-channel-v1", token)
	var count uint64
	send := func(kind string, body fields, authenticated bool) {
		t.Helper()
		encoded, _ := json.Marshal(body)
		c := control{Kind: kind, SessionID: sessionID, Timestamp: wireTime(), Payload: encoded}
		if authenticated {
			count++
			c.Counter, c.Nonce = count, make([]byte, 12)
			c.Tag = c.mac(token)
		}
		data, _ := json.Marshal(c)
		if err := sendPacket(link, controlTag, data, true); err != nil {
			report := host.debug.snapshot()
			tail := report.Breadcrumbs
			if len(tail) > 20 {
				tail = tail[len(tail)-20:]
			}
			t.Fatalf("send %s: %v events=%+v", kind, err, tail)
		}
	}
	recvControl := func(kind string) control {
		t.Helper()
		for range 4000 {
			tag, data, err := packet(link, true, wireLimit)
			if err != nil {
				t.Fatalf("waiting for %s: %v", kind, err)
			}
			if tag == videoTag {
				continue
			}
			var c control
			if err := json.Unmarshal(data, &c); err != nil {
				t.Fatal(err)
			}
			if c.Kind == kind {
				return c
			}
		}
		t.Fatalf("no %s", kind)
		return control{}
	}
	recvVideo := func(expectedWidth, expectedHeight int) ([]byte, bool) {
		t.Helper()
		for range 4000 {
			tag, data, err := packet(link, true, wireLimit)
			if err != nil {
				t.Fatalf("waiting for video: %v", err)
			}
			if tag != videoTag {
				continue
			}
			if len(data) < 36 || string(data[:2]) != "VF" || data[2] != 2 {
				t.Fatalf("invalid video header: %x", data[:min(16, len(data))])
			}
			width := int(data[24])<<24 | int(data[25])<<16 | int(data[26])<<8 | int(data[27])
			height := int(data[28])<<24 | int(data[29])<<16 | int(data[30])<<8 | int(data[31])
			if (expectedWidth > 0 && width != expectedWidth) || (expectedHeight > 0 && height != expectedHeight) {
				t.Fatalf("unexpected stream size %dx%d, want %dx%d", width, height, expectedWidth, expectedHeight)
			}
			return data, data[4]&1 != 0
		}
		t.Fatal("no video frames")
		return nil, false
	}
	send("controlAuth", fields{"sessionID": sessionID, "sessionToken": hex.EncodeToString(token)}, false)
	status := recvControl("hostStatus")
	if !strings.Contains(string(status.Payload), `"sessionMode":"fullControl"`) {
		t.Fatalf("unexpected status: %s", status.Payload)
	}
	config := recvControl("displayConfigurationChanged")
	if !strings.Contains(string(config.Payload), `"backingScaleFactor":1.5`) ||
		!strings.Contains(string(config.Payload), `"pixelWidth":2160`) {
		t.Fatalf("unexpected display configuration: %s", config.Payload)
	}
	var configBody struct {
		Configuration struct {
			DisplayID string `json:"displayID"`
		} `json:"configuration"`
	}
	if err := json.Unmarshal(config.Payload, &configBody); err != nil || configBody.Configuration.DisplayID == "" {
		t.Fatalf("display configuration missing displayID: %s", config.Payload)
	}
	desktopDisplayID := configBody.Configuration.DisplayID
	if readyBody.SelectedDisplayID != desktopDisplayID {
		t.Fatalf("sessionReady selectedDisplayID=%q, display configuration=%q", readyBody.SelectedDisplayID, desktopDisplayID)
	}
	video, key := recvVideo(1080, 720)
	if !key || len(video) < 100 {
		t.Fatalf("first desktop frame was not a keyframe (%d bytes)", len(video))
	}
	// A client-requested keyframe must produce a fresh IDR without waiting for
	// the normal one-second GOP boundary.
	send("requestKeyframe", fields{"sessionID": sessionID}, true)
	gotKeyframe := false
	for range 600 {
		tag, data, err := packet(link, true, wireLimit)
		if err != nil {
			t.Fatalf("waiting for forced keyframe: %v", err)
		}
		if tag == videoTag && len(data) >= 36 && data[4]&1 != 0 {
			gotKeyframe = true
			break
		}
	}
	if !gotKeyframe {
		t.Fatal("requestKeyframe did not produce a new keyframe")
	}

	// Desktop pointer movement and text injection through virtual keyboard.
	beforeCursor, _ := exec.Command("hyprctl", "cursorpos").Output()
	send("inputCommand", fields{"sessionID": sessionID, "command": fields{
		"pointerMove": fields{"_0": fields{"location": fields{"x": 200, "y": 150}, "displayID": desktopDisplayID, "isAbsolute": true}},
	}}, true)
	time.Sleep(150 * time.Millisecond)
	out, err := exec.Command("hyprctl", "cursorpos").Output()
	if err != nil || strings.TrimSpace(string(out)) != "200, 150" {
		report := host.debug.snapshot()
		tail := report.Breadcrumbs
		if len(tail) > 12 {
			tail = tail[len(tail)-12:]
		}
		active, _ := exec.Command("hyprctl", "activewindow").Output()
		t.Fatalf("virtual pointer position = %q (before=%q) display=%s active=%s err=%v events=%+v", strings.TrimSpace(string(out)), strings.TrimSpace(string(beforeCursor)), desktopDisplayID, strings.TrimSpace(string(active)), err, tail)
	}
	// Desktop typing through the virtual keyboard.
	clients, _ := hyprClients()
	testClient, _ = findHyprClient(clients, targetID)
	hyprDispatch(`hl.dsp.focus({ window = "address:` + testClient.Address + `" })`)
	time.Sleep(200 * time.Millisecond)
	send("inputCommand", fields{"sessionID": sessionID, "command": fields{
		"text": fields{"_0": fields{"text": "hello wayland\n"}},
	}}, true)
	waitForFileContains(t, inputFile, `"activate", "hello wayland"`, 4*time.Second)

	// Desktop click using a stale fallback display ID must still click the
	// addressed desktop position (matching macOS's primary-display fallback).
	clients, _ = hyprClients()
	testClient, _ = findHyprClient(clients, targetID)
	if err := os.WriteFile(inputFile, nil, 0600); err != nil {
		t.Fatal(err)
	}
	hyprDispatch(`hl.dsp.focus({ window = "address:` + testClient.Address + `" })`)
	time.Sleep(250 * time.Millisecond)
	clients, _ = hyprClients()
	testClient, _ = findHyprClient(clients, targetID)
	clickX := testClient.At[0] + testClient.Size[0]*0.5
	clickY := testClient.At[1] + testClient.Size[1]*0.75
	send("inputCommand", fields{"sessionID": sessionID, "command": fields{
		"pointerButton": fields{"_0": fields{
			"button": "left", "action": "click",
			"location": fields{"x": clickX, "y": clickY}, "displayID": "1",
		}},
	}}, true)
	waitForFileContains(t, inputFile, `"button", 1`, 4*time.Second)

	// iOS Pointer mode and Bluetooth mice send a location-less click with no
	// displayID; it must click at the current cursor position.
	if err := os.WriteFile(inputFile, nil, 0600); err != nil {
		t.Fatal(err)
	}
	send("inputCommand", fields{"sessionID": sessionID, "command": fields{
		"pointerButton": fields{"_0": fields{"button": "left", "action": "click"}},
	}}, true)
	waitForFileContains(t, inputFile, `"button", 1`, 4*time.Second)

	// Application inventory and window-target streaming.
	send("applicationList", fields{"sessionID": sessionID, "senderDeviceID": client.peer.ID, "offset": 0}, true)
	list := recvControl("applicationList")
	windowKey := strconv.FormatUint(uint64(targetID), 10)
	if !strings.Contains(string(list.Payload), windowKey) || !strings.Contains(string(list.Payload), "Vamp Wayland Input Test") {
		t.Fatalf("test window missing from application list: %s", list.Payload)
	}
	// The host rate-limits target switches to 500ms; desktop capture started recently.
	time.Sleep(550 * time.Millisecond)
	send("streamTargetSwitch", fields{"sessionID": sessionID, "senderDeviceID": client.peer.ID, "requestID": uuid(),
		"target": target{"window", windowKey}, "sizingMode": "original"}, true)
	selected := recvControl("streamTargetSwitch")
	if !strings.Contains(string(selected.Payload), `"status":"completed"`) {
		t.Fatalf("window target failed: %s", selected.Payload)
	}
	video, key = recvVideo(0, 720)
	if !key || len(video) < 100 {
		t.Fatalf("window stream did not start with a keyframe (%d bytes)", len(video))
	}
	// Window-target input is accepted only while the target window is focused.
	clients, _ = hyprClients()
	testClient, _ = findHyprClient(clients, targetID)
	entryX := max(20, int(testClient.Size[0]*0.5))
	entryY := max(20, int(testClient.Size[1]*0.15))
	if err := os.WriteFile(inputFile, nil, 0600); err != nil {
		t.Fatal(err)
	}
	// Click the entry area to give it keyboard focus (the test window only
	// logs clicks on its drawing area, so no event is expected here yet).
	send("inputCommand", fields{"sessionID": sessionID, "command": fields{
		"pointerButton": fields{"_0": fields{
			"button": "left", "action": "click", "location": fields{"x": entryX, "y": entryY}, "displayID": windowKey,
		}},
	}}, true)
	time.Sleep(120 * time.Millisecond)
	send("inputCommand", fields{"sessionID": sessionID, "command": fields{
		"text": fields{"_0": fields{"text": "window text\n"}},
	}}, true)
	waitForFileContains(t, inputFile, `"activate", "window text"`, 4*time.Second)
	// Click the drawing area using window-local coordinates through the window stream.
	windowClickX := max(20, int(testClient.Size[0]*0.5))
	windowClickY := max(20, int(testClient.Size[1]*0.75))
	send("inputCommand", fields{"sessionID": sessionID, "command": fields{
		"pointerButton": fields{"_0": fields{
			"button": "left", "action": "click", "location": fields{"x": windowClickX, "y": windowClickY}, "displayID": windowKey,
		}},
	}}, true)
	waitForFileContains(t, inputFile, `"button", 1`, 4*time.Second)
	send("inputCommand", fields{"sessionID": sessionID, "command": fields{
		"scroll": fields{"_0": fields{"deltaX": 0, "deltaY": 30, "isPrecise": true}},
	}}, true)
	waitForFileContains(t, inputFile, `"scroll"`, 4*time.Second)

	// Clipboard round trip through wl-clipboard.
	send("clipboardSync", fields{"sessionID": sessionID, "source": "client", "text": "Vamp clipboard ✓"}, true)
	time.Sleep(600 * time.Millisecond)
	send("clipboardRequest", fields{"sessionID": sessionID}, true)
	clip := recvControl("clipboardSync")
	if !strings.Contains(string(clip.Payload), "Vamp clipboard ✓") {
		t.Fatalf("clipboard round trip failed: %s", clip.Payload)
	}

	// A different focused window must not receive remote keyboard input.
	clients, _ = hyprClients()
	for _, other := range clients {
		if other.Address != testClient.Address && other.Mapped && other.StableID != "" {
			hyprDispatch(`hl.dsp.focus({ window = "address:` + other.Address + `" })`)
			break
		}
	}
	time.Sleep(200 * time.Millisecond)
	send("inputCommand", fields{"sessionID": sessionID, "command": fields{
		"text": fields{"_0": fields{"text": "must not arrive\n"}},
	}}, true)
	time.Sleep(300 * time.Millisecond)
	if data, _ := os.ReadFile(inputFile); strings.Contains(string(data), "must not arrive") {
		t.Fatal("window-target input reached a different focused window")
	}

	send("applicationClose", fields{"sessionID": sessionID, "senderDeviceID": client.peer.ID, "requestID": uuid(), "bundleIdentifier": "hypr-" + windowKey}, true)
	closed := recvControl("applicationClose")
	if !strings.Contains(string(closed.Payload), `"status":"completed"`) {
		t.Fatalf("close failed: %s", closed.Payload)
	}
	if _, err := io.WriteString(consoleWriter, "disconnect\n"); err == nil {
		<-finished
	}
}
