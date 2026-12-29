package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var errInputBlocked = errors.New("remote input is disabled")

type mappingView struct {
	DisplayID     string  `json:"displayID"`
	CaptureX      float64 `json:"captureX"`
	CaptureY      float64 `json:"captureY"`
	CaptureW      float64 `json:"captureW"`
	CaptureH      float64 `json:"captureH"`
	StreamWidth   float64 `json:"streamWidth"`
	StreamHeight  float64 `json:"streamHeight"`
	LogicalWidth  float64 `json:"logicalWidth"`
	LogicalHeight float64 `json:"logicalHeight"`
	Rotation      float64 `json:"rotation"`
}

// session is one authenticated data-channel connection to a Mac host.
type session struct {
	eng    *engine
	ctx    context.Context
	cancel context.CancelFunc
	id     string

	hostName        string
	hostFingerprint string
	hostID          string
	token           []byte
	conn            streamConn
	signalConn      streamConn
	controlTag      byte
	videoTag        byte

	writeMu    sync.Mutex
	outCounter atomic.Uint64
	inCounter  uint64 // read loop only

	mu                   sync.Mutex
	quality              string
	viewOnly             bool
	displays             []displayDescriptor
	layout               *displayLayout
	config               *displayStreamConfiguration
	selectedDisplayID    string
	controlEnabled       bool
	lockState            string
	supportsRemoteUnlock bool
	startedAt            time.Time
	lastDecodedAt        time.Time
	lastVideoAt          time.Time
	lastKeyframeReq      time.Time
	lastQualSent         time.Time
	qualPending          string
	rttMs                float64
	framesDecoded        uint64
	decoder              *h264Decoder
	decoderIdle          bool // skipped frames; needs a keyframe before decoding again
	cursorless           bool // the host leaves the pointer out of the picture
	decoderGen           int
	decoderRestarts      int
	decoderWindow        time.Time
	lastFrameJPEG        int
	lastFrameWidth       int
	lastFrameHeight      int
	notice               string
	pendingPings         map[string]float64
	closed               bool
	finishOnce           sync.Once
	done                 chan struct{}
}

func newSession(eng *engine, parent context.Context, id string, conn streamConn, token []byte, controlTag, videoTag byte, hostName, hostFingerprint, hostID, quality string) (*session, error) {
	ctx, cancel := context.WithCancel(parent)
	s := &session{
		eng: eng, ctx: ctx, cancel: cancel, id: strings.ToUpper(id),
		hostName: hostName, hostFingerprint: normalizeFingerprint(hostFingerprint), hostID: strings.ToUpper(hostID),
		token: token, conn: conn, controlTag: controlTag, videoTag: videoTag,
		quality: quality, viewOnly: false, controlEnabled: true,
		startedAt: time.Now(), pendingPings: map[string]float64{}, done: make(chan struct{}),
	}
	if err := s.startDecoderLocked(); err != nil {
		cancel()
		return nil, err
	}
	return s, nil
}

func (s *session) startDecoderLocked() error {
	if s.ctx.Err() != nil {
		return s.ctx.Err()
	}
	gen := s.decoderGen + 1
	decoder, err := newH264Decoder(s.ctx, s.eng.ffmpeg, 3,
		func(f decodedFrame) { s.onDecodedFrame(gen, f) },
		func(err error) { s.onDecoderExit(gen, err) })
	if err != nil {
		return err
	}
	prev := s.decoder
	s.decoder = decoder
	s.decoderGen = gen
	s.lastDecodedAt = time.Time{}
	if prev != nil {
		prev.close()
	}
	return nil
}

func (s *session) restartDecoder() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	if err := s.startDecoderLocked(); err != nil {
		s.notice = "Video decoder could not start: " + err.Error()
	}
}

func (s *session) onDecoderExit(gen int, err error) {
	s.mu.Lock()
	if s.closed || gen != s.decoderGen {
		s.mu.Unlock()
		return
	}
	now := time.Now()
	if now.Sub(s.decoderWindow) > time.Minute {
		s.decoderWindow = now
		s.decoderRestarts = 0
	}
	s.decoderRestarts++
	if s.decoderRestarts > 8 {
		s.notice = "Video decoder stopped: " + err.Error()
		s.mu.Unlock()
		s.publish()
		return
	}
	_ = s.startDecoderLocked()
	s.mu.Unlock()
	_ = s.requestKeyframe()
	s.publish()
}

func (s *session) onDecodedFrame(gen int, f decodedFrame) {
	s.mu.Lock()
	if s.closed || gen != s.decoderGen {
		s.mu.Unlock()
		return
	}
	// A frame for another wire display means the host is still streaming the
	// previous target; wait for the selected display's frames.
	if f.displayID != 0 {
		s.mu.Unlock()
		return
	}
	s.framesDecoded++
	s.lastDecodedAt = time.Now()
	s.lastFrameJPEG = len(f.jpeg)
	s.lastFrameWidth = f.width
	s.lastFrameHeight = f.height
	s.mu.Unlock()
	s.eng.hub.publishFrame(f)
}

func (s *session) start() {
	// Authenticate the control channel first, then run the read/ping loops.
	s.sendControlAuth()
	go s.readLoop()
	go s.pingLoop()
	go s.watchdog()
}

func (s *session) sendControlAuth() {
	payload := fields{"sessionID": s.id, "sessionToken": hex.EncodeToString(s.token)}
	_ = s.send("controlAuth", s.id, payload, false)
}

func (s *session) send(kind, sid string, payload any, auth bool) error {
	data, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	message := control{Kind: kind, SessionID: sid, Timestamp: wireTime(), Payload: data}
	if auth {
		message.Counter = s.outCounter.Add(1)
		message.Nonce = make([]byte, 12)
		if _, err := rand.Read(message.Nonce); err != nil {
			return err
		}
		message.Tag = message.mac(s.token)
	}
	encoded, err := json.Marshal(message)
	if err != nil {
		return err
	}
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if s.ctx.Err() != nil {
		return context.Canceled
	}
	if err := sendPacket(s.conn, s.controlTag, encoded, true); err != nil {
		go s.finish("Connection to the Mac was lost.")
		return err
	}
	return nil
}

func (s *session) readLoop() {
	for {
		_ = s.conn.SetReadDeadline(time.Now().Add(15 * time.Second))
		tag, data, err := packet(s.conn, true, wireLimit)
		if err != nil {
			if s.ctx.Err() != nil {
				return
			}
			s.finish("The connection to the Mac was lost.")
			return
		}
		switch tag {
		case s.controlTag:
			s.handleControl(data)
		case s.videoTag:
			s.handleVideo(data)
		}
	}
}

func (s *session) handleControl(data []byte) {
	var c control
	if json.Unmarshal(data, &c) != nil {
		return
	}
	now := wireTime()
	if !c.fresh(now) {
		return
	}
	requiresAuth := c.Kind == "clipboardSync" || c.Kind == "displaySwitch"
	if len(c.Tag) > 0 || c.Counter > 0 {
		if !c.valid(s.token, s.inCounter, now) {
			return
		}
		s.inCounter = c.Counter
	} else if requiresAuth {
		return
	}
	switch c.Kind {
	case "pong":
		var p pongMessage
		if json.Unmarshal(c.Payload, &p) == nil {
			s.mu.Lock()
			delete(s.pendingPings, strings.ToUpper(p.ID))
			rtt := (now - p.SentAt) * 1000
			if rtt >= 0 && rtt < 10_000 {
				if s.rttMs == 0 {
					s.rttMs = rtt
				} else {
					s.rttMs = s.rttMs*0.7 + rtt*0.3
				}
			}
			s.mu.Unlock()
		}
	case "hostStatus":
		var status hostStatusMessage
		if json.Unmarshal(c.Payload, &status) == nil {
			s.applyHostStatus(status)
		}
	case "displayLayout":
		var msg displayLayoutMessage
		if json.Unmarshal(c.Payload, &msg) == nil {
			s.mu.Lock()
			layout := msg.Layout
			s.layout = &layout
			s.displays = layout.Displays
			s.mu.Unlock()
			s.publish()
		}
	case "displayConfigurationChanged":
		var msg displayConfigurationChanged
		if json.Unmarshal(c.Payload, &msg) == nil {
			s.applyDisplayConfiguration(msg)
		}
	case "displaySwitch":
		var result displaySwitchResult
		if json.Unmarshal(c.Payload, &result) == nil {
			s.mu.Lock()
			switch result.Status {
			case "completed", "accepted":
				if result.SelectedDisplayID != "" {
					s.selectedDisplayID = result.SelectedDisplayID
				}
				if result.Status == "completed" {
					s.notice = ""
				}
			case "failed", "rejected":
				if result.Reason != "" {
					s.notice = result.Reason
				} else {
					s.notice = "Could not switch displays."
				}
			}
			s.mu.Unlock()
			s.publish()
		}
	case "clipboardSync":
		var msg clipboardSyncMessage
		if json.Unmarshal(c.Payload, &msg) == nil && msg.Source == "host" {
			s.eng.emitClipboard(msg.Text)
		}
	case "error":
		var msg errorMessage
		if json.Unmarshal(c.Payload, &msg) == nil {
			s.mu.Lock()
			s.notice = msg.Message
			s.mu.Unlock()
			s.publish()
		}
	}
}

func (s *session) applyHostStatus(status hostStatusMessage) {
	s.mu.Lock()
	if status.DisplayLayout != nil {
		layout := *status.DisplayLayout
		s.layout = &layout
		s.displays = layout.Displays
	}
	if status.SelectedDisplayID != "" {
		s.selectedDisplayID = status.SelectedDisplayID
	}
	if status.SessionMode != "" {
		s.controlEnabled = status.SessionMode != "viewOnly"
	}
	if status.LockState != "" {
		s.lockState = status.LockState
	}
	if status.SupportsRemoteUnlock != nil {
		s.supportsRemoteUnlock = *status.SupportsRemoteUnlock
	}
	if s.selectedDisplayID == "" && s.layout != nil {
		if s.layout.PrimaryDisplayID != nil {
			s.selectedDisplayID = *s.layout.PrimaryDisplayID
		} else if len(s.layout.Displays) > 0 {
			s.selectedDisplayID = s.layout.Displays[0].ID
		}
	}
	s.mu.Unlock()
	s.publish()
}

func (s *session) applyDisplayConfiguration(msg displayConfigurationChanged) {
	s.mu.Lock()
	cfg := msg.Configuration
	s.config = &cfg
	if msg.Layout != nil {
		layout := *msg.Layout
		s.layout = &layout
		s.displays = layout.Displays
	}
	if cfg.DisplayID != "" {
		s.selectedDisplayID = cfg.DisplayID
	}
	s.mu.Unlock()
	// A new display target or encoder size changes the H.264 stream; a fresh
	// decoder avoids SPS/PPS drift from the previous picture.
	s.restartDecoder()
	s.publish()
}

func (s *session) handleVideo(data []byte) {
	frame, err := parseVideoWire(data)
	if err != nil {
		return
	}
	s.mu.Lock()
	s.lastVideoAt = time.Now()
	decoder := s.decoder
	closed := s.closed
	s.mu.Unlock()
	if closed || decoder == nil {
		return
	}
	if frame.codec != 0 {
		return
	}
	native, lost := s.eng.hub.publishVideo(frame)
	if lost {
		_ = s.requestKeyframe()
	}
	s.mu.Lock()
	gen := s.decoderGen
	wasIdle := s.decoderIdle
	s.decoderIdle = native || (wasIdle && !frame.key)
	idle := s.decoderIdle
	s.mu.Unlock()
	if native {
		s.onDecodedFrame(gen, decodedFrame{
			displayID: frame.displayID, sequence: frame.sequence, pts: frame.pts,
			width: frame.width, height: frame.height, key: frame.key,
			size: len(frame.params) + len(frame.sample), at: time.Now(),
		})
	} else if !idle {
		decoder.push(frame)
	}
}

func (s *session) pingLoop() {
	tick := time.NewTicker(2 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-tick.C:
			id := uuid()
			now := wireTime()
			s.mu.Lock()
			if len(s.pendingPings) > 32 {
				for key, at := range s.pendingPings {
					if now-at > 15 {
						delete(s.pendingPings, key)
					}
				}
			}
			s.pendingPings[strings.ToUpper(id)] = now
			s.mu.Unlock()
			// The host validates authentication on EVERY control envelope,
			// including ping, before it answers with a pong.
			_ = s.send("ping", "", pingMessage{ID: id, SentAt: now}, true)
		}
	}
}

func (s *session) watchdog() {
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-tick.C:
			now := time.Now()
			s.mu.Lock()
			stalled := s.lastDecodedAt.IsZero() || now.Sub(s.lastDecodedAt) > 2500*time.Millisecond
			videoFlowing := !s.lastVideoAt.IsZero() && now.Sub(s.lastVideoAt) < time.Second
			initialWait := s.lastDecodedAt.IsZero() && now.Sub(s.startedAt) > 1500*time.Millisecond
			canAsk := s.lastKeyframeReq.IsZero() || now.Sub(s.lastKeyframeReq) > 2*time.Second
			ask := stalled && canAsk && (videoFlowing || initialWait)
			if ask {
				s.lastKeyframeReq = now
			}
			s.mu.Unlock()
			if ask {
				_ = s.requestKeyframe()
			}
		}
	}
}

func (s *session) requestKeyframe() error {
	return s.send("requestKeyframe", s.id, fields{"sessionID": s.id}, true)
}

func validQualityPreset(preset string) bool {
	switch preset {
	case "performance", "balanced", "quality", "ultra":
		return true
	}
	return false
}

func (s *session) setQuality(preset string) {
	if !validQualityPreset(preset) {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	if s.quality == preset && s.qualPending == "" {
		s.mu.Unlock()
		return
	}
	s.quality = preset
	wait := 10*time.Second + 500*time.Millisecond - time.Since(s.lastQualSent)
	if wait > 0 {
		s.qualPending = preset
		s.mu.Unlock()
		time.AfterFunc(wait, func() { s.flushPendingQuality() })
		s.publish()
		return
	}
	s.lastQualSent = time.Now()
	s.qualPending = ""
	s.mu.Unlock()
	_ = s.send("qualityAdjust", "", qualityAdjustMessage{RequestedPreset: preset, Reason: "manual"}, true)
	s.eng.store.setHostQuality(s.hostFingerprint, preset)
	s.publish()
}

func (s *session) flushPendingQuality() {
	s.mu.Lock()
	if s.closed || s.qualPending == "" || s.ctx.Err() != nil {
		s.mu.Unlock()
		return
	}
	preset := s.qualPending
	s.qualPending = ""
	s.lastQualSent = time.Now()
	s.mu.Unlock()
	_ = s.send("qualityAdjust", "", qualityAdjustMessage{RequestedPreset: preset, Reason: "manual"}, true)
	s.eng.store.setHostQuality(s.hostFingerprint, preset)
}

func (s *session) setViewOnly(viewOnly bool) {
	s.mu.Lock()
	s.viewOnly = viewOnly
	s.mu.Unlock()
	s.publish()
}

func (s *session) switchDisplay(target string) error {
	if target == "" || !uuidPattern.MatchString(target) && len(target) > 64 {
		return errors.New("invalid display")
	}
	s.mu.Lock()
	same := target == s.selectedDisplayID
	s.mu.Unlock()
	if same {
		return nil
	}
	return s.send("displaySwitch", s.id, displaySwitchRequest{
		SessionID: s.id, TargetDisplayID: target,
		SenderDeviceID: s.eng.store.id.peer.ID, RequestedAt: wireTime(),
	}, true)
}

func (s *session) sendInput(command fields) error {
	s.mu.Lock()
	blocked := s.viewOnly || s.closed || s.ctx.Err() != nil
	s.mu.Unlock()
	if blocked {
		return errInputBlocked
	}
	payload := fields{"sessionID": s.id, "command": command}
	return s.send("inputCommand", s.id, payload, true)
}

func (s *session) sendClipboard(text string) {
	if len(text) > 65_536 {
		text = text[:65_536]
	}
	_ = s.send("clipboardSync", s.id, clipboardSyncMessage{SessionID: s.id, Text: text, Source: "client"}, true)
}

func (s *session) requestClipboard() {
	_ = s.send("clipboardRequest", s.id, clipboardRequestMessage{SessionID: s.id}, true)
}

// finish ends the session exactly once and informs the engine.
func (s *session) finish(reason string) {
	s.finishOnce.Do(func() {
		s.mu.Lock()
		s.closed = true
		decoder := s.decoder
		s.decoder = nil
		s.mu.Unlock()
		s.cancel()
		_ = s.conn.Close()
		if s.signalConn != nil {
			_ = s.signalConn.Close()
		}
		if decoder != nil {
			decoder.close()
		}
		close(s.done)
		s.eng.sessionEnded(s, reason)
	})
}

func (s *session) close(reason string) {
	s.finish(reason)
	<-s.done
}

func (s *session) publish() {
	s.eng.publish()
}

func (s *session) view() *sessionView {
	s.mu.Lock()
	defer s.mu.Unlock()
	cfg := s.config
	view := &sessionView{
		SessionID: s.id, HostName: s.hostName, HostFingerprint: s.hostFingerprint, HostID: s.hostID,
		Quality: s.quality, ViewOnly: s.viewOnly, SelectedDisplayID: s.selectedDisplayID,
		FPS: s.eng.hub.currentFPS(), RTTms: s.rttMs, Frames: s.framesDecoded,
		FrameBytes: s.lastFrameJPEG, HasVideo: !s.lastDecodedAt.IsZero() && time.Since(s.lastDecodedAt) < 4*time.Second,
		LockState: s.lockState, Cursorless: s.cursorless, ControlEnabled: s.controlEnabled,
		SupportsRemoteUnlock: s.supportsRemoteUnlock,
		StatusMessage:        s.notice, StartedAt: s.startedAt.UnixMilli(),
		VideoWidth: s.lastFrameWidth, VideoHeight: s.lastFrameHeight,
	}
	if cfg != nil {
		view.StreamWidth = cfg.StreamWidth
		view.StreamHeight = cfg.StreamHeight
		view.DisplayName = cfg.DisplayName
		view.Mapping = &mappingView{
			DisplayID: cfg.DisplayID,
			CaptureX:  cfg.CaptureRect.Origin.X, CaptureY: cfg.CaptureRect.Origin.Y,
			CaptureW: cfg.CaptureRect.Size.Width, CaptureH: cfg.CaptureRect.Size.Height,
			StreamWidth: cfg.StreamWidth, StreamHeight: cfg.StreamHeight,
			LogicalWidth: cfg.LogicalWidth, LogicalHeight: cfg.LogicalHeight,
			Rotation: cfg.Rotation,
		}
	}
	if view.StreamWidth == 0 && s.lastFrameWidth > 0 {
		view.StreamWidth = float64(s.lastFrameWidth)
		view.StreamHeight = float64(s.lastFrameHeight)
	}
	for _, disp := range s.displays {
		view.Displays = append(view.Displays, displayView{
			ID: disp.ID, Name: disp.Name, Width: disp.Frame.Size.Width, Height: disp.Frame.Size.Height,
			IsPrimary: disp.IsPrimary, IsActive: disp.IsActive,
		})
	}
	if view.Mapping == nil {
		for _, disp := range s.displays {
			if disp.ID == s.selectedDisplayID {
				view.Mapping = &mappingView{
					DisplayID: disp.ID,
					CaptureW:  disp.Frame.Size.Width, CaptureH: disp.Frame.Size.Height,
					StreamWidth: float64(s.lastFrameWidth), StreamHeight: float64(s.lastFrameHeight),
					LogicalWidth: disp.Frame.Size.Width, LogicalHeight: disp.Frame.Size.Height,
					Rotation: disp.Rotation,
				}
			}
		}
	}
	if fps, mbps, frames, _, _ := s.eng.hub.stats(time.Now()); true {
		view.FPS = fps
		view.Mbps = mbps
		if frames > 0 {
			view.Frames = frames
		}
	}
	return view
}

// decodeControlEnvelope is a helper for tests.
func decodeControlEnvelope(raw []byte) (control, error) {
	var c control
	err := json.Unmarshal(raw, &c)
	if err != nil {
		return c, fmt.Errorf("control decode: %w", err)
	}
	return c, nil
}
