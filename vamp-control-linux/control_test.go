package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestTypedAddressOfNewHost(t *testing.T) {
	dir := t.TempDir()
	st, err := loadStore(dir, "test")
	if err != nil {
		t.Skip(err) // needs OpenSSL 3
	}
	e := newEngine(st, newHub(), dir, false)
	defer e.close()
	if state, raw := e.hub.snapshot(); raw == nil || state.App.Version != appVersion {
		t.Fatal("no state before the first event")
	}
	target, err := e.resolveTarget(connectRequest{Address: "192.168.1.20:9471"})
	if err != nil || target.Address != "192.168.1.20" || target.Port != 9471 || target.Quality != e.defaultQuality {
		t.Fatalf("got %+v, %v", target, err)
	}
}

func TestOneCopyPerStateDirectory(t *testing.T) {
	dir := t.TempDir()
	first, err := lockState(dir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := lockState(dir); err == nil {
		t.Fatal("a second copy started")
	}
	first.Close()
	again, err := lockState(dir)
	if err != nil {
		t.Fatal(err)
	}
	again.Close()
}

func TestVideoWaitsForKeyframe(t *testing.T) {
	h := newHub()
	sample := []byte{0, 0, 0, 2, 0x65, 1}
	if native, _ := h.publishVideo(videoFrame{key: true, sample: sample}); native {
		t.Fatal("native without a window")
	}
	sub := h.subscribeVideo()
	if native, _ := h.publishVideo(videoFrame{sample: sample}); !native || len(sub.ch) != 0 {
		t.Fatal("a picture before the first keyframe must be held back")
	}
	h.publishVideo(videoFrame{key: true, sample: sample})
	message := <-sub.ch
	if int(binary.BigEndian.Uint32(message)) != len(message)-5 || message[4] != 1 {
		t.Fatalf("bad framing: % x", message)
	}
	lost := false
	for i := 0; i <= cap(sub.ch); i++ {
		_, l := h.publishVideo(videoFrame{sample: sample})
		lost = lost || l
	}
	if !lost || !sub.waitKey {
		t.Fatal("a slow window must ask for a keyframe")
	}
	frames := h.subscribeFrames()
	if native, _ := h.publishVideo(videoFrame{key: true, sample: sample}); native {
		t.Fatal("ffmpeg must run while an MJPEG window is open")
	}
	h.unsubscribeFrames(frames)
	h.unsubscribeVideo(sub)
}

func TestVideoNeedsSignIn(t *testing.T) {
	s := &server{token: "secret"}
	w := httptest.NewRecorder()
	s.handleH264(w, httptest.NewRequest(http.MethodGet, "/stream.h264", nil))
	if w.Code != http.StatusForbidden {
		t.Fatalf("got %d", w.Code)
	}
}

// Vamp Sync 4.0.11 and newer sign version 2 envelopes that still accept version 1.
func TestEnvelopeVersions(t *testing.T) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		version, minimum int
		ok               bool
	}{{1, 1, true}, {2, 1, true}, {3, 2, true}, {3, 3, false}, {0, 1, false}} {
		message := fields{"minimumProtocolVersion": c.minimum, "envelope": fields{
			"id": uuid(), "protocolVersion": c.version, "sentAt": wireTime(), "sessionID": uuid(),
			"sender": peer{ID: uuid(), Role: "host"}, "event": fields{},
		}}
		raw, _ := json.Marshal(message)
		unsigned, err := unsignedMessage(raw)
		if err != nil {
			t.Fatal(err)
		}
		message["signature"], _ = ecdsa.SignASN1(rand.Reader, key, digest(unsigned))
		message["senderPublicKey"] = publicKeyBytes(key)
		raw, _ = json.Marshal(message)
		if _, _, err := verifySignal(raw, peer{}); (err == nil) != c.ok {
			t.Errorf("version %d minimum %d: %v", c.version, c.minimum, err)
		}
	}
}
