package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"os"
	"os/exec"
	"sync/atomic"
	"testing"
	"time"
)

func TestReadJPEGFrames(t *testing.T) {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("ffmpeg not available")
	}
	// Two JPEGs back to back must split cleanly.
	var stream bytes.Buffer
	for _, color := range []string{"red", "blue"} {
		out, err := exec.Command("ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi",
			"-i", "color=c="+color+":s=64x48:d=0.1", "-frames:v", "1", "-f", "mjpeg", "pipe:1").Output()
		if err != nil {
			t.Fatalf("generate jpeg: %v", err)
		}
		stream.Write(out)
	}
	reader := bufio.NewReader(&stream)
	for i := 0; i < 2; i++ {
		jpeg, err := readJPEG(reader)
		if err != nil {
			t.Fatalf("readJPEG %d: %v", i, err)
		}
		if !bytes.HasPrefix(jpeg, []byte{0xFF, 0xD8}) || !bytes.HasSuffix(jpeg, []byte{0xFF, 0xD9}) {
			t.Fatalf("jpeg %d lacks SOI/EOI markers", i)
		}
	}
}

// parseH264File splits an Annex-B H.264 file into access units shaped like the
// host's VF wire frames (Annex-B params + AVCC sample).
func parseH264File(t *testing.T, data []byte) []videoFrame {
	t.Helper()
	start := []byte{0, 0, 1}
	var units [][]byte
	for {
		i := bytes.Index(data, start)
		if i < 0 {
			break
		}
		data = data[i+3:]
		next := bytes.Index(data, start)
		var unit []byte
		if next < 0 {
			unit, data = data, nil
		} else {
			unit, data = data[:next], data[next:]
		}
		units = append(units, bytes.TrimRight(unit, "\x00"))
	}
	var frames []videoFrame
	var params, sample []byte
	hasVCL := false
	flush := func() {
		if !hasVCL {
			return
		}
		frames = append(frames, videoFrame{
			version: 2, codec: 0, key: bytes.Contains(params, []byte{0x67}),
			width: 640, height: 360, params: append([]byte(nil), params...), sample: append([]byte(nil), sample...),
		})
		params, sample, hasVCL = nil, nil, false
	}
	for _, unit := range units {
		if len(unit) == 0 {
			continue
		}
		switch unit[0] & 31 {
		case 9:
			flush()
		case 7, 8:
			params = append(params, 0, 0, 0, 1)
			params = append(params, unit...)
		case 1, 5:
			hasVCL = true
			sample = binary.BigEndian.AppendUint32(sample, uint32(len(unit)))
			sample = append(sample, unit...)
		}
	}
	flush()
	return frames
}

func TestDecoderProducesJPEGs(t *testing.T) {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("ffmpeg not available")
	}
	clip := "/tmp/vamp-decoder-test.h264"
	if _, err := os.Stat(clip); err != nil {
		cmd := exec.Command("ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
			"-i", "testsrc=size=640x360:rate=24", "-t", "1", "-c:v", "libx264", "-preset", "ultrafast",
			"-tune", "zerolatency", "-x264-params", "aud=1:repeat-headers=1", "-pix_fmt", "yuv420p", "-f", "h264", clip)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("generate clip: %v %s", err, out)
		}
	}
	raw, err := os.ReadFile(clip)
	if err != nil {
		t.Fatal(err)
	}
	frames := parseH264File(t, raw)
	if len(frames) < 20 {
		t.Fatalf("expected ~24 frames, parsed %d", len(frames))
	}
	// Debug aid: VAMP_DECODER_DUMP=1 writes the reconstructed Annex-B feed.
	if os.Getenv("VAMP_DECODER_DUMP") == "1" {
		var dump bytes.Buffer
		for i, f := range frames {
			au, ok := annexBAccessUnit(f)
			if !ok {
				t.Fatalf("frame %d: annexB conversion failed", i)
			}
			dump.Write(au)
		}
		_ = os.WriteFile("/tmp/vamp-decoder-feed.h264", dump.Bytes(), 0o644)
		t.Logf("wrote %d bytes of %d frames", dump.Len(), len(frames))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	got := make(chan decodedFrame, 64)
	var exitErr error
	var firstDecodedNanos atomic.Int64
	var decodedCount atomic.Int64
	done := make(chan struct{})
	feedStart := time.Now()
	decoder, err := newH264Decoder(ctx, "", 3, func(f decodedFrame) {
		if decodedCount.Add(1) == 1 {
			firstDecodedNanos.Store(int64(time.Since(feedStart)))
		}
		select {
		case got <- f:
		default:
		}
	}, func(err error) { exitErr = err; close(done) })
	if err != nil {
		t.Fatal(err)
	}
	defer decoder.close()
	go func() {
		for round := 0; round < 2; round++ {
			for _, frame := range frames {
				decoder.push(frame)
				time.Sleep(41 * time.Millisecond)
			}
		}
	}()
	received := 0
	deadline := time.After(5 * time.Second)
	for received < 24 {
		select {
		case f := <-got:
			if !bytes.HasPrefix(f.jpeg, []byte{0xFF, 0xD8}) || !bytes.HasSuffix(f.jpeg, []byte{0xFF, 0xD9}) {
				t.Fatalf("frame %d is not a JPEG", received)
			}
			if f.width != 640 || f.height != 360 {
				t.Fatalf("frame %d metadata: %dx%d", received, f.width, f.height)
			}
			received++
		case <-done:
			t.Fatalf("decoder exited early: %v (received %d)", exitErr, received)
		case <-deadline:
			t.Fatalf("timed out: received %d frames", received)
		}
	}
	first := time.Duration(firstDecodedNanos.Load())
	t.Logf("first frame decoded after %v; received %d", first, received)
	if first > 700*time.Millisecond {
		t.Fatalf("first decoded frame took too long: %v", first)
	}
}
