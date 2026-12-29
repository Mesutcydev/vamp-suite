package main

import (
	"encoding/binary"
	"encoding/json"
	"sync"
	"time"
)

type appInfo struct {
	Name        string `json:"name"`
	Version     string `json:"version"`
	DeviceName  string `json:"deviceName"`
	Fingerprint string `json:"fingerprint"`
	OpenSSL     string `json:"openssl"`
}

type pendingConfirmation struct {
	HostName    string `json:"hostName"`
	Fingerprint string `json:"fingerprint"`
	OlderSync   bool   `json:"olderSync,omitempty"`
}

type waitingState struct {
	HostName        string `json:"hostName"`
	DeviceName      string `json:"deviceName"`
	Fingerprint     string `json:"fingerprint"`
	WaitSeconds     int    `json:"waitSeconds"`
	ShowFingerprint bool   `json:"showFingerprint"`
}

type sessionView struct {
	SessionID            string        `json:"sessionID"`
	HostName             string        `json:"hostName"`
	HostFingerprint      string        `json:"hostFingerprint"`
	HostID               string        `json:"hostID"`
	Quality              string        `json:"quality"`
	ViewOnly             bool          `json:"viewOnly"`
	StreamWidth          float64       `json:"streamWidth"`
	StreamHeight         float64       `json:"streamHeight"`
	VideoWidth           int           `json:"videoWidth"`
	VideoHeight          int           `json:"videoHeight"`
	SelectedDisplayID    string        `json:"selectedDisplayID"`
	Displays             []displayView `json:"displays"`
	FPS                  float64       `json:"fps"`
	RTTms                float64       `json:"rttMs"`
	Mbps                 float64       `json:"mbps"`
	Frames               uint64        `json:"frames"`
	FrameBytes           int           `json:"frameBytes"`
	HasVideo             bool          `json:"hasVideo"`
	LockState            string        `json:"lockState,omitempty"`
	Cursorless           bool          `json:"cursorless"`
	ControlEnabled       bool          `json:"controlEnabled"`
	SupportsRemoteUnlock bool          `json:"supportsRemoteUnlock"`
	StatusMessage        string        `json:"statusMessage,omitempty"`
	StartedAt            int64         `json:"startedAt"`
	DisplayName          string        `json:"displayName,omitempty"`
	Mapping              *mappingView  `json:"mapping,omitempty"`
}

type displayView struct {
	ID        string  `json:"id"`
	Name      string  `json:"name"`
	Width     float64 `json:"width"`
	Height    float64 `json:"height"`
	IsPrimary bool    `json:"isPrimary"`
	IsActive  bool    `json:"isActive"`
}

type appState struct {
	App                 appInfo              `json:"app"`
	Phase               string               `json:"phase"`
	Error               string               `json:"error,omitempty"`
	Hosts               []hostView           `json:"hosts"`
	Trusted             []trustedHost        `json:"trusted"`
	PendingConfirmation *pendingConfirmation `json:"pendingConfirmation,omitempty"`
	Waiting             *waitingState        `json:"waiting,omitempty"`
	Session             *sessionView         `json:"session,omitempty"`
	DiscoveryEnabled    bool                 `json:"discoveryEnabled"`
	FFmpegAvailable     bool                 `json:"ffmpegAvailable"`
	StateDir            string               `json:"stateDir,omitempty"`
}

type hostView struct {
	ID          string   `json:"id"`
	Name        string   `json:"name"`
	Fingerprint string   `json:"fingerprint"`
	Address     string   `json:"address,omitempty"`
	Addresses   []string `json:"addresses,omitempty"`
	Port        int      `json:"port,omitempty"`
	TLSPort     int      `json:"tlsPort,omitempty"`
	AppVersion  string   `json:"appVersion,omitempty"`
	Codecs      string   `json:"codecs,omitempty"`
	Caps        []string `json:"caps,omitempty"`
	Tailscale   bool     `json:"tailscale,omitempty"`
	Discovered  bool     `json:"discovered"`
	Trusted     bool     `json:"trusted"`
	LastSeen    int64    `json:"lastSeen,omitempty"`
}

type stateSubscriber struct {
	ch   chan []byte
	done chan struct{}
	once sync.Once
}

type frameSubscriber struct {
	ch   chan decodedFrame
	done chan struct{}
	once sync.Once
}

// videoSubscriber receives the host's H.264 without decoding it here.
type videoSubscriber struct {
	ch      chan []byte
	waitKey bool // guarded by hub.mu: nothing is decodable before a keyframe
}

type miscSubscriber struct {
	ch   chan miscEvent
	done chan struct{}
	once sync.Once
}

type miscEvent struct {
	name string
	data []byte
}

// hub holds the snapshot the UI reads over SSE and the latest decoded frame
// that the MJPEG stream fans out to browser windows.
type hub struct {
	mu          sync.Mutex
	state       appState
	stateJSON   []byte
	stateSubs   map[*stateSubscriber]struct{}
	frameSubs   map[*frameSubscriber]struct{}
	videoSubs   map[*videoSubscriber]struct{}
	miscSubs    map[*miscSubscriber]struct{}
	lastFrame   *decodedFrame
	frameSeq    uint64
	recent      []time.Time
	totalFrames uint64
	totalBytes  uint64
	started     time.Time
	stateRev    uint64
}

func newHub() *hub {
	return &hub{
		stateSubs: map[*stateSubscriber]struct{}{},
		frameSubs: map[*frameSubscriber]struct{}{},
		videoSubs: map[*videoSubscriber]struct{}{},
		miscSubs:  map[*miscSubscriber]struct{}{},
		started:   time.Now(),
	}
}

// emit broadcasts a named UI event (clipboard text, toast) to every SSE
// subscriber, independent of the state snapshot.
func (h *hub) emit(name string, value any) {
	raw, err := json.Marshal(value)
	if err != nil {
		return
	}
	event := miscEvent{name: name, data: raw}
	h.mu.Lock()
	subs := make([]*miscSubscriber, 0, len(h.miscSubs))
	for sub := range h.miscSubs {
		subs = append(subs, sub)
	}
	h.mu.Unlock()
	for _, sub := range subs {
		select {
		case sub.ch <- event:
		default:
		}
	}
}

func (h *hub) subscribeMisc() *miscSubscriber {
	sub := &miscSubscriber{ch: make(chan miscEvent, 16), done: make(chan struct{})}
	h.mu.Lock()
	h.miscSubs[sub] = struct{}{}
	h.mu.Unlock()
	return sub
}

func (h *hub) unsubscribeMisc(sub *miscSubscriber) {
	h.mu.Lock()
	delete(h.miscSubs, sub)
	h.mu.Unlock()
	sub.once.Do(func() { close(sub.done) })
}

func (h *hub) currentFPS() float64 {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.fpsLocked(time.Now())
}

func (h *hub) setState(state appState) {
	raw, err := json.Marshal(state)
	if err != nil {
		return
	}
	h.mu.Lock()
	h.state = state
	h.stateJSON = raw
	h.stateRev++
	subs := make([]*stateSubscriber, 0, len(h.stateSubs))
	for sub := range h.stateSubs {
		subs = append(subs, sub)
	}
	h.mu.Unlock()
	for _, sub := range subs {
		select {
		case sub.ch <- raw:
		default:
			// Replace any unread snapshot with the newest one.
			select {
			case <-sub.ch:
			default:
			}
			select {
			case sub.ch <- raw:
			default:
			}
		}
	}
}

func (h *hub) snapshot() (appState, []byte) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.state, append([]byte(nil), h.stateJSON...)
}

func (h *hub) subscribeState() *stateSubscriber {
	sub := &stateSubscriber{ch: make(chan []byte, 4), done: make(chan struct{})}
	h.mu.Lock()
	if h.stateJSON != nil {
		select {
		case sub.ch <- append([]byte(nil), h.stateJSON...):
		default:
		}
	}
	h.stateSubs[sub] = struct{}{}
	h.mu.Unlock()
	return sub
}

func (s *stateSubscriber) close() {
	s.once.Do(func() { close(s.done) })
}

func (h *hub) unsubscribeState(sub *stateSubscriber) {
	h.mu.Lock()
	delete(h.stateSubs, sub)
	h.mu.Unlock()
	sub.close()
}

func (h *hub) subscribeFrames() *frameSubscriber {
	sub := &frameSubscriber{ch: make(chan decodedFrame, 1), done: make(chan struct{})}
	h.mu.Lock()
	h.frameSubs[sub] = struct{}{}
	h.mu.Unlock()
	return sub
}

func (s *frameSubscriber) close() {
	s.once.Do(func() { close(s.done) })
}

func (h *hub) unsubscribeFrames(sub *frameSubscriber) {
	h.mu.Lock()
	delete(h.frameSubs, sub)
	h.mu.Unlock()
	sub.close()
}

func (h *hub) subscribeVideo() *videoSubscriber {
	sub := &videoSubscriber{ch: make(chan []byte, 32), waitKey: true}
	h.mu.Lock()
	h.videoSubs[sub] = struct{}{}
	h.mu.Unlock()
	return sub
}

func (h *hub) unsubscribeVideo(sub *videoSubscriber) {
	h.mu.Lock()
	delete(h.videoSubs, sub)
	h.mu.Unlock()
}

// publishVideo forwards one access unit to the windows that decode H.264
// themselves. native reports whether every open window does, so ffmpeg can
// rest. lost reports that a slow window skipped frames and needs a keyframe.
func (h *hub) publishVideo(frame videoFrame) (native, lost bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if len(h.videoSubs) == 0 {
		return false, false
	}
	unit, ok := annexBAccessUnit(frame)
	if !ok {
		return len(h.frameSubs) == 0, false
	}
	// [4-byte length][1-byte key flag][Annex-B access unit]
	message := make([]byte, 5, 5+len(unit))
	binary.BigEndian.PutUint32(message, uint32(len(unit)))
	if frame.key {
		message[4] = 1
	}
	message = append(message, unit...)
	for sub := range h.videoSubs {
		if sub.waitKey && !frame.key {
			continue
		}
		select {
		case sub.ch <- message:
			sub.waitKey = false
		default:
			lost = lost || !sub.waitKey
			sub.waitKey = true
		}
	}
	return len(h.frameSubs) == 0, lost
}

func (h *hub) publishFrame(frame decodedFrame) {
	now := frame.at
	if now.IsZero() {
		now = time.Now()
	}
	h.mu.Lock()
	copyFrame := frame
	h.lastFrame = &copyFrame
	h.frameSeq++
	h.totalFrames++
	h.totalBytes += uint64(frame.size)
	h.recent = append(h.recent, now)
	if len(h.recent) > 24 {
		h.recent = h.recent[len(h.recent)-24:]
	}
	subs := make([]*frameSubscriber, 0, len(h.frameSubs))
	for sub := range h.frameSubs {
		subs = append(subs, sub)
	}
	h.mu.Unlock()
	for _, sub := range subs {
		select {
		case <-sub.ch:
		default:
		}
		select {
		case sub.ch <- copyFrame:
		default:
		}
	}
}

func (h *hub) fpsLocked(now time.Time) float64 {
	if len(h.recent) < 2 {
		return 0
	}
	first, last := h.recent[0], h.recent[len(h.recent)-1]
	span := last.Sub(first).Seconds()
	if span <= 0 {
		return 0
	}
	// Ignore a long idle gap dominating the average.
	if now.Sub(last) > 2*time.Second {
		return 0
	}
	return float64(len(h.recent)-1) / span
}

// stats returns the current FPS and averages since the stream started.
func (h *hub) stats(now time.Time) (fps float64, avgMbps float64, totalFrames uint64, totalBytes uint64, last *decodedFrame) {
	h.mu.Lock()
	defer h.mu.Unlock()
	fps = h.fpsLocked(now)
	elapsed := now.Sub(h.started).Seconds()
	if elapsed > 0 {
		avgMbps = float64(h.totalBytes) * 8 / 1e6 / elapsed
	}
	return fps, avgMbps, h.totalFrames, h.totalBytes, h.lastFrame
}

func (h *hub) resetFrameStats() {
	h.mu.Lock()
	h.recent = nil
	h.totalFrames = 0
	h.totalBytes = 0
	h.started = time.Now()
	h.mu.Unlock()
}

func (h *hub) clearFrames() {
	h.mu.Lock()
	h.lastFrame = nil
	h.recent = nil
	h.mu.Unlock()
}
