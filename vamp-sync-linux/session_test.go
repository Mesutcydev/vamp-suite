package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"net"
	"testing"
	"time"
)

func TestDesktopResizeNotifiesClient(t *testing.T) {
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	client, err := net.DialTCP("tcp4", nil, listener.Addr().(*net.TCPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	server, err := listener.AcceptTCP()
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	server.SetDeadline(time.Now().Add(3 * time.Second))

	h := &host{desktop: &desktopGuard{}, debug: &debugger{start: time.Now()}}
	h.desktop.active.Store(true)
	s := &session{
		h: h, ctx: context.Background(), id: uuid(), desktop: true, window: 0,
		bounds: geometry{Width: 1280, Height: 720}, conn: client, link: client, started: time.Now(),
	}
	c := &capture{}
	c.setDimensions(1280, 720)
	s.capture = c

	// A new encoder generation reports the resized desktop as 1920x1080 with a
	// 1280x720 performance stream.
	frame := encodedFrame{parameters: []byte{0, 0, 0, 1, 0x67}, sample: []byte{1, 2, 3}, key: true,
		width: 1280, height: 720, sourceWidth: 1920, sourceHeight: 1080}
	if err := s.sendFrame(frame); err != nil {
		t.Fatal(err)
	}

	tag, data, err := packet(server, true, wireLimit)
	if err != nil || tag != controlTag {
		t.Fatalf("expected control packet first, tag=%d err=%v", tag, err)
	}
	var message control
	if err := json.Unmarshal(data, &message); err != nil {
		t.Fatal(err)
	}
	if message.Kind != "displayConfigurationChanged" {
		t.Fatalf("expected displayConfigurationChanged, got %q", message.Kind)
	}
	var payload struct {
		SessionID     string `json:"sessionID"`
		Reason        string `json:"reason"`
		Configuration struct {
			DisplayID    string  `json:"displayID"`
			PixelWidth   float64 `json:"pixelWidth"`
			PixelHeight  float64 `json:"pixelHeight"`
			StreamWidth  float64 `json:"streamWidth"`
			StreamHeight float64 `json:"streamHeight"`
		} `json:"configuration"`
		Layout struct {
			Displays []struct {
				PixelSize struct {
					Width  float64 `json:"width"`
					Height float64 `json:"height"`
				} `json:"pixelSize"`
			} `json:"displays"`
		} `json:"layout"`
	}
	if err := json.Unmarshal(message.Payload, &payload); err != nil {
		t.Fatal(err)
	}
	if payload.SessionID != s.id || payload.Reason != "desktop_resized" || payload.Configuration.DisplayID != desktopID ||
		payload.Configuration.PixelWidth != 1920 || payload.Configuration.PixelHeight != 1080 ||
		payload.Configuration.StreamWidth != 1280 || payload.Configuration.StreamHeight != 720 {
		t.Fatalf("unexpected resize notification: %s", message.Payload)
	}
	if len(payload.Layout.Displays) != 1 || payload.Layout.Displays[0].PixelSize.Width != 1920 ||
		payload.Layout.Displays[0].PixelSize.Height != 1080 {
		t.Fatalf("layout was not updated: %s", message.Payload)
	}
	if s.bounds.Width != 1920 || s.bounds.Height != 1080 {
		t.Fatalf("session bounds not updated: %+v", s.bounds)
	}

	tag, video, err := packet(server, true, wireLimit)
	if err != nil || tag != videoTag || len(video) < 34 ||
		binary.BigEndian.Uint32(video[24:28]) != 1280 || binary.BigEndian.Uint32(video[28:32]) != 720 {
		t.Fatalf("resized video frame missing: tag=%d err=%v", tag, err)
	}
	if s.videoSequence != 1 {
		t.Fatalf("expected one sent video frame, got %d", s.videoSequence)
	}
}

func TestDisplaySelectionSurvivesRefresh(t *testing.T) {
	s := &session{selectedDisplayID: "HDMI-A-1"}
	both := []displayInfo{{ID: "eDP-1", Primary: true}, {ID: "HDMI-A-1"}}
	if s.useDisplays(both); s.selectedDisplayID != "HDMI-A-1" || s.primaryDisplayID != "eDP-1" {
		t.Fatalf("selection changed: selected=%q primary=%q", s.selectedDisplayID, s.primaryDisplayID)
	}
	if s.useDisplays(both[:1]); s.selectedDisplayID != "eDP-1" {
		t.Fatalf("a missing display stayed selected: %q", s.selectedDisplayID)
	}
}
