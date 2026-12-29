package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const controlTag = 0
const videoTag = 1
const desktopID = "1"

type sessionOffer struct {
	SessionID          string
	SDP                string
	RequestedDisplayID string
	QualityPreset      string
	ClientCapabilities int
	ClientProductRole  string
	SealedSessionToken []byte
	SessionToken       *string
}

type descriptor struct {
	DataPort    int              `json:"dataPort,omitempty"`
	SessionID   string           `json:"sessionID"`
	Channels    []string         `json:"channels"`
	ChannelTags map[string]uint8 `json:"channelTags,omitempty"`
}

func validPreset(preset string) bool {
	switch preset {
	case "balanced", "performance", "quality", "ultra":
		return true
	}
	return false
}

func (o sessionOffer) valid() bool {
	var d descriptor
	if json.Unmarshal([]byte(o.SDP), &d) != nil || !uuidPattern.MatchString(d.SessionID) || d.DataPort != 0 ||
		len(d.Channels) > 16 || !validPreset(o.QualityPreset) ||
		(o.ClientProductRole != "" && o.ClientProductRole != "remoteControl") ||
		(o.ClientCapabilities != 0 && o.ClientCapabilities&(1<<1) == 0) {
		return false
	}
	return len(o.SealedSessionToken) > 0 || (o.SessionToken != nil && *o.SessionToken != "")
}

// negotiationToken resolves the data-channel token under the same policy as
// macOS Sync: updated clients are sealed-only, while legacy clients that
// predate the signed key exchange may be accepted only with the explicit
// --allow-legacy-clients opt-in.
func negotiationToken(offer sessionOffer, allowLegacy bool, unseal func([]byte) ([]byte, error)) (token []byte, legacy bool, err error) {
	signedClient := offer.ClientCapabilities&(1<<17) != 0
	if signedClient {
		if len(offer.SealedSessionToken) == 0 || offer.SessionToken != nil {
			return nil, false, errors.New("the session token was not sealed")
		}
		token, err = unseal(offer.SealedSessionToken)
		if err != nil || len(token) != 32 {
			return nil, false, errors.New("the sealed session token could not be opened")
		}
		return token, false, nil
	}
	if len(offer.SealedSessionToken) > 0 {
		token, err = unseal(offer.SealedSessionToken)
		if err != nil || len(token) != 32 {
			return nil, false, errors.New("the sealed session token could not be opened")
		}
		return token, false, nil
	}
	if !allowLegacy {
		return nil, false, errors.New("this client uses the legacy plaintext session token; update it, or start the host with --allow-legacy-clients")
	}
	if offer.SessionToken == nil || len(*offer.SessionToken) != 64 {
		return nil, false, errors.New("the legacy session token was missing or invalid")
	}
	token, err = hex.DecodeString(*offer.SessionToken)
	if err != nil || len(token) != 32 {
		return nil, false, errors.New("the legacy session token was missing or invalid")
	}
	return token, true, nil
}

type application struct {
	Bundle  string            `json:"bundleIdentifier"`
	Name    string            `json:"name"`
	Running bool              `json:"isRunning"`
	Active  bool              `json:"isActive"`
	Windows []string          `json:"windowIDs"`
	Titles  map[string]string `json:"windowTitles,omitempty"`
	class   string
}

type target struct {
	Kind       string `json:"kind"`
	Identifier string `json:"identifier"`
}

type request struct {
	SessionID       string  `json:"sessionID"`
	SenderID        string  `json:"senderDeviceID"`
	RequestID       string  `json:"requestID,omitempty"`
	Offset          int     `json:"offset,omitempty"`
	Target          target  `json:"target"`
	TargetDisplayID string  `json:"targetDisplayID"`
	Bundle          string  `json:"bundleIdentifier"`
	SizingMode      string  `json:"sizingMode"`
	Aspect          float64 `json:"clientViewportAspect"`
	ViewportWidth   float64 `json:"viewportWidth"`
	ViewportHeight  float64 `json:"viewportHeight"`
	LaunchIfNeeded  bool    `json:"launchIfNeeded"`
}

type secondaryStream struct {
	displayID string
	wireID    uint8
	capture   *capture
	stop      chan struct{}
	once      sync.Once
}

func (sec *secondaryStream) terminate() {
	sec.once.Do(func() {
		close(sec.stop)
		if sec.capture != nil {
			sec.capture.stop()
		}
	})
}

type secondarySpec struct {
	displayID string
	wireID    uint8
}

type streamFrame struct {
	source *secondaryStream
	wireID uint8
	frame  encodedFrame
	closed bool
}

type session struct {
	h          *host
	ctx        context.Context
	cancel     context.CancelFunc
	id         string
	peer       peer
	attempt    uint64
	offer      sessionOffer
	token      []byte
	desktop    bool
	cursorless bool

	conn                                       *net.TCPConn
	link                                       io.Writer
	authenticated                              bool
	inCounter, outCounter                      uint64
	videoSequence                              uint64
	capture                                    *capture
	window                                     uint32
	bounds                                     geometry
	displays                                   []displayInfo
	displayMap                                 map[string]displayInfo
	primaryDisplayID                           string
	selectedDisplayID                          string
	videoSequences                             map[uint8]uint64
	secondaries                                map[string]*secondaryStream
	extraFrames                                chan streamFrame
	preset                                     string
	input                                      inputState
	started                                    time.Time
	lastSwitch                                 time.Time
	inputAccepted, inputRejected, authRejected int
	lastList                                   []application
	lastRecovery                               time.Time
	lastInventory                              time.Time
	originalSizes                              map[uint32]geometry
	finished                                   chan struct{}
	resumeWindow                               uint32
	lastClipboard                              time.Time
	panelStream                                atomic.Pointer[string]
	panelFrames                                atomic.Uint64
	authLogs, inputLogs                        int
}

// logDiagnostic writes a short, fixed classification to the host log. It never
// includes coordinates, keys, text, or other payload content.
func (s *session) logDiagnostic(format string, args ...any) {
	if s.h.panel != nil {
		fmt.Fprintf(s.h.logWriter(), format+"\n", args...)
	}
}

func (s *session) rejectAuth(reason string) {
	s.authRejected++
	if s.authLogs < 6 {
		s.authLogs++
		s.logDiagnostic("Control message rejected: %s.", reason)
	}
}

func inputCommandKind(body []byte) string {
	var request struct {
		Command map[string]json.RawMessage `json:"command"`
	}
	if json.Unmarshal(body, &request) != nil || len(request.Command) != 1 {
		return "unknown"
	}
	for kind := range request.Command {
		switch kind {
		case "pointerMove", "pointerButton", "scroll", "key", "text":
			return kind
		}
	}
	return "unknown"
}

func inputErrorLabel(err error) string {
	switch {
	case errors.Is(err, invalidWire):
		return "invalid command payload"
	case errors.Is(err, errWayland):
		return "Wayland input unavailable or outside the selected surface"
	case errors.Is(err, errX11):
		return "X11 input unavailable or outside the selected surface"
	default:
		return "input backend rejected the command"
	}
}

func newSession(parent context.Context, h *host, offer sessionOffer, p peer, token []byte, attempt uint64) *session {
	ctx, cancel := context.WithCancel(parent)
	flags := offer.ClientCapabilities
	return &session{h: h, ctx: ctx, cancel: cancel, id: strings.ToUpper(offer.SessionID), peer: p, offer: offer,
		token: token, attempt: attempt, desktop: flags&(1<<16) != 0 && flags&(1<<4) != 0,
		cursorless: flags&(1<<15) != 0, selectedDisplayID: desktopID,
		displayMap: make(map[string]displayInfo), videoSequences: make(map[uint8]uint64),
		secondaries: make(map[string]*secondaryStream), extraFrames: make(chan streamFrame, 32),
		preset: offer.QualityPreset, started: time.Now(), originalSizes: make(map[uint32]geometry), finished: make(chan struct{})}
}

func (s *session) mark(event eventCode, value ...int) { s.h.debug.add(s.attempt, event, value...) }

func (s *session) serve(ip net.IP, signal func(string, string, any) error) {
	listener, err := s.h.net.listen(dataPort)
	if err != nil {
		s.mark("data.bind_failed")
		return
	}
	defer listener.Close()
	stopListener := context.AfterFunc(s.ctx, func() { listener.Close() })
	defer stopListener()
	answer := descriptor{dataPort, uuid(), []string{"control", "video"}, map[string]uint8{"control": controlTag, "video": videoTag}}
	encoded, err := json.Marshal(answer)
	if err != nil {
		return
	}
	body := fields{"sessionID": s.id, "sdp": string(encoded)}
	ready := fields{"sessionID": s.id, "lockState": "unlockedActiveSession", "negotiatedCapabilities": fields{
		"videoCodec": "h264", "supportsMultiDisplay": s.desktop, "supportsAudio": false,
		"supportsMacClient": s.desktop, "supportsAppStreaming": s.offer.ClientCapabilities&(1<<14) != 0,
		"supportsCursorlessCapture": s.offer.ClientCapabilities&(1<<15) != 0,
		// The Swift apps re-encode this object to check the signature and always write these
		// keys, so leaving one out makes them reject the message.
		"supportsHDR10": false, "supportsTerminal": false, "supportsMultipleTerminals": false,
		"supportsTerminalChat": false, "supportsTaskPlans": false, "supportsWorkspaces": false,
	}}
	if s.desktop {
		selected := desktopID
		if !s.h.nativeDesktop() {
			selected = desktopID
		} else if probe, err := openCaptureBackend(s.h.wayland); err == nil {
			if list, listErr := probe.displays(); listErr == nil && len(list) > 0 {
				selected = chooseDisplayID(list, s.offer.RequestedDisplayID)
			}
			probe.close()
		}
		if selected == "" {
			selected = desktopID
		}
		s.selectedDisplayID = selected
		body["acceptedDisplayID"], ready["selectedDisplayID"] = selected, selected
	}
	if signal(s.id, "answer", body) != nil || signal(s.id, "sessionReady", ready) != nil {
		s.mark("signal.answer_failed")
		return
	}
	s.mark("signal.answer_sent")
	deadline := time.Now().Add(10 * time.Second)
	for {
		conn, secure := s.acceptData(listener, ip, deadline)
		if secure == nil {
			s.mark("data.connection_failed")
			return
		}
		s.conn, s.link = conn, secure
		s.authenticated = false
		stopData := context.AfterFunc(s.ctx, func() { conn.Close() })
		s.mark("data.tls_ready")
		s.run(secure)
		stopData()
		conn.Close()
		secure.free()
		if s.ctx.Err() != nil || !s.h.desktop.active.Load() {
			return
		}
		s.mark("data.awaiting_reattach")
		deadline = time.Now().Add(20 * time.Second)
		// The sealed token and counter belong to the signaling session and
		// survive socket replacement. A retry must authenticate on the new TLS link.
	}
}

func (s *session) acceptData(listener *net.TCPListener, ip net.IP, deadline time.Time) (*net.TCPConn, *tlsSocket) {
	listener.SetDeadline(deadline)
	for range 8 {
		conn, err := listener.AcceptTCP()
		if err != nil {
			if s.ctx.Err() == nil && time.Now().Before(deadline) && isTransientAcceptError(err) {
				timer := time.NewTimer(10 * time.Millisecond)
				select {
				case <-s.ctx.Done():
					timer.Stop()
					return nil, nil
				case <-timer.C:
					continue
				}
			}
			break
		}
		if !ip.Equal(conn.RemoteAddr().(*net.TCPAddr).IP) {
			conn.Close()
			continue
		}
		conn.SetDeadline(minTime(deadline, time.Now().Add(2*time.Second)))
		stop := context.AfterFunc(s.ctx, func() { conn.Close() })
		secure, err := s.h.tls.accept(conn, "vamp-data-channel-v1", s.token)
		stop()
		if err == nil {
			return conn, secure
		}
		conn.Close()
		s.mark("data.tls_failed")
	}
	return nil, nil
}

func minTime(a, b time.Time) time.Time {
	if a.Before(b) {
		return a
	}
	return b
}

func (s *session) run(reader io.Reader) {
	var d desktopBackend
	if s.h.nativeDesktop() {
		var err error
		if d, err = openBackend(s.h.wayland); err != nil {
			s.mark("capture.display_failed")
			s.cancel()
			return
		}
		defer d.close()
		s.input = inputState{d: d, impl: d.newInput()}
		if s.desktop {
			if err := s.refreshDisplays(d); err != nil {
				s.mark("capture.display_failed")
				s.cancel()
				return
			}
		}
	} else {
		s.input = inputState{}
		if g, ok := s.portalGeometry(); ok {
			s.useDisplays(portalDisplay(g))
		}
	}
	defer func() {
		s.endAllCaptures()
		s.mark("input.accepted", s.inputAccepted)
		s.mark("input.rejected", s.inputRejected)
		s.mark("control.rejected", s.authRejected)
		s.mark("video.frames_sent", int(s.videoSequence))
		s.logDiagnostic("Session ended: input accepted=%d rejected=%d, control rejected=%d.", s.inputAccepted, s.inputRejected, s.authRejected)
		s.inputAccepted, s.inputRejected, s.authRejected = 0, 0, 0
	}()
	readCtx, cancelRead := context.WithCancel(s.ctx)
	requests := make(chan control, 16)
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		defer close(requests)
		for {
			s.conn.SetReadDeadline(time.Now().Add(30 * time.Second))
			tag, data, err := packet(reader, true, wireLimit)
			if err != nil || tag != controlTag {
				return
			}
			var c control
			if json.Unmarshal(data, &c) != nil {
				return
			}
			select {
			case requests <- c:
			case <-readCtx.Done():
				return
			}
		}
	}()
	defer func() { cancelRead(); s.conn.Close(); <-readDone }()
	guardTick := time.NewTicker(200 * time.Millisecond)
	defer guardTick.Stop()
	authTimeout := time.NewTimer(10 * time.Second)
	defer authTimeout.Stop()
	if s.publishStatus() != nil {
		return
	}
	for {
		var frames <-chan encodedFrame
		if s.capture != nil {
			frames = s.capture.frames
		}
		select {
		case <-s.ctx.Done():
			return
		case <-guardTick.C:
			if !s.available() {
				s.mark("desktop.blocked")
				s.cancel()
				return
			}
		case <-authTimeout.C:
			if !s.authenticated {
				s.mark("control.timeout")
				return
			}
		case c, ok := <-requests:
			if !ok {
				s.mark("data.read_ended")
				return
			}
			if err := s.handle(c); err != nil {
				s.mark("data.command_failed")
				return
			}
		case sf := <-s.extraFrames:
			if sf.source == nil || s.secondaries[sf.source.displayID] != sf.source {
				continue
			}
			if sf.closed {
				delete(s.secondaries, sf.source.displayID)
				sf.source.terminate()
				continue
			}
			if !s.available() {
				s.cancel()
				return
			}
			if err := s.sendFrameFor(sf.wireID, sf.frame); err != nil {
				s.mark("video.write_failed")
				return
			}
		case frame, ok := <-frames:
			if !ok {
				window := s.window
				s.resumeWindow = 0
				s.endCapture()
				s.mark("capture.ended")
				if !s.available() || s.desktop {
					return
				}
				lost := request{SenderID: s.peer.ID, Target: target{"window", strconv.FormatUint(uint64(window), 10)}}
				if s.targetResult(lost, "failed", "Window closed or became unavailable.", wireTime()) != nil {
					return
				}
				continue
			}
			if !s.available() {
				s.cancel()
				return
			}
			if err := s.sendFrame(frame); err != nil {
				s.mark("video.write_failed")
				return
			}
		}
	}
}

func (s *session) available() bool {
	if s.ctx.Err() != nil || !s.h.desktop.active.Load() {
		return false
	}
	return s.input.d == nil || s.input.d.unlocked()
}

func (s *session) send(kind, sessionID string, payload any, auth bool) error {
	data, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	message := control{Kind: kind, SessionID: sessionID, Timestamp: wireTime(), Payload: data}
	if auth {
		s.outCounter++
		message.Counter = s.outCounter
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
	s.conn.SetWriteDeadline(time.Now().Add(3 * time.Second))
	return sendPacket(s.link, controlTag, encoded, true)
}

// sendFrame sends a frame of the primary stream. When the encoder restarted at
// a new source size, a desktop client is told first so it can reconfigure its
// decoder before the resized keyframe.
func (s *session) sendFrame(frame encodedFrame) error {
	if s.adoptFrameSize(frame) {
		s.mark("capture.resized")
		if s.window == 0 && s.desktop {
			if err := s.sendDisplayConfiguration("desktop_resized"); err != nil {
				return err
			}
		}
	}
	return s.sendFrameFor(0, frame)
}

func (s *session) sendFrameFor(wireID uint8, frame encodedFrame) error {
	if s.videoSequences == nil {
		s.videoSequences = make(map[uint8]uint64)
	}
	sequence := s.videoSequences[wireID] + 1
	s.conn.SetWriteDeadline(time.Now().Add(3 * time.Second))
	data := videoWireWithDisplay(frame, sequence, time.Since(s.started).Seconds(), frame.width, frame.height, wireID)
	if err := sendPacket(s.link, videoTag, data, true); err != nil {
		return err
	}
	s.videoSequences[wireID] = sequence
	s.videoSequence++
	s.panelFrames.Store(s.videoSequence)
	if s.videoSequence == 1 {
		s.mark("video.first_frame", len(data))
	}
	return nil
}

func (s *session) display() string {
	if s.window == 0 && s.desktop {
		if s.selectedDisplayID != "" {
			return s.selectedDisplayID
		}
		return desktopID
	}
	if s.window == 0 {
		return desktopID
	}
	return strconv.FormatUint(uint64(s.window), 10)
}

func buildDisplayLayout(displays []displayInfo, primaryID string) fields {
	if len(displays) == 0 {
		return fields{"primaryDisplayID": primaryID, "virtualBounds": fields{
			"origin": fields{"x": 0, "y": 0}, "size": fields{"width": 0, "height": 0},
		}, "displays": []any{}}
	}
	minX, minY := displays[0].Geometry.X, displays[0].Geometry.Y
	maxX, maxY := minX+displays[0].Geometry.Width, minY+displays[0].Geometry.Height
	entries := make([]any, 0, len(displays))
	for _, info := range displays {
		g := info.Geometry
		if g.X < minX {
			minX = g.X
		}
		if g.Y < minY {
			minY = g.Y
		}
		if g.X+g.Width > maxX {
			maxX = g.X + g.Width
		}
		if g.Y+g.Height > maxY {
			maxY = g.Y + g.Height
		}
		pixelW, pixelH := g.pixelSize()
		frame := fields{
			"origin": fields{"x": g.X, "y": g.Y},
			"size":   fields{"width": g.Width, "height": g.Height},
		}
		entries = append(entries, fields{
			"id": info.ID, "name": info.Name, "frame": frame,
			"pixelSize":   fields{"width": pixelW, "height": pixelH},
			"scaleFactor": g.scaleFactor(), "rotation": 0,
			"isPrimary": info.ID == primaryID, "isActive": true,
		})
	}
	virtual := fields{
		"origin": fields{"x": minX, "y": minY},
		"size":   fields{"width": maxX - minX, "height": maxY - minY},
	}
	return fields{"primaryDisplayID": primaryID, "virtualBounds": virtual, "displays": entries}
}

func (s *session) displayLayoutFields() fields {
	return buildDisplayLayout(s.displays, s.primaryDisplayID)
}

func chooseDisplayID(list []displayInfo, requested string) string {
	if requested != "" {
		for _, info := range list {
			if info.ID == requested {
				return requested
			}
		}
	}
	for _, info := range list {
		if info.Primary {
			return info.ID
		}
	}
	if len(list) > 0 {
		return list[0].ID
	}
	return desktopID
}

func (s *session) refreshDisplays(d desktopBackend) error {
	list, err := d.displays()
	if err != nil {
		return err
	}
	if len(list) == 0 {
		return errX11
	}
	s.useDisplays(list)
	return nil
}

func portalDisplay(g geometry) []displayInfo {
	return []displayInfo{{ID: desktopID, Name: "Linux Desktop", Geometry: g, Primary: true}}
}

// useDisplays records the available displays and keeps the current selection
// while it still exists.
func (s *session) useDisplays(list []displayInfo) {
	s.displays = list
	s.displayMap = make(map[string]displayInfo, len(list))
	primaryID := ""
	for index := range list {
		if list[index].ID == "" {
			list[index].ID = fmt.Sprintf("display-%d", index+1)
		}
		if list[index].Name == "" {
			list[index].Name = list[index].ID
		}
		if list[index].Primary && primaryID == "" {
			primaryID = list[index].ID
		}
		s.displayMap[list[index].ID] = list[index]
	}
	if primaryID == "" {
		primaryID = list[0].ID
		list[0].Primary = true
		s.displayMap[list[0].ID] = list[0]
	}
	for _, info := range list {
		if info.ID != primaryID && info.Primary {
			info.Primary = false
			s.displayMap[info.ID] = info
		}
	}
	s.primaryDisplayID = primaryID
	s.selectedDisplayID = chooseDisplayID(list, s.selectedDisplayID)
}

// captureBounds resolves the source geometry for a capture target. A Wayland
// portal session only has the full desktop.
func (s *session) captureBounds(window uint32) (geometry, error) {
	if s.input.d == nil {
		if window != 0 {
			return geometry{}, errX11
		}
		if g, ok := s.portalGeometry(); ok {
			return g, nil
		}
		// The size is unknown until the ScreenCast stream starts. Start with a
		// placeholder and take the real size from the first encoded frame.
		return geometry{Width: 1920, Height: 1080}, nil
	}
	if window != 0 || !s.desktop {
		return s.input.d.bounds(window)
	}
	if _, ok := s.displayMap[s.selectedDisplayID]; !ok {
		if err := s.refreshDisplays(s.input.d); err != nil {
			return geometry{}, err
		}
	}
	return s.displayMap[s.selectedDisplayID].Geometry, nil
}

// adoptFrameSize updates the session geometry when a frame was captured at a
// different source size. It reports whether anything changed.
func (s *session) adoptFrameSize(frame encodedFrame) bool {
	w, h := s.bounds.pixelSize()
	if frame.sourceWidth <= 0 || frame.sourceHeight <= 0 || (frame.sourceWidth == w && frame.sourceHeight == h) {
		return false
	}
	g := geometry{Width: frame.sourceWidth, Height: frame.sourceHeight}
	if s.input.d == nil {
		s.useDisplays(portalDisplay(g))
	} else if s.window == 0 && s.desktop {
		if s.refreshDisplays(s.input.d) == nil {
			g = s.displayMap[s.selectedDisplayID].Geometry
		}
	} else if current, err := s.input.d.bounds(s.window); err == nil {
		g = current
	}
	if w, h := g.pixelSize(); w != frame.sourceWidth || h != frame.sourceHeight {
		g.PixelWidth, g.PixelHeight = frame.sourceWidth, frame.sourceHeight
	}
	s.bounds = g
	return true
}

func (s *session) portalGeometry() (geometry, bool) {
	if source, ok := s.h.backend.(desktopGeometrySource); ok {
		return source.DesktopGeometry()
	}
	return geometry{}, false
}

func (s *session) sendDisplayConfiguration(reason string) error {
	g := s.bounds
	info, ok := s.displayMap[s.selectedDisplayID]
	if !ok {
		info = displayInfo{ID: s.display(), Name: "Linux Desktop"}
	}
	pixelW, pixelH := g.pixelSize()
	streamW, streamH := pixelW, pixelH
	if s.capture != nil {
		streamW, streamH = s.capture.dimensions()
	}
	message := fields{"sessionID": s.id, "layout": s.displayLayoutFields(), "changedAt": wireTime(), "configuration": fields{
		"displayID": info.ID, "displayName": info.Name,
		"pixelWidth": pixelW, "pixelHeight": pixelH,
		"logicalWidth": g.Width, "logicalHeight": g.Height,
		"backingScaleFactor": g.scaleFactor(), "originX": g.X, "originY": g.Y,
		"rotation": 0, "isMain": info.ID == s.primaryDisplayID, "isActive": true,
		"streamWidth": streamW, "streamHeight": streamH,
		"captureRect": fields{"origin": fields{"x": 0, "y": 0}, "size": fields{"width": g.Width, "height": g.Height}},
	}}
	if reason != "" {
		message["reason"] = reason
	}
	return s.send("displayConfigurationChanged", s.id, message, false)
}

func (s *session) publishStatus() error {
	mode := "viewOnly"
	if s.h.input {
		mode = "fullControl"
	}
	status := fields{"hostID": s.h.id.peer.ID, "connectionState": "connected", "activeSessionID": s.id,
		"sessionMode": mode, "supportsRemoteUnlock": false, "lockState": "unlockedActiveSession"}
	if s.desktop {
		// The Wayland portal reports its size once capture starts.
		if len(s.displays) > 0 {
			status["displayLayout"] = s.displayLayoutFields()
			status["selectedDisplayID"] = s.selectedDisplayID
		}
	}
	return s.send("hostStatus", s.id, status, false)
}

func (s *session) configureCapture(window uint32) (encodedFrame, error) {
	s.endCapture()
	if !s.available() {
		return encodedFrame{}, errX11
	}
	g, err := s.captureBounds(window)
	if err != nil {
		return encodedFrame{}, err
	}
	s.mark("capture.starting")
	var c *capture
	if s.input.d != nil {
		c, err = startCaptureBackend(s.ctx, s.h.ffmpeg, s.h.encoder, s.h.wayland, window, g, s.preset, !s.cursorless, s.h.desktop.active.Load)
	} else {
		c, err = s.h.backend.Start(s.ctx, window, g, s.preset, s.h.desktop.active.Load)
	}
	if err != nil {
		s.mark("capture.start_failed")
		return encodedFrame{}, err
	}
	frame, err := c.first()
	if err != nil || !s.available() {
		c.stop()
		<-c.done
		s.mark("capture.first_frame_failed")
		return encodedFrame{}, errX11
	}
	s.capture, s.window, s.bounds = c, window, g
	if s.input.d == nil {
		s.useDisplays(portalDisplay(g))
	}
	s.adoptFrameSize(frame)
	s.resumeWindow = window
	title := "Linux Desktop"
	if window != 0 && s.input.d != nil {
		title = s.input.d.windowTitle(window)
	}
	if title == "" {
		title = "App window"
	}
	s.panelStream.Store(&title)
	s.mark("capture.ready")
	return frame, nil
}

func (s *session) endCapture() {
	s.panelStream.Store(nil)
	s.input.release()
	if s.capture != nil {
		s.capture.stop()
		<-s.capture.done
		s.capture = nil
	}
}

func (s *session) secondarySpecs() []secondarySpec {
	specs := make([]secondarySpec, 0, len(s.secondaries))
	for _, sec := range s.secondaries {
		specs = append(specs, secondarySpec{displayID: sec.displayID, wireID: sec.wireID})
	}
	sort.Slice(specs, func(i, j int) bool { return specs[i].wireID < specs[j].wireID })
	return specs
}

func (s *session) endSecondaries() {
	for id, sec := range s.secondaries {
		sec.terminate()
		delete(s.secondaries, id)
	}
}

func (s *session) endAllCaptures() {
	s.endSecondaries()
	s.endCapture()
}

func (s *session) startSecondary(spec secondarySpec) error {
	if !s.desktop || s.capture == nil || s.window != 0 {
		return nil
	}
	if spec.wireID < 1 || spec.wireID > 3 || spec.displayID == s.selectedDisplayID {
		return nil
	}
	info, ok := s.displayMap[spec.displayID]
	if !ok {
		return nil
	}
	if existing := s.secondaries[spec.displayID]; existing != nil {
		if existing.wireID == spec.wireID {
			return nil
		}
		existing.terminate()
		delete(s.secondaries, spec.displayID)
	}
	c, err := startCaptureBackend(s.ctx, s.h.ffmpeg, s.h.encoder, s.h.wayland, 0, info.Geometry, s.preset, !s.cursorless, s.h.desktop.active.Load)
	if err != nil {
		s.mark("capture.start_failed")
		return err
	}
	frame, err := c.first()
	if err != nil || !s.available() {
		c.stop()
		<-c.done
		s.mark("capture.first_frame_failed")
		return errX11
	}
	sec := &secondaryStream{displayID: spec.displayID, wireID: spec.wireID, capture: c, stop: make(chan struct{})}
	s.secondaries[spec.displayID] = sec
	if err := s.sendFrameFor(sec.wireID, frame); err != nil {
		delete(s.secondaries, spec.displayID)
		sec.terminate()
		return err
	}
	go func(stream *secondaryStream) {
		for {
			select {
			case <-stream.stop:
				return
			case <-s.ctx.Done():
				return
			case next, ok := <-stream.capture.frames:
				if !ok {
					select {
					case s.extraFrames <- streamFrame{source: stream, wireID: stream.wireID, closed: true}:
					case <-s.ctx.Done():
					}
					return
				}
				select {
				case s.extraFrames <- streamFrame{source: stream, wireID: stream.wireID, frame: next}:
				case <-stream.stop:
					return
				case <-s.ctx.Done():
					return
				}
			}
		}
	}(sec)
	return nil
}

func (s *session) restartSecondaries(specs []secondarySpec) error {
	s.endSecondaries()
	for _, spec := range specs {
		if err := s.startSecondary(spec); err != nil {
			return err
		}
	}
	return nil
}

func (s *session) setActiveDisplays(ids []string) error {
	if !s.desktop || s.window != 0 || s.capture == nil {
		return nil
	}
	wanted := make([]secondarySpec, 0, 3)
	seen := map[string]bool{}
	for index, id := range ids {
		if index == 0 || id == "" || id == s.selectedDisplayID || seen[id] {
			continue
		}
		if _, ok := s.displayMap[id]; !ok {
			continue
		}
		seen[id] = true
		wanted = append(wanted, secondarySpec{displayID: id, wireID: uint8(len(wanted) + 1)})
		if len(wanted) >= 3 {
			break
		}
	}
	wantedMap := map[string]uint8{}
	for _, spec := range wanted {
		wantedMap[spec.displayID] = spec.wireID
	}
	for id, sec := range s.secondaries {
		if wire, ok := wantedMap[id]; !ok || wire != sec.wireID {
			sec.terminate()
			delete(s.secondaries, id)
		}
	}
	for _, spec := range wanted {
		if existing := s.secondaries[spec.displayID]; existing != nil && existing.wireID == spec.wireID {
			continue
		}
		if err := s.startSecondary(spec); err != nil {
			// A failed secondary must not take down the primary stream.
			continue
		}
	}
	return nil
}

func (s *session) desktopCapture() error {
	frame, err := s.configureCapture(0)
	if err != nil {
		return err
	}
	if err := s.sendDisplayConfiguration(""); err != nil {
		return err
	}
	return s.sendFrame(frame)
}

func (s *session) handle(c control) error {
	if !c.fresh() {
		s.rejectAuth("timestamp is stale or in the future")
		return nil
	}
	switch c.Kind {
	case "ping":
		var p struct {
			ID     string
			SentAt *float64
		}
		if json.Unmarshal(c.Payload, &p) == nil && uuidPattern.MatchString(p.ID) && p.SentAt != nil {
			return s.send("pong", "", fields{"id": p.ID, "sentAt": p.SentAt, "receivedAt": wireTime()}, false)
		}
		return nil
	case "controlAuth":
		if s.authenticated {
			return nil
		}
		var p struct{ SessionID, SessionToken string }
		if json.Unmarshal(c.Payload, &p) != nil || !sameID(c.SessionID, s.id) || !sameID(p.SessionID, s.id) {
			s.rejectAuth("control authentication payload or session ID is invalid")
			return nil
		}
		token, err := hex.DecodeString(p.SessionToken)
		if err != nil || !hmac.Equal(token, s.token) {
			s.rejectAuth("control authentication token did not match")
			return nil
		}
		s.authenticated = true
		s.mark("control.authenticated")
		if s.desktop {
			return s.desktopCapture()
		}
		if s.resumeWindow != 0 {
			frame, err := s.configureCapture(s.resumeWindow)
			if err != nil {
				s.resumeWindow = 0
				return nil
			}
			s.mark("capture.reattached")
			return s.sendFrame(frame)
		}
		return nil
	}
	matchesSession := sameID(c.SessionID, s.id) || (c.Kind == "qualityAdjust" && c.SessionID == "") || (c.Kind == "setActiveDisplays" && c.SessionID == "")
	if !s.authenticated {
		s.rejectAuth("control channel is not authenticated yet")
		return nil
	}
	if !matchesSession {
		s.rejectAuth("session ID does not match")
		return nil
	}
	if !c.valid(s.token, s.inCounter) {
		s.rejectAuth("authentication tag, nonce, counter, or freshness check failed")
		return nil
	}
	s.inCounter = c.Counter
	if !s.available() {
		return errors.New("desktop unavailable")
	}
	switch c.Kind {
	case "inputCommand":
		if !s.h.input {
			s.inputRejected++
			if s.inputLogs < 8 {
				s.inputLogs++
				s.logDiagnostic("Remote input rejected: host is in view-only mode.")
			}
		} else if s.capture == nil {
			s.inputRejected++
			if s.inputLogs < 8 {
				s.inputLogs++
				s.logDiagnostic("Remote input rejected: no active stream is capturing.")
			}
		} else if err := s.input.inject(s.window, s.bounds, s.id, s.display(), c.Payload); err != nil {
			s.inputRejected++
			if s.inputLogs < 8 {
				s.inputLogs++
				s.logDiagnostic("Remote input rejected: %s.", inputErrorLabel(err))
			}
		} else {
			s.inputAccepted++
			if s.inputLogs < 8 {
				s.inputLogs++
				s.logDiagnostic("Remote input accepted (kind %s).", inputCommandKind(c.Payload))
			}
		}
	case "clipboardSync", "clipboardRequest":
		return s.clipboard(c)
	case "applicationList", "streamTargetSwitch", "applicationClose", "displaySwitch":
		var req request
		if json.Unmarshal(c.Payload, &req) != nil || !sameID(req.SessionID, s.id) || !sameID(req.SenderID, s.peer.ID) ||
			(req.RequestID != "" && !uuidPattern.MatchString(req.RequestID)) {
			return nil
		}
		switch c.Kind {
		case "applicationList":
			return s.list(req)
		case "streamTargetSwitch":
			return s.switchTarget(req)
		case "applicationClose":
			return s.closeApplication(req)
		case "displaySwitch":
			status := "rejected"
			reason := ""
			if s.desktop {
				if _, ok := s.displayMap[req.TargetDisplayID]; !ok {
					reason = "Display is no longer available."
				} else if s.window != 0 {
					s.selectedDisplayID = req.TargetDisplayID
					s.endSecondaries()
					if err := s.desktopCapture(); err != nil {
						return err
					}
					status = "completed"
				} else if req.TargetDisplayID != s.selectedDisplayID {
					if sec := s.secondaries[req.TargetDisplayID]; sec != nil {
						delete(s.secondaries, req.TargetDisplayID)
						sec.terminate()
					}
					s.selectedDisplayID = req.TargetDisplayID
					if err := s.desktopCapture(); err != nil {
						return err
					}
					status = "completed"
				} else {
					status = "completed"
				}
			}
			result := endpointResult(req, fields{
				"selectedDisplayID": s.selectedDisplayID, "status": status,
				"startedAt": wireTime(), "completedAt": wireTime(),
			})
			if reason != "" {
				result["reason"] = reason
			}
			return s.send("displaySwitch", s.id, result, true)
		}
	case "setActiveDisplays":
		var message struct {
			SessionID  *string
			DisplayIDs []string
		}
		if json.Unmarshal(c.Payload, &message) != nil || (message.SessionID != nil && !sameID(*message.SessionID, s.id)) {
			return nil
		}
		return s.setActiveDisplays(message.DisplayIDs)
	case "requestKeyframe":
		var req request
		if json.Unmarshal(c.Payload, &req) == nil && sameID(req.SessionID, s.id) {
			requested := s.capture != nil && s.capture.requestKeyframe()
			for _, sec := range s.secondaries {
				requested = sec.capture.requestKeyframe() || requested
			}
			if requested {
				s.markOncePerSecond("video.keyframe_requested")
			}
		}
	case "qualityAdjust":
		// Existing clients recommend a preset but omit a nested session ID.
		var req struct{ RequestedPreset string }
		if json.Unmarshal(c.Payload, &req) != nil || !validPreset(req.RequestedPreset) || req.RequestedPreset == s.preset {
			return nil
		}
		if time.Since(s.lastSwitch) < time.Second {
			return nil
		}
		s.lastSwitch = time.Now()
		s.preset = req.RequestedPreset
		s.mark("video.quality_changed")
		if s.capture == nil {
			return nil
		}
		if s.desktop && s.window == 0 {
			specs := s.secondarySpecs()
			if err := s.desktopCapture(); err != nil {
				return err
			}
			return s.restartSecondaries(specs)
		}
		frame, err := s.configureCapture(s.window)
		if err != nil {
			return err
		}
		return s.sendFrame(frame)
	}
	return nil
}

func (s *session) markOncePerSecond(code eventCode) {
	// Recovery requests can arrive in bursts. Reuse the normal diagnostic
	// sample cadence without allowing repeated requests to evict setup events.
	if time.Since(s.lastRecovery) >= time.Second {
		s.lastRecovery = time.Now()
		s.mark(code)
	}
}

func endpointResult(req request, values fields) fields {
	values["sessionID"], values["senderDeviceID"] = req.SessionID, req.SenderID
	if req.RequestID != "" {
		values["requestID"] = req.RequestID
	}
	return values
}

func (s *session) list(req request) error {
	if req.Offset < 0 || req.Offset > 576 {
		return nil
	}
	if req.Offset == 0 && s.resumeWindow != 0 {
		s.resumeWindow = 0
		s.endSecondaries()
		s.endCapture()
		s.mark("capture.returned_to_browser")
	}
	if req.Offset == 0 && (s.lastList == nil || time.Since(s.lastInventory) > 500*time.Millisecond) {
		s.lastInventory = time.Now()
		list, err := s.inventory()
		if err != nil {
			s.mark("inventory.failed")
			list = []application{}
		}
		s.lastList = list
		s.mark("inventory.ready", len(list))
	}
	if req.Offset > len(s.lastList) {
		return nil
	}
	end := min(req.Offset+40, len(s.lastList))
	items := append([]application{}, s.lastList[req.Offset:end]...)
	result := endpointResult(req, fields{"offset": req.Offset, "applications": items, "capturedAt": wireTime()})
	if end < len(s.lastList) {
		result["nextOffset"] = end
	}
	return s.send("applicationList", s.id, result, true)
}

func (s *session) switchTarget(req request) error {
	start := wireTime()
	if time.Since(s.lastSwitch) < 500*time.Millisecond {
		return s.targetResult(req, "rejected", "Wait for the current window switch to finish.", start)
	}
	s.lastSwitch = time.Now()
	if req.Target.Kind == "display" && s.desktop {
		if _, ok := s.displayMap[req.Target.Identifier]; ok {
			if req.Target.Identifier != s.selectedDisplayID {
				if sec := s.secondaries[req.Target.Identifier]; sec != nil {
					delete(s.secondaries, req.Target.Identifier)
					sec.terminate()
				}
				s.selectedDisplayID = req.Target.Identifier
			}
			return s.desktopCapture()
		}
	}
	s.endSecondaries()
	windowID, err := s.windowFor(req.Target)
	if err != nil {
		return s.targetResult(req, "failed", "Could not enumerate X11 windows.", start)
	}
	if windowID == 0 && req.LaunchIfNeeded {
		windowID, err = s.launch(req.Target)
		if err != nil {
			s.mark("capture.launch_failed")
			return s.targetResult(req, "failed", "The application did not open an X11 window.", start)
		}
	}
	if windowID == 0 {
		s.mark("capture.target_rejected")
		return s.targetResult(req, "rejected", "Select an open X11 window or an app enabled for launch.", start)
	}
	window := strconv.FormatUint(uint64(windowID), 10)

	if s.h.input && s.input.d != nil {
		s.endCapture()
		s.input.d.activate(windowID)
		req.SizingMode = s.resizeWindow(req, windowID)
	}
	frame, err := s.configureCapture(windowID)
	req.Target = target{"window", window}
	if err != nil {
		return s.targetResult(req, "failed", "The X11 window could not be captured.", start)
	}
	if err := s.targetResult(req, "completed", "", start); err != nil {
		return err
	}
	return s.sendFrame(frame)
}

func (s *session) targetResult(req request, status, reason string, start float64) error {
	if req.SessionID == "" {
		req.SessionID = s.id
	}
	result := endpointResult(req, fields{"resolvedTarget": req.Target, "status": status, "startedAt": start, "completedAt": wireTime()})
	if reason != "" {
		result["reason"] = reason
	}
	if status == "completed" {
		result["width"], result["height"], result["scaleFactor"] = s.bounds.Width, s.bounds.Height, s.bounds.scaleFactor()
		if s.h.input && req.SizingMode != "" {
			result["appliedSizingMode"] = req.SizingMode
		}
	}
	return s.send("streamTargetSwitch", s.id, result, true)
}

func (s *session) resizeWindow(req request, id uint32) string {
	d := s.input.d
	if d == nil {
		return ""
	}
	current, err := d.bounds(id)
	if err != nil {
		return ""
	}
	original, exists := s.originalSizes[id]
	if !exists {
		if len(s.originalSizes) >= 128 {
			clear(s.originalSizes)
		}
		original = current
		s.originalSizes[id] = original
	}
	mode := "original"
	w, h := original.Width, original.Height
	if req.SizingMode == "adaptive" {
		aspect := req.Aspect
		if req.ViewportWidth > 0 && req.ViewportHeight > 0 {
			aspect = req.ViewportWidth / req.ViewportHeight
		}
		if aspect < 0.25 || aspect > 4 {
			return mode
		}
		root, err := d.bounds(0)
		if err != nil {
			return mode
		}
		area := float64(w * h)
		w = min(root.Width-40, max(160, int(math.Sqrt(area*aspect))))
		h = min(root.Height-80, max(120, int(float64(w)/aspect)))
		w = min(root.Width-40, max(160, int(float64(h)*aspect)))
		mode = "adaptive"
	}
	if (w != current.Width || h != current.Height) && w > 0 && h > 0 && d.resize(id, w, h) {
		until := time.Now().Add(400 * time.Millisecond)
		for time.Now().Before(until) && s.available() {
			time.Sleep(25 * time.Millisecond)
			updated, err := d.bounds(id)
			if err != nil || (updated.Width != current.Width || updated.Height != current.Height) {
				break
			}
		}
		s.mark("capture.resize_requested")
	}
	return mode
}

func (s *session) closeApplication(req request) error {
	result := fields{"bundleIdentifier": req.Bundle, "status": "rejected",
		"reason": "The window could not be closed remotely.", "completedAt": wireTime()}
	if s.h.input && s.input.d != nil && time.Since(s.lastSwitch) >= 500*time.Millisecond {
		s.lastSwitch = time.Now()
		list, err := s.inventory()
		if err == nil {
			for _, app := range list {
				if app.Bundle != req.Bundle || len(app.Windows) == 0 {
					continue
				}
				id, err := strconv.ParseUint(app.Windows[0], 10, 32)
				if err == nil && id != 0 && s.input.d.requestClose(uint32(id)) {
					if s.window == uint32(id) {
						s.resumeWindow = 0
						s.endCapture()
					}
					delete(result, "reason")
					result["status"] = "completed"
					s.mark("capture.close_requested")
				}
				break
			}
		}
	}
	return s.send("applicationClose", s.id, endpointResult(req, result), true)
}
