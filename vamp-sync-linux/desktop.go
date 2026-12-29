package main

import (
	"errors"
	"math"
)

var errFrameUnchanged = errors.New("capture frame unchanged")

// geometry is a capture/input surface in logical and backing pixel units.
// X and Y are the surface origin in the compositor's global logical layout.
// PixelWidth/PixelHeight are zero for X11 (where pixels == logical).
type geometry struct {
	X, Y          int
	Width, Height int
	PixelWidth    int
	PixelHeight   int
	Scale         float64
}

func (g geometry) pixelSize() (int, int) {
	if g.PixelWidth > 0 && g.PixelHeight > 0 {
		return g.PixelWidth, g.PixelHeight
	}
	return g.Width, g.Height
}

func (g geometry) scaleFactor() float64 {
	if g.Scale > 0 {
		return g.Scale
	}
	return 1
}

func logicalDimension(pixels int, scale float64) int {
	if scale <= 0 {
		return pixels
	}
	return max(1, int(math.Round(float64(pixels)/scale)))
}

type displayInfo struct {
	ID       string
	Name     string
	Geometry geometry
	Primary  bool
}

type captureSource struct {
	width, height int
	read          func([]byte) error
	release       func()
}

type desktopBackend interface {
	close()
	unlocked() bool
	inputAvailable() bool
	bounds(window uint32) (geometry, error)
	windows() ([]application, error)
	displays() ([]displayInfo, error)
	windowTitle(window uint32) string
	activate(window uint32)
	requestClose(window uint32) bool
	resize(window uint32, width, height int) bool
	newInput() inputBackend
	openCapture(window uint32, g geometry, showCursor bool) (captureSource, error)
}

type inputBackend interface {
	release()
	inject(window uint32, g geometry, session, display string, body []byte) error
}

// inputState is the session-facing input facade. The concrete implementation
// is XTEST on X11 or virtual pointer/keyboard on Wayland.
type inputState struct {
	d    desktopBackend
	impl inputBackend
}

func (s *inputState) release() {
	if s.impl != nil {
		s.impl.release()
	}
}

func (s *inputState) inject(window uint32, g geometry, session, display string, body []byte) error {
	if s.impl == nil {
		return errX11
	}
	if err := validateInputPayload(body); err != nil {
		return err
	}
	return s.impl.inject(window, g, session, display, body)
}

func openBackend(wayland bool) (desktopBackend, error) {
	if wayland {
		return openWaylandDesktop()
	}
	return openDesktop()
}

func openCaptureBackend(wayland bool) (desktopBackend, error) {
	if wayland {
		return openWaylandCaptureDesktop(), nil
	}
	return openDesktop()
}
