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

func TestWaylandMultiDisplayFlow(t *testing.T) {
	if os.Getenv("VAMP_TEST_WAYLAND") != "1" {
		t.Skip("requires a live unlocked Hyprland Wayland desktop and FFmpeg")
	}
	if hyprSocketPath() == "" {
		t.Fatal("Hyprland IPC socket unavailable")
	}
	before, err := hyprMonitors()
	if err != nil {
		t.Fatal(err)
	}
	existing := map[string]bool{}
	for _, monitor := range before {
		existing[monitor.Name] = true
	}
	if reply, err := hyprRequest("output create headless"); err != nil || strings.TrimSpace(string(reply)) != "ok" {
		t.Skipf("Hyprland headless output unavailable: %v %s", err, strings.TrimSpace(string(reply)))
	}
	var secondary hyprMonitor
	var created string
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		monitors, _ := hyprMonitors()
		for _, monitor := range monitors {
			if !existing[monitor.Name] {
				secondary, created = monitor, monitor.Name
				break
			}
		}
		if created != "" {
			break
		}
		time.Sleep(80 * time.Millisecond)
	}
	if created == "" {
		t.Fatal("headless output did not appear")
	}
	t.Cleanup(func() { _, _ = hyprRequest("output remove " + created) })

	hostStore, err := loadState(filepath.Join(t.TempDir(), "host"))
	if err != nil {
		t.Fatal(err)
	}
	clientStore, err := loadState(filepath.Join(t.TempDir(), "client"))
	if err != nil {
		t.Fatal(err)
	}
	hostID, err := hostStore.identity("Test Multi Host")
	if err != nil {
		t.Fatal(err)
	}
	client, err := clientStore.identity("Test Multi Client")
	if err != nil {
		t.Fatal(err)
	}
	client.peer.Role = "client"
	tlsLayer, err := newTLSContext()
	if err != nil {
		t.Fatal(err)
	}
	defer tlsLayer.close()
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()
	scope, err := scopeFor("127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	host := host{ctx: ctx, cancel: cancel, id: hostID, store: hostStore, tls: tlsLayer, net: scope,
		desktop: &desktopGuard{}, debug: &debugger{start: time.Now(), input: true}, input: true,
		ffmpeg: "ffmpeg", replay: replayCache{ids: map[string]time.Time{}}, wayland: true, clipboard: "wl"}
	host.desktop.active.Store(true)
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
		if err := json.Unmarshal(raw, &m); err != nil || m.Envelope.Event[kind] == nil {
			t.Fatalf("expected %s, got %v: %v", kind, m.Envelope.Event, err)
		}
		return m.Envelope.Event[kind]["_0"]
	}
	sign("hostKeyRequest", fields{"nonce": make([]byte, 32)})
	signal("hostKeyBundle")
	token := make([]byte, 32)
	rand.Read(token)
	sdp, _ := json.Marshal(descriptor{SessionID: uuid(), Channels: []string{}})
	capabilities := 1<<1 | 1<<2 | 1<<4 | 1<<14 | 1<<15 | 1<<16
	sign("offer", fields{"sessionID": sessionID, "sdp": string(sdp), "qualityPreset": "performance",
		"sealedSessionToken": sealForTest(t, hostID.agreement.PublicKey(), token), "clientCapabilities": capabilities,
		"clientProductRole": "remoteControl"})
	console, consoleWriter := io.Pipe()
	defer consoleWriter.Close()
	go host.console(console)
	time.Sleep(150 * time.Millisecond)
	if _, err := io.WriteString(consoleWriter, "approve "+client.peer.Fingerprint+"\n"); err != nil {
		t.Fatal(err)
	}
	signal("answer")
	signal("sessionReady")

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
			t.Fatal(err)
		}
	}
	recvPacket := func() (byte, []byte) {
		t.Helper()
		tag, data, err := packet(link, true, wireLimit)
		if err != nil {
			report := host.debug.snapshot()
			tail := report.Breadcrumbs
			if len(tail) > 15 {
				tail = tail[len(tail)-15:]
			}
			t.Fatalf("packet read: %v events=%+v", err, tail)
		}
		return tag, data
	}
	recvControl := func(kind string) control {
		t.Helper()
		for range 4000 {
			tag, data := recvPacket()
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
	recvVideoDisplay := func(wantDisplay uint8) []byte {
		t.Helper()
		for range 4000 {
			tag, data := recvPacket()
			if tag != videoTag {
				continue
			}
			if len(data) < 36 || string(data[:2]) != "VF" {
				t.Fatalf("invalid video packet: %x", data[:min(16, len(data))])
			}
			if data[6] != wantDisplay {
				continue
			}
			return data
		}
		t.Fatalf("no video for display %d", wantDisplay)
		return nil
	}
	send("controlAuth", fields{"sessionID": sessionID, "sessionToken": hex.EncodeToString(token)}, false)
	status := recvControl("hostStatus")
	var statusBody struct {
		SelectedDisplayID string `json:"selectedDisplayID"`
		DisplayLayout     struct {
			PrimaryDisplayID string `json:"primaryDisplayID"`
			Displays         []struct {
				ID    string `json:"id"`
				Frame struct {
					Origin struct{ X, Y float64 }          `json:"origin"`
					Size   struct{ Width, Height float64 } `json:"size"`
				} `json:"frame"`
				PixelSize struct{ Width, Height float64 } `json:"pixelSize"`
				Scale     float64                         `json:"scaleFactor"`
			} `json:"displays"`
		} `json:"displayLayout"`
	}
	if err := json.Unmarshal(status.Payload, &statusBody); err != nil {
		t.Fatalf("decode hostStatus: %v: %s", err, status.Payload)
	}
	if len(statusBody.DisplayLayout.Displays) < 2 {
		t.Fatalf("expected at least two displays in layout: %s", status.Payload)
	}
	primaryID := statusBody.DisplayLayout.PrimaryDisplayID
	if primaryID == created || statusBody.SelectedDisplayID != primaryID {
		t.Fatalf("unexpected primary/selected: primary=%s selected=%s created=%s", primaryID, statusBody.SelectedDisplayID, created)
	}
	var secondaryInfo *struct {
		ID    string `json:"id"`
		Frame struct {
			Origin struct{ X, Y float64 }          `json:"origin"`
			Size   struct{ Width, Height float64 } `json:"size"`
		} `json:"frame"`
		PixelSize struct{ Width, Height float64 } `json:"pixelSize"`
		Scale     float64                         `json:"scaleFactor"`
	}
	for index := range statusBody.DisplayLayout.Displays {
		if statusBody.DisplayLayout.Displays[index].ID == created {
			secondaryInfo = &statusBody.DisplayLayout.Displays[index]
		}
	}
	if secondaryInfo == nil {
		t.Fatalf("created display %s missing from layout: %s", created, status.Payload)
	}
	logicalW, logicalH := secondary.logicalSize()
	pixelW, pixelH := secondary.bufferSize()
	if int(secondaryInfo.Frame.Size.Width) != logicalW || int(secondaryInfo.Frame.Size.Height) != logicalH ||
		int(secondaryInfo.PixelSize.Width) != pixelW || int(secondaryInfo.PixelSize.Height) != pixelH ||
		secondaryInfo.Scale != secondary.Scale {
		t.Fatalf("secondary layout geometry %+v does not match monitor logical %dx%d pixel %dx%d scale %v",
			secondaryInfo, logicalW, logicalH, pixelW, pixelH, secondary.Scale)
	}
	config := recvControl("displayConfigurationChanged")
	if !strings.Contains(string(config.Payload), `"displayID":"`+primaryID+`"`) {
		t.Fatalf("initial config is not for primary display %s: %s", primaryID, config.Payload)
	}
	primaryFrame := recvVideoDisplay(0)
	if len(primaryFrame) < 100 || primaryFrame[4]&1 == 0 {
		t.Fatal("primary desktop did not start with a keyframe")
	}

	// Pointer input addressed to the secondary display maps from its local
	// coordinates plus the display's global origin.
	secondaryX := int(secondaryInfo.Frame.Origin.X)
	secondaryY := int(secondaryInfo.Frame.Origin.Y)
	send("inputCommand", fields{"sessionID": sessionID, "command": fields{
		"pointerMove": fields{"_0": fields{
			"location": fields{"x": 100, "y": 80}, "displayID": created, "isAbsolute": true,
		}},
	}}, true)
	time.Sleep(200 * time.Millisecond)
	if output, err := exec.Command("hyprctl", "cursorpos").Output(); err != nil ||
		strings.TrimSpace(string(output)) != strconv.Itoa(secondaryX+100)+", "+strconv.Itoa(secondaryY+80) {
		t.Fatalf("secondary pointer position = %q, want %d, %d; err=%v", strings.TrimSpace(string(output)), secondaryX+100, secondaryY+80, err)
	}

	// Ask for both displays: wire 0 stays primary and wire 1 streams the secondary.
	send("setActiveDisplays", fields{"sessionID": sessionID, "displayIDs": []string{primaryID, created}}, true)
	secondaryFrame := recvVideoDisplay(1)
	width := int(secondaryFrame[24])<<24 | int(secondaryFrame[25])<<16 | int(secondaryFrame[26])<<8 | int(secondaryFrame[27])
	height := int(secondaryFrame[28])<<24 | int(secondaryFrame[29])<<16 | int(secondaryFrame[30])<<8 | int(secondaryFrame[31])
	if width <= 0 || height <= 0 || secondaryFrame[4]&1 == 0 {
		t.Fatalf("secondary stream invalid frame %dx%d key=%v", width, height, secondaryFrame[4]&1 != 0)
	}
	if width != 1280 || height != 720 {
		t.Fatalf("secondary performance stream = %dx%d, want 1280x720", width, height)
	}

	// Display switch moves wire 0 to the secondary display and sends new config.
	send("displaySwitch", fields{"sessionID": sessionID, "senderDeviceID": client.peer.ID, "targetDisplayID": created}, true)
	switchedConfig := recvControl("displayConfigurationChanged")
	if !strings.Contains(string(switchedConfig.Payload), `"displayID":"`+created+`"`) {
		t.Fatalf("switched config not for %s: %s", created, switchedConfig.Payload)
	}
	switchedFrame := recvVideoDisplay(0)
	swWidth := int(switchedFrame[24])<<24 | int(switchedFrame[25])<<16 | int(switchedFrame[26])<<8 | int(switchedFrame[27])
	swHeight := int(switchedFrame[28])<<24 | int(switchedFrame[29])<<16 | int(switchedFrame[30])<<8 | int(switchedFrame[31])
	if swWidth != 1280 || swHeight != 720 || switchedFrame[4]&1 == 0 {
		t.Fatalf("switched primary stream = %dx%d key=%v", swWidth, swHeight, switchedFrame[4]&1 != 0)
	}
	switched := recvControl("displaySwitch")
	if !strings.Contains(string(switched.Payload), `"status":"completed"`) ||
		!strings.Contains(string(switched.Payload), `"selectedDisplayID":"`+created+`"`) {
		t.Fatalf("display switch failed: %s", switched.Payload)
	}

	// Disabling multi-display stops secondary traffic cleanly.
	send("setActiveDisplays", fields{"sessionID": sessionID, "displayIDs": []string{created}}, true)
	time.Sleep(250 * time.Millisecond)
	if _, err := io.WriteString(consoleWriter, "disconnect\n"); err == nil {
		<-finished
	}
}

func TestWaylandRotatedDisplay(t *testing.T) {
	if os.Getenv("VAMP_TEST_WAYLAND") != "1" {
		t.Skip("requires a live unlocked Hyprland Wayland desktop and FFmpeg")
	}
	if hyprSocketPath() == "" {
		t.Fatal("Hyprland IPC socket unavailable")
	}
	before, err := hyprMonitors()
	if err != nil {
		t.Fatal(err)
	}
	existing := map[string]bool{}
	for _, monitor := range before {
		existing[monitor.Name] = true
	}
	if reply, err := hyprRequest("output create headless"); err != nil || strings.TrimSpace(string(reply)) != "ok" {
		t.Skipf("Hyprland headless output unavailable: %v %s", err, strings.TrimSpace(string(reply)))
	}
	var created string
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		monitors, _ := hyprMonitors()
		for _, monitor := range monitors {
			if !existing[monitor.Name] {
				created = monitor.Name
			}
		}
		if created != "" {
			break
		}
		time.Sleep(80 * time.Millisecond)
	}
	if created == "" {
		t.Fatal("headless output did not appear")
	}
	t.Cleanup(func() { _, _ = hyprRequest("output remove " + created) })
	expression := `hl.monitor({ output = "` + created + `", mode = "1920x1080@60", position = "2000x0", scale = 2, transform = 1 })`
	if output, err := exec.Command("hyprctl", "eval", expression).CombinedOutput(); err != nil {
		t.Fatalf("rotate headless output: %v %s", err, output)
	}
	var rotated hyprMonitor
	deadline = time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		monitors, _ := hyprMonitors()
		for _, monitor := range monitors {
			if monitor.Name == created && monitor.Transform == 1 {
				rotated = monitor
			}
		}
		if rotated.Name != "" {
			break
		}
		time.Sleep(80 * time.Millisecond)
	}
	if rotated.Name == "" {
		t.Fatal("headless output did not enter transform 1")
	}
	logicalW, logicalH := rotated.logicalSize()
	pixelW, pixelH := rotated.bufferSize()
	if logicalW != 540 || logicalH != 960 || pixelW != 1080 || pixelH != 1920 {
		t.Fatalf("rotated monitor geometry = logical %dx%d pixel %dx%d", logicalW, logicalH, pixelW, pixelH)
	}
	backend, err := openBackend(true)
	if err != nil {
		t.Fatal(err)
	}
	defer backend.close()
	displays, err := backend.displays()
	if err != nil {
		t.Fatal(err)
	}
	var found *displayInfo
	for index := range displays {
		if displays[index].ID == created {
			found = &displays[index]
		}
	}
	if found == nil {
		t.Fatalf("rotated display %s missing", created)
	}
	if found.Geometry.X != 2000 || found.Geometry.Y != 0 || found.Geometry.Width != 540 || found.Geometry.Height != 960 ||
		found.Geometry.PixelWidth != 1080 || found.Geometry.PixelHeight != 1920 || found.Geometry.Scale != 2 {
		t.Fatalf("rotated display geometry = %+v", found.Geometry)
	}
	layout := buildDisplayLayout(displays, "eDP-1")
	rawLayout, _ := json.Marshal(layout)
	if !strings.Contains(string(rawLayout), `"pixelSize":{"height":1920,"width":1080}`) {
		t.Fatalf("layout did not report rotated pixel size: %s", rawLayout)
	}
	input := backend.newInput()
	sessionID := uuid()
	body, _ := json.Marshal(fields{"sessionID": sessionID, "command": fields{
		"pointerMove": fields{"_0": fields{
			"location": fields{"x": 100, "y": 80}, "displayID": created, "isAbsolute": true,
		}},
	}})
	if err := input.inject(0, geometry{}, sessionID, created, body); err != nil {
		t.Fatalf("rotated pointer input: %v", err)
	}
	time.Sleep(200 * time.Millisecond)
	if output, err := exec.Command("hyprctl", "cursorpos").Output(); err != nil ||
		strings.TrimSpace(string(output)) != "2100, 80" {
		t.Fatalf("rotated pointer position = %q, want 2100, 80; err=%v", strings.TrimSpace(string(output)), err)
	}
	captureBackend, err := openCaptureBackend(true)
	if err != nil {
		t.Fatal(err)
	}
	defer captureBackend.close()
	source, err := captureBackend.openCapture(0, found.Geometry, false)
	if err != nil {
		t.Fatalf("rotated capture open: %v", err)
	}
	defer source.release()
	if source.width != 1080 || source.height != 1920 {
		t.Fatalf("rotated capture size = %dx%d, want 1080x1920", source.width, source.height)
	}
	buffer := make([]byte, source.width*source.height*4)
	if err := source.read(buffer); err != nil {
		t.Fatalf("rotated capture frame: %v", err)
	}
	streamW, streamH := dimensions(geometry{Width: source.width, Height: source.height}, "performance")
	if streamW != 404 || streamH != 720 {
		t.Fatalf("rotated performance dimensions = %dx%d, want 404x720", streamW, streamH)
	}
}
