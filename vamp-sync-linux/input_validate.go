package main

import (
	"encoding/json"
	"math"
	"unicode/utf8"
)

const (
	maxInputCoordinate  = 100000.0
	maxRelativeDelta    = 4000.0
	maxInputTextRunes   = 2000
	maxInputTextBytes   = 16384
	maxInputScrollDelta = 10000.0
)

// validateInputPayload applies the same content bounds as the macOS host
// before either backend parses the command in detail. It is intentionally
// transport-independent so X11 and Wayland share one policy.
func validateInputPayload(body []byte) error {
	var request struct {
		SessionID string
		Command   map[string]map[string]json.RawMessage
	}
	if json.Unmarshal(body, &request) != nil || len(request.Command) != 1 {
		return invalidWire
	}
	for kind, wrapped := range request.Command {
		if len(wrapped) != 1 || wrapped["_0"] == nil {
			return invalidWire
		}
		raw := wrapped["_0"]
		switch kind {
		case "pointerMove":
			var p struct {
				Location   *point
				DisplayID  string
				IsAbsolute *bool
			}
			if json.Unmarshal(raw, &p) != nil || p.Location == nil || p.IsAbsolute == nil {
				return invalidWire
			}
			if !finitePoint(*p.Location) || math.Abs(p.Location.X) > maxInputCoordinate || math.Abs(p.Location.Y) > maxInputCoordinate {
				return invalidWire
			}
			if !*p.IsAbsolute && (math.Abs(p.Location.X) > maxRelativeDelta || math.Abs(p.Location.Y) > maxRelativeDelta) {
				return invalidWire
			}
		case "pointerButton":
			var p struct {
				Location  *point
				Button    string
				Action    string
				DisplayID string
			}
			if json.Unmarshal(raw, &p) != nil || p.Location != nil &&
				(!finitePoint(*p.Location) || math.Abs(p.Location.X) > maxInputCoordinate || math.Abs(p.Location.Y) > maxInputCoordinate) {
				return invalidWire
			}
		case "scroll":
			var delta struct {
				DeltaX, DeltaY float64
				IsPrecise      bool
			}
			if json.Unmarshal(raw, &delta) != nil ||
				math.IsNaN(delta.DeltaX) || math.IsNaN(delta.DeltaY) ||
				math.IsInf(delta.DeltaX, 0) || math.IsInf(delta.DeltaY, 0) ||
				math.Abs(delta.DeltaX) > maxInputScrollDelta || math.Abs(delta.DeltaY) > maxInputScrollDelta {
				return invalidWire
			}
		case "text":
			var message struct{ Text string }
			if json.Unmarshal(raw, &message) != nil || message.Text == "" ||
				!utf8.ValidString(message.Text) || utf8.RuneCountInString(message.Text) > maxInputTextRunes ||
				len(message.Text) > maxInputTextBytes {
				return invalidWire
			}
			for _, r := range message.Text {
				if (r < 32 && r != '\n' && r != '\t' && r != '\r') || r == 127 {
					return invalidWire
				}
			}
		case "key":
			var k struct {
				KeyCode   *uint16
				Action    string
				Modifiers uint8
			}
			if json.Unmarshal(raw, &k) != nil || k.KeyCode == nil || k.Modifiers > 31 ||
				(k.Action != "down" && k.Action != "up") {
				return invalidWire
			}
			// Linux maps macOS Command and Control both to Ctrl and Option to
			// Alt. Block the Xorg server-terminate chord (Ctrl+Alt+Backspace)
			// so a paired client cannot terminate an X11 session by accident.
			ctrl := k.Modifiers&9 != 0
			alt := k.Modifiers&4 != 0
			if k.Action == "down" && *k.KeyCode == 51 && ctrl && alt {
				return invalidWire
			}
		default:
			return invalidWire
		}
	}
	return nil
}

func finitePoint(p point) bool {
	return !math.IsNaN(p.X) && !math.IsNaN(p.Y) && !math.IsInf(p.X, 0) && !math.IsInf(p.Y, 0)
}
