package main

/*
#cgo pkg-config: wayland-client xkbcommon
#include "wayland_backend.h"
#include <stdlib.h>
*/
import "C"

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"
	"unsafe"
)

var errWayland = errors.New("Wayland operation failed")

/* ------------------------------------------------------------------------- */
/* Local session lock state                                                  */

type waylandLockState struct {
	once     sync.Once
	unlocked atomic.Bool
}

var waylandLock waylandLockState

func queryWaylandUnlocked() bool {
	loginctl, err := exec.LookPath("loginctl")
	if err != nil {
		return false
	}
	id := os.Getenv("XDG_SESSION_ID")
	if id == "" {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 900*time.Millisecond)
	defer cancel()
	output, err := exec.CommandContext(ctx, loginctl, "show-session", id,
		"-p", "Active", "-p", "LockedHint", "-p", "Remote", "-p", "Type", "-p", "User").Output()
	if err != nil {
		return false
	}
	props := map[string]string{}
	for _, line := range strings.Split(string(output), "\n") {
		key, value, ok := strings.Cut(line, "=")
		if ok {
			props[key] = value
		}
	}
	return props["Active"] == "yes" && props["LockedHint"] == "no" && props["Remote"] == "no" &&
		props["Type"] == "wayland" && props["User"] == strconv.Itoa(os.Getuid())
}

func waylandSessionUnlocked() bool {
	waylandLock.once.Do(func() {
		waylandLock.unlocked.Store(queryWaylandUnlocked())
		go func() {
			ticker := time.NewTicker(400 * time.Millisecond)
			defer ticker.Stop()
			for range ticker.C {
				waylandLock.unlocked.Store(queryWaylandUnlocked())
			}
		}()
	})
	return waylandLock.unlocked.Load()
}

/* ------------------------------------------------------------------------- */
/* Hyprland IPC and window inventory                                         */

func hyprSocketPath() string {
	signature := os.Getenv("HYPRLAND_INSTANCE_SIGNATURE")
	if signature == "" {
		return ""
	}
	candidates := []string{}
	if runtimeDir := os.Getenv("XDG_RUNTIME_DIR"); runtimeDir != "" {
		candidates = append(candidates, filepath.Join(runtimeDir, "hypr", signature, ".socket.sock"))
	}
	candidates = append(candidates, filepath.Join("/tmp/hypr", signature, ".socket.sock"))
	for _, candidate := range candidates {
		if info, err := os.Stat(candidate); err == nil && info.Mode()&os.ModeSocket != 0 {
			return candidate
		}
	}
	return ""
}

func hyprRequest(command string) ([]byte, error) {
	path := hyprSocketPath()
	if path == "" {
		return nil, errors.New("Hyprland IPC socket is unavailable")
	}
	conn, err := net.DialTimeout("unix", path, 2*time.Second)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(2 * time.Second))
	if _, err := conn.Write([]byte(command)); err != nil {
		return nil, err
	}
	if closer, ok := conn.(interface{ CloseWrite() error }); ok {
		_ = closer.CloseWrite()
	}
	data, err := io.ReadAll(io.LimitReader(conn, 8<<20))
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, err
	}
	return data, nil
}

func hyprJSON(command string, destination any) error {
	data, err := hyprRequest("j/" + command)
	if err != nil {
		return err
	}
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || string(trimmed) == "{}" {
		return errors.New("Hyprland returned no data")
	}
	return json.Unmarshal(trimmed, destination)
}

func hyprDispatch(expression string) error {
	data, err := hyprRequest("dispatch " + expression)
	if err != nil {
		return err
	}
	reply := strings.TrimSpace(string(data))
	if reply != "ok" {
		if reply == "" {
			return errors.New("Hyprland did not acknowledge the command")
		}
		return errors.New(reply)
	}
	return nil
}

type hyprMonitor struct {
	ID        int     `json:"id"`
	Name      string  `json:"name"`
	Width     int     `json:"width"`
	Height    int     `json:"height"`
	Scale     float64 `json:"scale"`
	Transform int     `json:"transform"`
	X         int     `json:"x"`
	Y         int     `json:"y"`
	Focused   bool    `json:"focused"`
}

func (m hyprMonitor) bufferSize() (int, int) {
	width, height := m.Width, m.Height
	if m.Transform == 1 || m.Transform == 3 {
		width, height = height, width
	}
	return max(1, width), max(1, height)
}

func (m hyprMonitor) logicalSize() (int, int) {
	scale := m.Scale
	if scale <= 0 {
		scale = 1
	}
	width, height := m.bufferSize()
	return max(1, int(math.Round(float64(width)/scale))),
		max(1, int(math.Round(float64(height)/scale)))
}

func (m hyprMonitor) geometry() geometry {
	logicalW, logicalH := m.logicalSize()
	pixelW, pixelH := m.bufferSize()
	scale := m.Scale
	if scale <= 0 {
		scale = 1
	}
	return geometry{
		X: m.X, Y: m.Y, Width: logicalW, Height: logicalH,
		PixelWidth: pixelW, PixelHeight: pixelH, Scale: scale,
	}
}

func (d *waylandDesktop) displays() ([]displayInfo, error) {
	monitors, err := hyprMonitors()
	if err != nil {
		return nil, err
	}
	list := make([]displayInfo, 0, len(monitors))
	primarySet := false
	for index, monitor := range monitors {
		id := monitor.Name
		if id == "" {
			id = fmt.Sprintf("monitor-%d", monitor.ID)
		}
		info := displayInfo{ID: id, Name: id, Geometry: monitor.geometry()}
		if monitor.X == 0 && monitor.Y == 0 && !primarySet {
			info.Primary = true
			primarySet = true
		}
		list = append(list, info)
		_ = index
	}
	if !primarySet && len(list) > 0 {
		list[0].Primary = true
	}
	return list, nil
}

type hyprClient struct {
	Address      string     `json:"address"`
	Mapped       bool       `json:"mapped"`
	Hidden       bool       `json:"hidden"`
	Visible      bool       `json:"visible"`
	At           [2]float64 `json:"at"`
	Size         [2]float64 `json:"size"`
	Monitor      int        `json:"monitor"`
	Class        string     `json:"class"`
	InitialClass string     `json:"initialClass"`
	Title        string     `json:"title"`
	StableID     string     `json:"stableId"`
	XWayland     bool       `json:"xwayland"`
	PID          int        `json:"pid"`
}

func parseStableID(stable string) (uint32, bool) {
	stable = strings.TrimPrefix(stable, "0x")
	value, err := strconv.ParseUint(stable, 16, 32)
	if err != nil || value == 0 {
		return 0, false
	}
	return uint32(value), true
}

func stableHex(window uint32) string {
	return fmt.Sprintf("%x", window)
}

func hyprMonitors() ([]hyprMonitor, error) {
	var monitors []hyprMonitor
	if err := hyprJSON("monitors", &monitors); err != nil {
		return nil, err
	}
	if len(monitors) == 0 {
		return nil, errors.New("Hyprland reported no active monitors")
	}
	return monitors, nil
}

func hyprClients() ([]hyprClient, error) {
	var clients []hyprClient
	if err := hyprJSON("clients", &clients); err != nil {
		return nil, err
	}
	return clients, nil
}

func selectMonitor(monitors []hyprMonitor) hyprMonitor {
	for _, monitor := range monitors {
		if monitor.Focused {
			return monitor
		}
	}
	for _, monitor := range monitors {
		if monitor.Width > 0 && monitor.Height > 0 {
			return monitor
		}
	}
	return monitors[0]
}

func monitorByID(monitors []hyprMonitor, id int) hyprMonitor {
	for _, monitor := range monitors {
		if monitor.ID == id {
			return monitor
		}
	}
	if id >= 0 && id < len(monitors) {
		return monitors[id]
	}
	return selectMonitor(monitors)
}

func clientWindowID(client hyprClient) (uint32, bool) {
	return parseStableID(client.StableID)
}

func findHyprClient(clients []hyprClient, window uint32) (hyprClient, bool) {
	for _, client := range clients {
		if id, ok := clientWindowID(client); ok && id == window {
			return client, true
		}
	}
	return hyprClient{}, false
}

func clientDisplayClass(client hyprClient) string {
	if client.Class != "" {
		return client.Class
	}
	return client.InitialClass
}

func clientTitle(client hyprClient) string {
	title := strings.TrimSpace(client.Title)
	if title != "" {
		return title
	}
	if class := clientDisplayClass(client); class != "" {
		return class
	}
	return "App window"
}

/* ------------------------------------------------------------------------- */
/* Wayland desktop backend                                                   */

type waylandDesktop struct {
	input *C.vamp_wl_input
}

func openWaylandDesktop() (desktopBackend, error) {
	if hyprSocketPath() == "" {
		return nil, errors.New("the Wayland host currently requires a Hyprland session")
	}
	input := C.vamp_wl_input_open()
	if input == nil {
		return nil, errors.New("Hyprland virtual pointer/keyboard protocols or the Wayland display are unavailable")
	}
	return &waylandDesktop{input: input}, nil
}

func openWaylandCaptureDesktop() desktopBackend {
	return &waylandDesktop{}
}

func (d *waylandDesktop) close() {
	if d.input != nil {
		C.vamp_wl_input_close(d.input)
		d.input = nil
	}
}

func (d *waylandDesktop) unlocked() bool { return waylandSessionUnlocked() }

func (d *waylandDesktop) inputAvailable() bool { return d.input != nil }

func (d *waylandDesktop) bounds(window uint32) (geometry, error) {
	monitors, err := hyprMonitors()
	if err != nil {
		return geometry{}, err
	}
	if window == 0 {
		return selectMonitor(monitors).geometry(), nil
	}
	clients, err := hyprClients()
	if err != nil {
		return geometry{}, err
	}
	client, ok := findHyprClient(clients, window)
	if !ok || !client.Mapped {
		return geometry{}, errWayland
	}
	monitor := monitorByID(monitors, client.Monitor)
	scale := monitor.Scale
	if scale <= 0 {
		scale = 1
	}
	width := max(2, int(math.Round(client.Size[0])))
	height := max(2, int(math.Round(client.Size[1])))
	return geometry{
		X: int(math.Round(client.At[0])), Y: int(math.Round(client.At[1])),
		Width: width, Height: height,
		PixelWidth:  max(2, int(math.Round(client.Size[0]*scale))),
		PixelHeight: max(2, int(math.Round(client.Size[1]*scale))),
		Scale:       scale,
	}, nil
}

func (d *waylandDesktop) windows() ([]application, error) {
	clients, err := hyprClients()
	if err != nil {
		return nil, err
	}
	var activeAddress string
	var active hyprClient
	if err := hyprJSON("activewindow", &active); err == nil {
		activeAddress = active.Address
	}
	list := make([]application, 0, len(clients))
	for _, client := range clients {
		if !client.Mapped || client.Hidden {
			continue
		}
		id, ok := clientWindowID(client)
		if !ok {
			continue
		}
		key := strconv.FormatUint(uint64(id), 10)
		title := clientTitle(client)
		list = append(list, application{
			Bundle: "hypr-" + key, Name: title, Running: true,
			Active:  client.Address != "" && client.Address == activeAddress,
			Windows: []string{key}, Titles: map[string]string{key: title},
			class: clientDisplayClass(client),
		})
	}
	return list, nil
}

func (d *waylandDesktop) windowTitle(window uint32) string {
	clients, err := hyprClients()
	if err != nil {
		return ""
	}
	client, ok := findHyprClient(clients, window)
	if !ok {
		return ""
	}
	return clientTitle(client)
}

func (d *waylandDesktop) activate(window uint32) {
	if window == 0 {
		return
	}
	clients, err := hyprClients()
	if err != nil {
		return
	}
	client, ok := findHyprClient(clients, window)
	if !ok || client.Address == "" {
		return
	}
	_ = hyprDispatch(fmt.Sprintf(`hl.dsp.focus({ window = "address:%s" })`, client.Address))
	_ = hyprDispatch(fmt.Sprintf(`hl.dsp.window.alter_zorder({ mode = "top", window = "address:%s" })`, client.Address))
}

func (d *waylandDesktop) requestClose(window uint32) bool {
	clients, err := hyprClients()
	if err != nil {
		return false
	}
	client, ok := findHyprClient(clients, window)
	if !ok || client.Address == "" {
		return false
	}
	return hyprDispatch(fmt.Sprintf(`hl.dsp.window.close({ window = "address:%s" })`, client.Address)) == nil
}

func (d *waylandDesktop) resize(window uint32, width, height int) bool {
	if window == 0 || width < 1 || height < 1 {
		return false
	}
	clients, err := hyprClients()
	if err != nil {
		return false
	}
	client, ok := findHyprClient(clients, window)
	if !ok || client.Address == "" {
		return false
	}
	return hyprDispatch(fmt.Sprintf(`hl.dsp.window.resize({ window = "address:%s", x = %d, y = %d })`,
		client.Address, width, height)) == nil
}

func (d *waylandDesktop) activeWindowID() (uint32, bool) {
	var active hyprClient
	if err := hyprJSON("activewindow", &active); err != nil || active.StableID == "" {
		return 0, false
	}
	id, ok := clientWindowID(active)
	return id, ok
}

func (d *waylandDesktop) cursorPosition() (float64, float64, bool) {
	var position struct {
		X int `json:"x"`
		Y int `json:"y"`
	}
	if err := hyprJSON("cursorpos", &position); err != nil {
		return 0, 0, false
	}
	return float64(position.X), float64(position.Y), true
}

func (d *waylandDesktop) layoutExtents() (float64, float64) {
	monitors, err := hyprMonitors()
	if err != nil || len(monitors) == 0 {
		return 1440, 960
	}
	maxX, maxY := 0, 0
	for _, monitor := range monitors {
		logicalW, logicalH := monitor.logicalSize()
		if right := monitor.X + logicalW; right > maxX {
			maxX = right
		}
		if bottom := monitor.Y + logicalH; bottom > maxY {
			maxY = bottom
		}
	}
	if maxX <= 0 || maxY <= 0 {
		return 1440, 960
	}
	return float64(maxX), float64(maxY)
}

func (d *waylandDesktop) newInput() inputBackend {
	return &waylandInput{
		d: d, keys: map[uint16][]int{}, keyRefs: map[int]int{},
		buttons: map[uint32]bool{}, modRefs: map[int]int{},
	}
}

func monitorOutputName(g geometry) (string, error) {
	monitors, err := hyprMonitors()
	if err != nil {
		return "", err
	}
	for _, monitor := range monitors {
		geo := monitor.geometry()
		if geo.X == g.X && geo.Y == g.Y && geo.Width == g.Width && geo.Height == g.Height {
			return monitor.Name, nil
		}
	}
	return selectMonitor(monitors).Name, nil
}

func (d *waylandDesktop) openCapture(window uint32, g geometry, showCursor bool) (captureSource, error) {
	var outputName, toplevelID string
	if window == 0 {
		name, err := monitorOutputName(g)
		if err != nil {
			return captureSource{}, errWayland
		}
		outputName = name
	} else {
		clients, err := hyprClients()
		if err != nil {
			return captureSource{}, errWayland
		}
		client, ok := findHyprClient(clients, window)
		if !ok || !client.Mapped || client.StableID == "" {
			return captureSource{}, errWayland
		}
		toplevelID = client.StableID
		if _, ok := parseStableID(toplevelID); !ok {
			return captureSource{}, errWayland
		}
	}
	var cOutput, cToplevel *C.char
	if outputName != "" {
		cOutput = C.CString(outputName)
		defer C.free(unsafe.Pointer(cOutput))
	}
	if toplevelID != "" {
		cToplevel = C.CString(toplevelID)
		defer C.free(unsafe.Pointer(cToplevel))
	}
	var errBuf [256]C.char
	ctx := C.vamp_wl_capture_open(cOutput, cToplevel, cBoolInt(showCursor), &errBuf[0], C.size_t(len(errBuf)))
	if ctx == nil {
		message := C.GoString(&errBuf[0])
		if message == "" {
			message = "Wayland capture could not start"
		}
		return captureSource{}, errors.New(message)
	}
	width, height := int(C.vamp_wl_capture_width(ctx)), int(C.vamp_wl_capture_height(ctx))
	if width <= 0 || height <= 0 {
		C.vamp_wl_capture_close(ctx)
		return captureSource{}, errWayland
	}
	release := func() { C.vamp_wl_capture_close(ctx) }
	read := func(buffer []byte) error {
		if len(buffer) < width*height*4 {
			return errWayland
		}
		switch int(C.vamp_wl_capture_frame(ctx, unsafe.Pointer(&buffer[0]), C.size_t(len(buffer)), 100)) {
		case 1:
			return nil
		case 2, 3:
			return errFrameUnchanged
		default:
			return errWayland
		}
	}
	return captureSource{width: width, height: height, read: read, release: release}, nil
}

func cBoolInt(value bool) C.int {
	if value {
		return 1
	}
	return 0
}

/* ------------------------------------------------------------------------- */
/* Wayland virtual input                                                     */

type waylandKey struct {
	code uint16
	mod  int // 1 shift, 2 ctrl, 4 alt
}

// macOS ANSI virtual key codes mapped to Linux evdev key codes. Command and
// Control both map to Ctrl, matching the X11 backend so copy/paste shortcuts
// behave consistently for iPhone/iPad users.
var waylandKeys = map[uint16]waylandKey{
	0: {30, 0}, 1: {31, 0}, 2: {32, 0}, 3: {33, 0}, 4: {35, 0}, 5: {34, 0},
	6: {44, 0}, 7: {45, 0}, 8: {46, 0}, 9: {47, 0}, 10: {86, 0}, 11: {48, 0},
	12: {16, 0}, 13: {17, 0}, 14: {18, 0}, 15: {19, 0}, 16: {21, 0}, 17: {20, 0},
	18: {2, 0}, 19: {3, 0}, 20: {4, 0}, 21: {5, 0}, 22: {7, 0}, 23: {6, 0},
	24: {13, 0}, 25: {10, 0}, 26: {8, 0}, 27: {12, 0}, 28: {9, 0}, 29: {11, 0},
	30: {27, 0}, 31: {24, 0}, 32: {22, 0}, 33: {26, 0}, 34: {23, 0}, 35: {25, 0},
	36: {28, 0}, 37: {38, 0}, 38: {36, 0}, 39: {40, 0}, 40: {37, 0}, 41: {39, 0},
	42: {43, 0}, 43: {51, 0}, 44: {53, 0}, 45: {49, 0}, 46: {50, 0}, 47: {52, 0},
	48: {15, 0}, 49: {57, 0}, 50: {41, 0}, 51: {14, 0}, 52: {96, 0}, 53: {1, 0},
	54: {97, 2}, 55: {29, 2}, 56: {42, 1}, 57: {58, 0}, 58: {56, 4}, 59: {29, 2},
	60: {54, 1}, 61: {100, 4}, 62: {97, 2}, 64: {188, 0}, 65: {83, 0}, 67: {55, 0},
	69: {78, 0}, 71: {69, 0}, 75: {98, 0}, 76: {96, 0}, 78: {74, 0}, 79: {189, 0},
	80: {190, 0}, 81: {117, 0}, 82: {82, 0}, 83: {79, 0}, 84: {80, 0}, 85: {81, 0},
	86: {75, 0}, 87: {76, 0}, 88: {77, 0}, 89: {71, 0}, 91: {72, 0}, 92: {73, 0},
	93: {186, 0}, 94: {183, 0}, 95: {184, 0}, 96: {63, 0}, 97: {64, 0}, 98: {65, 0},
	99: {61, 0}, 100: {66, 0}, 101: {67, 0}, 103: {87, 0}, 105: {183, 0},
	106: {186, 0}, 107: {184, 0}, 109: {68, 0}, 111: {88, 0}, 113: {185, 0},
	115: {102, 0}, 116: {104, 0}, 117: {111, 0}, 118: {62, 0}, 119: {107, 0},
	120: {60, 0}, 121: {109, 0}, 122: {59, 0}, 123: {105, 0}, 124: {106, 0},
	125: {108, 0}, 126: {103, 0},
}

func keyModifier(code int) int {
	switch code {
	case 42, 54:
		return 1
	case 29, 97:
		return 2
	case 56, 100:
		return 4
	}
	return 0
}

type waylandInput struct {
	d       *waylandDesktop
	keys    map[uint16][]int
	keyRefs map[int]int
	buttons map[uint32]bool
	modRefs map[int]int
}

func (s *waylandInput) ensure() error {
	if s.d == nil || s.d.input == nil {
		return errWayland
	}
	return nil
}

func (s *waylandInput) updateModifiers() {
	if s.ensure() != nil {
		return
	}
	C.vamp_wl_input_modifiers(s.d.input, cBoolInt(s.modRefs[1] > 0), cBoolInt(s.modRefs[2] > 0), cBoolInt(s.modRefs[4] > 0))
}

func (s *waylandInput) release() {
	if s.ensure() != nil {
		return
	}
	for code := range s.keyRefs {
		C.vamp_wl_input_key(s.d.input, C.uint32_t(code), 0)
	}
	for button := range s.buttons {
		C.vamp_wl_input_pointer_button(s.d.input, C.uint32_t(button), 0)
	}
	C.vamp_wl_input_modifiers(s.d.input, 0, 0, 0)
	clear(s.keys)
	clear(s.keyRefs)
	clear(s.buttons)
	clear(s.modRefs)
}

func (s *waylandInput) pressCode(code int) error {
	if code <= 0 {
		return invalidWire
	}
	if s.keyRefs[code] == 0 {
		if C.vamp_wl_input_key(s.d.input, C.uint32_t(code), 1) != 0 {
			return errWayland
		}
	}
	s.keyRefs[code]++
	if bit := keyModifier(code); bit != 0 {
		s.modRefs[bit]++
		if s.modRefs[bit] == 1 {
			s.updateModifiers()
		}
	}
	return nil
}

func (s *waylandInput) releaseCodes(codes []int) {
	for index := len(codes) - 1; index >= 0; index-- {
		code := codes[index]
		s.keyRefs[code]--
		if s.keyRefs[code] <= 0 {
			delete(s.keyRefs, code)
			C.vamp_wl_input_key(s.d.input, C.uint32_t(code), 0)
			if bit := keyModifier(code); bit != 0 {
				s.modRefs[bit]--
				if s.modRefs[bit] <= 0 {
					delete(s.modRefs, bit)
					s.updateModifiers()
				}
			}
		}
	}
}

func (s *waylandInput) pressCodes(codes []int) ([]int, error) {
	pressed := make([]int, 0, len(codes))
	for _, code := range codes {
		if err := s.pressCode(code); err != nil {
			s.releaseCodes(pressed)
			return nil, err
		}
		pressed = append(pressed, code)
	}
	return pressed, nil
}

func (s *waylandInput) verifyTarget(window uint32) error {
	if window == 0 {
		return nil
	}
	active, ok := s.d.activeWindowID()
	if !ok || active != window {
		return errWayland
	}
	return nil
}

func (s *waylandInput) move(window uint32, g geometry, p point, absolute bool) error {
	if math.IsNaN(p.X) || math.IsNaN(p.Y) || math.IsInf(p.X, 0) || math.IsInf(p.Y, 0) {
		return invalidWire
	}
	if window != 0 {
		if err := s.verifyTarget(window); err != nil {
			return err
		}
		if live, err := s.d.bounds(window); err == nil {
			g = live
		}
	}
	if absolute {
		if p.X < 0 || p.Y < 0 || p.X >= float64(g.Width) || p.Y >= float64(g.Height) {
			return errWayland
		}
		extentW, extentH := s.d.layoutExtents()
		globalX, globalY := float64(g.X)+p.X, float64(g.Y)+p.Y
		if C.vamp_wl_input_pointer_abs(s.d.input, C.double(globalX), C.double(globalY),
			C.double(extentW), C.double(extentH)) != 0 {
			return errWayland
		}
		return nil
	}
	if math.Abs(p.X) > maxRelativeDelta || math.Abs(p.Y) > maxRelativeDelta {
		return errWayland
	}
	if window != 0 {
		// Keep relative motion inside the streamed window so it cannot hover
		// or interact with another app when the window is partially covered.
		if currentX, currentY, ok := s.d.cursorPosition(); ok {
			extentW, extentH := s.d.layoutExtents()
			targetX := math.Min(math.Max(currentX+p.X, float64(g.X)), float64(g.X+max(1, g.Width-1)))
			targetY := math.Min(math.Max(currentY+p.Y, float64(g.Y)), float64(g.Y+max(1, g.Height-1)))
			if C.vamp_wl_input_pointer_abs(s.d.input, C.double(targetX), C.double(targetY),
				C.double(extentW), C.double(extentH)) != 0 {
				return errWayland
			}
			return nil
		}
	}
	if C.vamp_wl_input_pointer_rel(s.d.input, C.double(p.X), C.double(p.Y)) != 0 {
		return errWayland
	}
	return nil
}

func (s *waylandInput) displayGeometry(displayID string) (geometry, bool) {
	monitors, err := hyprMonitors()
	if err != nil {
		return geometry{}, false
	}
	for _, monitor := range monitors {
		if monitor.Name == displayID {
			return monitor.geometry(), true
		}
	}
	return geometry{}, false
}

func (s *waylandInput) inject(window uint32, g geometry, session, display string, body []byte) error {
	if s.ensure() != nil {
		return errWayland
	}
	// Desktop sessions address displays by monitor name; window sessions use the
	// window id as the synthetic display id.
	if window != 0 {
		if live, err := s.d.bounds(window); err == nil {
			g = live
		}
	}
	targetGeometry := func(displayID string) (geometry, error) {
		if displayID == "" {
			return g, nil
		}
		if window == 0 {
			if geo, ok := s.displayGeometry(displayID); ok {
				return geo, nil
			}
			// Match macOS Sync: if a client still addresses a stale/unknown
			// display ID (for example the signaling-fallback "1"), fall back to
			// the currently selected display instead of dropping every click.
			return g, nil
		}
		if displayID != display {
			return geometry{}, invalidWire
		}
		return g, nil
	}
	var request struct {
		SessionID string
		Command   map[string]map[string]json.RawMessage
	}
	if json.Unmarshal(body, &request) != nil || !sameID(request.SessionID, session) || len(request.Command) != 1 {
		return invalidWire
	}
	for kind, wrapped := range request.Command {
		if len(wrapped) != 1 {
			return invalidWire
		}
		raw := wrapped["_0"]
		switch kind {
		case "pointerMove", "pointerButton":
			var p struct {
				Location       *point
				DisplayID      string
				IsAbsolute     *bool
				Button, Action string
			}
			if json.Unmarshal(raw, &p) != nil {
				return invalidWire
			}
			geo, err := targetGeometry(p.DisplayID)
			if err != nil {
				return err
			}
			if kind == "pointerMove" {
				if p.Location == nil || p.IsAbsolute == nil || (window == 0 && p.DisplayID == "") || (window != 0 && p.DisplayID != display) {
					return invalidWire
				}
				return s.move(window, geo, *p.Location, *p.IsAbsolute)
			}
			if window != 0 && p.DisplayID != "" && p.DisplayID != display {
				return invalidWire
			}
			button := map[string]uint32{"left": 0x110, "right": 0x111, "middle": 0x112}[p.Button]
			if button == 0 {
				return invalidWire
			}
			if p.Action == "up" {
				if s.buttons[button] {
					C.vamp_wl_input_pointer_button(s.d.input, C.uint32_t(button), 0)
					delete(s.buttons, button)
				}
				return nil
			}
			if p.Location != nil {
				if err := s.move(window, geo, *p.Location, true); err != nil {
					return err
				}
			}
			if err := s.verifyTarget(window); err != nil {
				return err
			}
			switch p.Action {
			case "down":
				if C.vamp_wl_input_pointer_button(s.d.input, C.uint32_t(button), 1) != 0 {
					return errWayland
				}
				s.buttons[button] = true
			case "click", "doubleClick":
				count := 1
				if p.Action == "doubleClick" {
					count = 2
				}
				for range count {
					if err := s.verifyTarget(window); err != nil {
						return err
					}
					if C.vamp_wl_input_pointer_button(s.d.input, C.uint32_t(button), 1) != 0 {
						return errWayland
					}
					// Keep press and release in distinct timestamped frames; some
					// clients/compositors otherwise collapse a zero-duration click.
					time.Sleep(12 * time.Millisecond)
					C.vamp_wl_input_pointer_button(s.d.input, C.uint32_t(button), 0)
					time.Sleep(8 * time.Millisecond)
				}
			default:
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
				math.Abs(delta.DeltaX) > 10000 || math.Abs(delta.DeltaY) > 10000 {
				return invalidWire
			}
			if err := s.verifyTarget(window); err != nil {
				return err
			}
			if C.vamp_wl_input_pointer_scroll(s.d.input, C.double(delta.DeltaX), C.double(delta.DeltaY),
				cBoolInt(delta.IsPrecise)) != 0 {
				return errWayland
			}
		case "key":
			var k struct {
				KeyCode   *uint16
				Action    string
				Modifiers uint8
			}
			if json.Unmarshal(raw, &k) != nil || k.KeyCode == nil || k.Modifiers > 31 {
				return invalidWire
			}
			code := *k.KeyCode
			if k.Action == "up" {
				s.releaseCodes(s.keys[code])
				delete(s.keys, code)
				return nil
			}
			mapped, ok := waylandKeys[code]
			if k.Action != "down" || !ok {
				return invalidWire
			}
			if _, held := s.keys[code]; held {
				return nil
			}
			if err := s.verifyTarget(window); err != nil {
				return err
			}
			var codes []int
			if k.Modifiers&9 != 0 {
				codes = append(codes, 29)
			}
			if k.Modifiers&2 != 0 {
				codes = append(codes, 42)
			}
			if k.Modifiers&4 != 0 {
				codes = append(codes, 56)
			}
			codes = append(codes, int(mapped.code))
			pressed, err := s.pressCodes(codes)
			if err != nil {
				return err
			}
			s.keys[code] = pressed
		case "text":
			var message struct{ Text string }
			if json.Unmarshal(raw, &message) != nil || message.Text == "" || !utf8.ValidString(message.Text) ||
				utf8.RuneCountInString(message.Text) > 2000 || len(message.Text) > 16384 {
				return invalidWire
			}
			for _, r := range message.Text {
				if (r < 32 && r != '\n' && r != '\t' && r != '\r') || r == 127 {
					return invalidWire
				}
			}
			if err := s.verifyTarget(window); err != nil {
				return err
			}
			text := C.CString(message.Text)
			defer C.free(unsafe.Pointer(text))
			if C.vamp_wl_input_text(s.d.input, text, C.int(len(message.Text))) != 0 {
				return errWayland
			}
		default:
			return invalidWire
		}
	}
	return nil
}
