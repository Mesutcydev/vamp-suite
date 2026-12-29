package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os/exec"
	"time"
	"unicode/utf8"
)

const clipboardLimit = 1 << 16

type clipboardBuffer struct{ bytes.Buffer }

func (b *clipboardBuffer) Write(p []byte) (int, error) {
	if len(p) > clipboardLimit-b.Len() {
		return 0, invalidWire
	}
	return b.Buffer.Write(p)
}

func (s *session) clipboard(c control) error {
	if s.h.clipboard == "" || time.Since(s.lastClipboard) < 500*time.Millisecond {
		return nil
	}
	var body struct{ SessionID, Text, Source string }
	if json.Unmarshal(c.Payload, &body) != nil || !sameID(body.SessionID, s.id) {
		return nil
	}
	s.lastClipboard = time.Now()
	ctx, cancel := context.WithTimeout(s.ctx, time.Second)
	defer cancel()
	if c.Kind == "clipboardSync" {
		if body.Source != "client" || body.Text == "" || len(body.Text) > clipboardLimit {
			return nil
		}
		var cmd *exec.Cmd
		if s.h.clipboard == "wl" {
			cmd = exec.CommandContext(ctx, "wl-copy", "--type", "text/plain;charset=utf-8")
		} else {
			cmd = exec.CommandContext(ctx, s.h.clipboard, "-selection", "clipboard", "-in", "-silent")
		}
		cmd.Stdin = bytes.NewBufferString(body.Text)
		if err := cmd.Run(); err != nil {
			s.mark("clipboard.failed")
			return nil
		}
		s.mark("clipboard.updated")
		return nil
	}
	var result clipboardBuffer
	if s.h.clipboard == "wl" {
		// Wayland apps disagree on the offered text MIME type. Try the
		// common UTF-8 variants, then let wl-paste pick its preferred type.
		types := []string{"text/plain;charset=utf-8", "text/plain", "UTF8_STRING", ""}
		gotText := false
		for _, mime := range types {
			if !s.available() {
				return nil
			}
			result.Reset()
			args := []string{"--no-newline"}
			if mime != "" {
				args = append(args, "--type", mime)
			}
			cmd := exec.CommandContext(ctx, "wl-paste", args...)
			cmd.Stdout = &result
			if err := cmd.Run(); err == nil && result.Len() > 0 && utf8.Valid(result.Bytes()) {
				gotText = true
				break
			}
		}
		if !gotText {
			s.mark("clipboard.failed")
			return nil
		}
	} else {
		cmd := exec.CommandContext(ctx, s.h.clipboard, "-selection", "clipboard", "-out", "-target", "UTF8_STRING")
		cmd.Stdout = &result
		if err := cmd.Run(); err != nil {
			s.mark("clipboard.failed")
			return nil
		}
		if !s.available() || result.Len() == 0 || !utf8.Valid(result.Bytes()) {
			return nil
		}
	}
	if !s.available() || result.Len() == 0 || !utf8.Valid(result.Bytes()) {
		return nil
	}
	s.mark("clipboard.sent")
	return s.send("clipboardSync", s.id, fields{"sessionID": s.id, "text": result.String(), "source": "host"}, true)
}
