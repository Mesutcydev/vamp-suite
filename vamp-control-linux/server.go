package main

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

//go:embed web
var webFiles embed.FS

type server struct {
	engine *engine
	hub    *hub
	token  string
	http   *http.Server
	ln     net.Listener
	port   int
	url    string

	clients      atomic.Int64
	hadClient    atomic.Bool
	onClientGone func()
	goneOnce     sync.Once
}

func newServer(eng *engine, hub *hub, port int) (*server, error) {
	tokenBytes := make([]byte, 24)
	if _, err := rand.Read(tokenBytes); err != nil {
		return nil, err
	}
	s := &server{engine: eng, hub: hub, token: hex.EncodeToString(tokenBytes)}
	ln, err := net.Listen("tcp4", "127.0.0.1:"+strconv.Itoa(port))
	if err != nil {
		return nil, err
	}
	s.ln = ln
	s.port = ln.Addr().(*net.TCPAddr).Port
	s.url = fmt.Sprintf("http://127.0.0.1:%d/?t=%s", s.port, s.token)
	mux := http.NewServeMux()
	mux.HandleFunc("/", s.handleIndex)
	mux.HandleFunc("/api/", s.handleAPI)
	mux.HandleFunc("/events", s.handleEvents)
	mux.HandleFunc("/stream.mjpg", s.handleMJPEG)
	mux.HandleFunc("/stream.h264", s.handleH264)
	mux.HandleFunc("/app.js", s.handleStatic("app.js", "text/javascript; charset=utf-8"))
	mux.HandleFunc("/style.css", s.handleStatic("style.css", "text/css; charset=utf-8"))
	mux.HandleFunc("/icon.svg", s.handleStatic("icon.svg", "image/svg+xml"))
	mux.HandleFunc("/favicon.ico", s.handleStatic("icon.svg", "image/svg+xml"))
	s.http = &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}
	return s, nil
}

func (s *server) start() {
	go func() { _ = s.http.Serve(s.ln) }()
}

func (s *server) stop() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = s.http.Shutdown(ctx)
}

func (s *server) authorized(r *http.Request) bool {
	cookie, err := r.Cookie("vamp_token")
	if err == nil && subtle.ConstantTimeCompare([]byte(cookie.Value), []byte(s.token)) == 1 {
		return true
	}
	header := r.Header.Get("X-Vamp-Token")
	if header != "" && subtle.ConstantTimeCompare([]byte(header), []byte(s.token)) == 1 {
		return true
	}
	// EventSource and <img> cannot set headers; they reuse the cookie.
	return false
}

func (s *server) handleIndex(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	queryToken := r.URL.Query().Get("t")
	if queryToken != "" {
		if subtle.ConstantTimeCompare([]byte(queryToken), []byte(s.token)) != 1 {
			http.Error(w, "Invalid session link", http.StatusForbidden)
			return
		}
		http.SetCookie(w, &http.Cookie{
			Name: "vamp_token", Value: s.token, Path: "/", HttpOnly: true,
			SameSite: http.SameSiteStrictMode, MaxAge: 0,
		})
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	if !s.authorized(r) {
		http.Error(w, "Open Vamp Control from its launcher.", http.StatusForbidden)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	data, err := webFiles.ReadFile("web/index.html")
	if err != nil {
		http.Error(w, "missing interface", http.StatusInternalServerError)
		return
	}
	_, _ = w.Write(data)
}

func (s *server) handleStatic(name, contentType string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !s.authorized(r) {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		data, err := fs.ReadFile(webFiles, "web/"+name)
		if err != nil {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", contentType)
		w.Header().Set("Cache-Control", "no-store")
		_, _ = w.Write(data)
	}
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func apiError(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]any{"ok": false, "error": message})
}

func apiOK(w http.ResponseWriter) {
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func decodeJSON(r *http.Request, dest any) error {
	body := io.LimitReader(r.Body, 128<<10)
	dec := json.NewDecoder(body)
	if err := dec.Decode(dest); err != nil {
		return errors.New("Invalid request")
	}
	return nil
}

func (s *server) handleAPI(w http.ResponseWriter, r *http.Request) {
	if !s.authorized(r) {
		apiError(w, http.StatusForbidden, "forbidden")
		return
	}
	if r.Method == http.MethodGet && r.URL.Path == "/api/state" {
		state, raw := s.hub.snapshot()
		if raw == nil {
			writeJSON(w, http.StatusOK, state)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(raw)
		return
	}
	if r.Method != http.MethodPost {
		apiError(w, http.StatusMethodNotAllowed, "Method not allowed")
		return
	}
	switch r.URL.Path {
	case "/api/connect":
		var req connectRequest
		if err := decodeJSON(r, &req); err != nil {
			apiError(w, http.StatusBadRequest, err.Error())
			return
		}
		if err := s.engine.Connect(req); err != nil {
			apiError(w, http.StatusConflict, err.Error())
			return
		}
		apiOK(w)
	case "/api/confirm":
		var req struct {
			Accept bool `json:"accept"`
		}
		if err := decodeJSON(r, &req); err != nil {
			apiError(w, http.StatusBadRequest, err.Error())
			return
		}
		s.engine.ConfirmHost(req.Accept)
		apiOK(w)
	case "/api/cancel":
		s.engine.Cancel()
		apiOK(w)
	case "/api/disconnect":
		s.engine.Disconnect()
		apiOK(w)
	case "/api/forget":
		var req struct {
			Fingerprint string `json:"fingerprint"`
		}
		if err := decodeJSON(r, &req); err != nil {
			apiError(w, http.StatusBadRequest, err.Error())
			return
		}
		if err := s.engine.Forget(req.Fingerprint); err != nil {
			apiError(w, http.StatusConflict, err.Error())
			return
		}
		apiOK(w)
	case "/api/quality":
		var req struct {
			Preset string `json:"preset"`
		}
		if err := decodeJSON(r, &req); err != nil {
			apiError(w, http.StatusBadRequest, err.Error())
			return
		}
		if err := s.engine.SetQuality(req.Preset); err != nil {
			apiError(w, http.StatusConflict, err.Error())
			return
		}
		apiOK(w)
	case "/api/viewonly":
		var req struct {
			ViewOnly bool `json:"viewOnly"`
		}
		if err := decodeJSON(r, &req); err != nil {
			apiError(w, http.StatusBadRequest, err.Error())
			return
		}
		if err := s.engine.SetViewOnly(req.ViewOnly); err != nil {
			apiError(w, http.StatusConflict, err.Error())
			return
		}
		apiOK(w)
	case "/api/display":
		var req struct {
			DisplayID string `json:"displayID"`
		}
		if err := decodeJSON(r, &req); err != nil {
			apiError(w, http.StatusBadRequest, err.Error())
			return
		}
		if err := s.engine.SwitchDisplay(req.DisplayID); err != nil {
			apiError(w, http.StatusConflict, err.Error())
			return
		}
		apiOK(w)
	case "/api/keyframe":
		if err := s.engine.RequestKeyframe(); err != nil {
			apiError(w, http.StatusConflict, err.Error())
			return
		}
		apiOK(w)
	case "/api/input":
		var req inputRequest
		if err := decodeJSON(r, &req); err != nil {
			apiError(w, http.StatusBadRequest, err.Error())
			return
		}
		if err := s.engine.SendInputCommand(req); err != nil {
			if errors.Is(err, errInputBlocked) {
				apiError(w, http.StatusLocked, err.Error())
				return
			}
			apiError(w, http.StatusBadRequest, err.Error())
			return
		}
		apiOK(w)
	case "/api/clipboard":
		var req struct {
			Text string `json:"text"`
		}
		if err := decodeJSON(r, &req); err != nil {
			apiError(w, http.StatusBadRequest, err.Error())
			return
		}
		if err := s.engine.SendClipboard(req.Text); err != nil {
			apiError(w, http.StatusConflict, err.Error())
			return
		}
		apiOK(w)
	case "/api/clipboard/request":
		if err := s.engine.RequestClipboard(); err != nil {
			apiError(w, http.StatusConflict, err.Error())
			return
		}
		apiOK(w)
	default:
		apiError(w, http.StatusNotFound, "Unknown endpoint")
	}
}

func (s *server) handleEvents(w http.ResponseWriter, r *http.Request) {
	if !s.authorized(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache, no-store")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)

	s.clients.Add(1)
	s.hadClient.Store(true)
	defer func() {
		if s.clients.Add(-1) == 0 && s.hadClient.Load() && s.onClientGone != nil {
			s.goneOnce.Do(func() { go s.onClientGone() })
		}
	}()

	stateSub := s.hub.subscribeState()
	defer s.hub.unsubscribeState(stateSub)
	miscSub := s.hub.subscribeMisc()
	defer s.hub.unsubscribeMisc(miscSub)

	writeFrame := func(name string, data []byte) bool {
		if _, err := fmt.Fprintf(w, "event: %s\ndata: %s\n\n", name, data); err != nil {
			return false
		}
		flusher.Flush()
		return true
	}
	keepalive := time.NewTicker(15 * time.Second)
	defer keepalive.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case raw := <-stateSub.ch:
			if !writeFrame("state", raw) {
				return
			}
		case ev := <-miscSub.ch:
			if !writeFrame(ev.name, ev.data) {
				return
			}
		case <-keepalive.C:
			if _, err := fmt.Fprint(w, ": keepalive\n\n"); err != nil {
				return
			}
			flusher.Flush()
		}
	}
}

func (s *server) handleMJPEG(w http.ResponseWriter, r *http.Request) {
	if !s.authorized(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "multipart/x-mixed-replace; boundary=frame")
	w.Header().Set("Cache-Control", "no-store, no-cache, must-revalidate")
	w.Header().Set("Pragma", "no-cache")
	w.WriteHeader(http.StatusOK)
	flusher.Flush()

	sub := s.hub.subscribeFrames()
	defer s.hub.unsubscribeFrames(sub)
	_ = s.engine.RequestKeyframe()
	for {
		select {
		case <-r.Context().Done():
			return
		case <-sub.done:
			return
		case frame := <-sub.ch:
			if len(frame.jpeg) == 0 {
				continue
			}
			header := fmt.Sprintf("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: %d\r\nX-Width: %d\r\nX-Height: %d\r\nX-Sequence: %d\r\n\r\n", len(frame.jpeg), frame.width, frame.height, frame.sequence)
			if _, err := io.WriteString(w, header); err != nil {
				return
			}
			if _, err := w.Write(frame.jpeg); err != nil {
				return
			}
			if _, err := io.WriteString(w, "\r\n"); err != nil {
				return
			}
			flusher.Flush()
		}
	}
}

// handleH264 hands the host's H.264 to a window that decodes it with WebCodecs.
// It is behind the same session cookie as the rest of the interface.
func (s *server) handleH264(w http.ResponseWriter, r *http.Request) {
	if !s.authorized(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	flusher.Flush()

	sub := s.hub.subscribeVideo()
	defer s.hub.unsubscribeVideo(sub)
	_ = s.engine.RequestKeyframe()
	for {
		select {
		case <-r.Context().Done():
			return
		case unit := <-sub.ch:
			if _, err := w.Write(unit); err != nil {
				return
			}
			flusher.Flush()
		}
	}
}

// ---- Input command conversion ----

type inputRequest struct {
	Type      string   `json:"type"`
	X         *float64 `json:"x,omitempty"`
	Y         *float64 `json:"y,omitempty"`
	DisplayID string   `json:"displayID,omitempty"`
	Button    string   `json:"button,omitempty"`
	Action    string   `json:"action,omitempty"`
	DX        float64  `json:"dx,omitempty"`
	DY        float64  `json:"dy,omitempty"`
	Precise   *bool    `json:"precise,omitempty"`
	KeyCode   *int     `json:"keyCode,omitempty"`
	Modifiers int      `json:"modifiers,omitempty"`
	Text      string   `json:"text,omitempty"`
}

func finite(v float64) bool {
	return !math.IsNaN(v) && !math.IsInf(v, 0) && math.Abs(v) < 1e7
}

func validDisplayID(id string) bool {
	if id == "" || len(id) > 128 {
		return false
	}
	return !strings.ContainsAny(id, "\r\n\t\x00")
}

// buildInputCommand translates the browser's simple event objects into the
// Swift Codable enum shape the host expects, e.g.
// {"pointerMove":{"_0":{"location":{"x":..,"y":..},"displayID":"..","isAbsolute":true}}}.
func buildInputCommand(req inputRequest) (fields, error) {
	switch req.Type {
	case "move":
		if req.X == nil || req.Y == nil || !finite(*req.X) || !finite(*req.Y) || !validDisplayID(req.DisplayID) {
			return nil, errors.New("invalid pointer move")
		}
		return fields{"pointerMove": fields{"_0": fields{
			"location":  fields{"x": *req.X, "y": *req.Y},
			"displayID": req.DisplayID, "isAbsolute": true,
		}}}, nil
	case "button":
		switch req.Button {
		case "left", "right", "middle":
		default:
			return nil, errors.New("invalid mouse button")
		}
		switch req.Action {
		case "down", "up", "click", "doubleClick":
		default:
			return nil, errors.New("invalid button action")
		}
		body := fields{"button": req.Button, "action": req.Action}
		if req.X != nil && req.Y != nil && finite(*req.X) && finite(*req.Y) && validDisplayID(req.DisplayID) {
			body["location"] = fields{"x": *req.X, "y": *req.Y}
			body["displayID"] = req.DisplayID
		} else if req.Action != "up" {
			// Presses need a location so the host doesn't click wherever its
			// cursor happened to be; releases may go without one.
			return nil, errors.New("button press needs a location")
		}
		return fields{"pointerButton": fields{"_0": body}}, nil
	case "scroll":
		if !finite(req.DX) || !finite(req.DY) {
			return nil, errors.New("invalid scroll")
		}
		precise := true
		if req.Precise != nil {
			precise = *req.Precise
		}
		return fields{"scroll": fields{"_0": fields{
			"deltaX": req.DX, "deltaY": req.DY, "isPrecise": precise,
		}}}, nil
	case "key":
		if req.KeyCode == nil || *req.KeyCode < 0 || *req.KeyCode > 127 {
			return nil, errors.New("invalid key code")
		}
		if req.Action != "down" && req.Action != "up" {
			return nil, errors.New("invalid key action")
		}
		modifiers := req.Modifiers
		if modifiers < 0 || modifiers > 31 {
			return nil, errors.New("invalid modifiers")
		}
		return fields{"key": fields{"_0": fields{
			"keyCode": *req.KeyCode, "action": req.Action, "modifiers": modifiers,
		}}}, nil
	case "text":
		if len(req.Text) == 0 || len(req.Text) > 4096 {
			return nil, errors.New("invalid text")
		}
		return fields{"text": fields{"_0": fields{"text": req.Text}}}, nil
	}
	return nil, errors.New("unknown input type")
}

var _ = time.Now
