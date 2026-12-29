package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"log"
	"os/exec"
	"strconv"
	"sync"
	"time"
)

// frameMeta mirrors the video header of one access unit so decoded JPEGs can
// be labelled even though ffmpeg's output carries no Vamp metadata.
type frameMeta struct {
	displayID byte
	sequence  uint64
	pts       float64
	width     int
	height    int
	key       bool
	size      int
	at        time.Time
}

type decodedFrame struct {
	displayID byte
	sequence  uint64
	pts       float64
	width     int
	height    int
	key       bool
	size      int    // bytes received from the host
	jpeg      []byte // empty when the window decodes the H.264 itself
	at        time.Time
}

// h264Decoder converts host H.264 access units (AVCC NALs inside the VF wire
// format) into a sequence of JPEG frames using an ffmpeg subprocess. JPEG is
// what the browser front end renders, so the Go side stays pure stdlib and
// the remote machine's decode cost is a single ffmpeg process.
type h264Decoder struct {
	ctx     context.Context
	cancel  context.CancelFunc
	ffmpeg  string
	quality int

	mu       sync.Mutex
	cmd      *exec.Cmd
	stdin    io.WriteCloser
	feed     chan videoFrame
	meta     []frameMeta
	closed   bool
	deliver  func(decodedFrame)
	onExit   func(error)
	exitOnce sync.Once
}

func findFFmpeg() (string, error) {
	seen := map[string]bool{}
	for _, candidate := range []string{"ffmpeg", "/usr/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/homebrew/bin/ffmpeg"} {
		if seen[candidate] {
			continue
		}
		seen[candidate] = true
		path, err := exec.LookPath(candidate)
		if err != nil {
			continue
		}
		if out, verErr := exec.Command(path, "-version").Output(); verErr == nil && bytes.Contains(out, []byte("ffmpeg version")) {
			return path, nil
		}
	}
	return "", errors.New("ffmpeg not found (install ffmpeg to decode the remote screen)")
}

func newH264Decoder(parent context.Context, ffmpeg string, quality int, deliver func(decodedFrame), onExit func(error)) (*h264Decoder, error) {
	if ffmpeg == "" {
		var err error
		ffmpeg, err = findFFmpeg()
		if err != nil {
			return nil, err
		}
	}
	if quality <= 0 || quality > 31 {
		quality = 3
	}
	ctx, cancel := context.WithCancel(parent)
	d := &h264Decoder{
		ctx: ctx, cancel: cancel, ffmpeg: ffmpeg, quality: quality,
		feed: make(chan videoFrame, 6), deliver: deliver, onExit: onExit,
	}
	if err := d.start(); err != nil {
		cancel()
		return nil, err
	}
	go d.writeLoop()
	return d, nil
}

func (d *h264Decoder) start() error {
	args := []string{
		"-hide_banner", "-loglevel", "error", "-nostdin",
		"-flags", "low_delay",
		"-probesize", "32", "-analyzeduration", "0", "-threads", "1",
		"-f", "h264", "-i", "pipe:0",
		"-an", "-fps_mode", "vfr", "-threads", "1",
		"-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", strconv.Itoa(d.quality),
		"-strict", "-1",
		"pipe:1",
	}
	cmd := exec.CommandContext(d.ctx, d.ffmpeg, args...)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		stdin.Close()
		return err
	}
	var stderr cappedBuffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return err
	}
	d.cmd = cmd
	d.stdin = stdin
	go d.readLoop(stdout, cmd, &stderr)
	return nil
}

func (d *h264Decoder) writeLoop() {
	for {
		select {
		case <-d.ctx.Done():
			return
		case frame := <-d.feed:
			d.mu.Lock()
			stdin := d.stdin
			d.mu.Unlock()
			if stdin == nil {
				continue
			}
			annexB, ok := annexBAccessUnit(frame)
			if !ok {
				continue
			}
			d.mu.Lock()
			d.meta = append(d.meta, frameMeta{
				displayID: frame.displayID, sequence: frame.sequence, pts: frame.pts,
				width: frame.width, height: frame.height, key: frame.key, size: len(frame.params) + len(frame.sample), at: time.Now(),
			})
			d.mu.Unlock()
			if _, err := stdin.Write(annexB); err != nil {
				log.Printf("[decoder] stdin write failed: %v", err)
				// ffmpeg died; readLoop reports the failure and the engine resets.
				return
			}
		}
	}
}

func (d *h264Decoder) readLoop(stdout io.ReadCloser, cmd *exec.Cmd, stderr *cappedBuffer) {
	reader := bufio.NewReaderSize(stdout, 256<<10)
	for {
		jpeg, err := readJPEG(reader)
		if err != nil {
			waitErr := cmd.Wait()
			select {
			case <-d.ctx.Done():
				return
			default:
			}
			log.Printf("[decoder] stream ended: %v", err)
			detail := stderr.String()
			if detail != "" {
				err = errors.New(tail(detail, 300))
			} else if waitErr != nil {
				err = waitErr
			}
			d.exitOnce.Do(func() {
				if d.onExit != nil {
					d.onExit(err)
				}
			})
			return
		}
		d.mu.Lock()
		var meta frameMeta
		if len(d.meta) > 0 {
			meta = d.meta[0]
			d.meta = d.meta[1:]
		}
		d.mu.Unlock()
		if d.deliver != nil {
			d.deliver(decodedFrame{
				displayID: meta.displayID, sequence: meta.sequence, pts: meta.pts,
				width: meta.width, height: meta.height, key: meta.key, size: meta.size, jpeg: jpeg, at: time.Now(),
			})
		}
	}
}

// push queues an encoded access unit for decoding. When the decoder falls
// behind, non-key frames are dropped (the next keyframe restores the picture)
// while keyframes replace the oldest queued frame so recovery is never stuck
// behind a backlog.
func (d *h264Decoder) push(frame videoFrame) {
	if frame.codec != 0 {
		return // HEVC is never negotiated by this client.
	}
	select {
	case <-d.ctx.Done():
		return
	default:
	}
	select {
	case d.feed <- frame:
	default:
		if frame.key {
			select {
			case <-d.feed:
			default:
			}
			select {
			case d.feed <- frame:
			default:
			}
		}
	}
}

func (d *h264Decoder) close() {
	d.mu.Lock()
	if d.closed {
		d.mu.Unlock()
		return
	}
	d.closed = true
	stdin := d.stdin
	cmd := d.cmd
	d.mu.Unlock()
	d.cancel()
	if stdin != nil {
		_ = stdin.Close()
	}
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
}

// annexBAccessUnit converts the host's frame (Annex-B parameter sets plus
// length-prefixed AVCC sample NALs) into one Annex-B access unit for ffmpeg.
func annexBAccessUnit(frame videoFrame) ([]byte, bool) {
	var out bytes.Buffer
	// An access-unit delimiter lets ffmpeg delimit and emit each frame
	// immediately instead of waiting for the next start code to size it.
	out.Write([]byte{0, 0, 0, 1, 0x09, 0xF0})
	if len(frame.params) > 0 {
		if bytes.Contains(frame.params, []byte{0, 0, 1}) {
			out.Write(frame.params)
		} else {
			out.Write([]byte{0, 0, 0, 1})
			out.Write(frame.params)
		}
	}
	sample := frame.sample
	for len(sample) >= 4 {
		size := int(binary.BigEndian.Uint32(sample[:4]))
		sample = sample[4:]
		if size <= 0 || size > len(sample) {
			return nil, false
		}
		out.Write([]byte{0, 0, 0, 1})
		out.Write(sample[:size])
		sample = sample[size:]
	}
	if out.Len() == 0 {
		return nil, false
	}
	return out.Bytes(), true
}

// readJPEG extracts one complete JPEG image from a concatenated MJPEG stream.
// It walks JPEG marker segments and entropy-coded scans instead of searching
// for a bare FFD9, so restart markers and stuffed bytes cannot split a frame.
func readJPEG(r *bufio.Reader) ([]byte, error) {
	var out bytes.Buffer
	// Locate SOI, skipping any stray bytes between frames.
	var prev byte
	for {
		b, err := r.ReadByte()
		if err != nil {
			return nil, err
		}
		if prev == 0xFF && b == 0xD8 {
			out.Write([]byte{0xFF, 0xD8})
			break
		}
		prev = b
	}
	inScan := false
	for {
		if inScan {
			b, err := r.ReadByte()
			if err != nil {
				return nil, err
			}
			out.WriteByte(b)
			if b != 0xFF {
				continue
			}
			for {
				n, err := r.ReadByte()
				if err != nil {
					return nil, err
				}
				out.WriteByte(n)
				if n == 0xFF {
					continue
				}
				if n == 0x00 || n >= 0xD0 && n <= 0xD7 {
					break // stuffed byte or restart marker: entropy data continues
				}
				if n == 0xD9 {
					return out.Bytes(), nil
				}
				if n == 0x01 || n >= 0xD0 && n <= 0xD8 {
					break
				}
				if err := copySegment(r, &out); err != nil {
					return nil, err
				}
				if n != 0xDA {
					inScan = false
				}
				break
			}
			continue
		}
		// Expect a marker segment next.
		b, err := r.ReadByte()
		if err != nil {
			return nil, err
		}
		if b != 0xFF {
			continue
		}
		out.WriteByte(0xFF)
		var marker byte
		for {
			marker, err = r.ReadByte()
			if err != nil {
				return nil, err
			}
			if marker != 0xFF {
				break
			}
			out.WriteByte(0xFF)
		}
		out.WriteByte(marker)
		switch {
		case marker == 0xD9:
			return out.Bytes(), nil
		case marker == 0x01 || marker >= 0xD0 && marker <= 0xD8:
			continue
		default:
			if err := copySegment(r, &out); err != nil {
				return nil, err
			}
			if marker == 0xDA {
				inScan = true
			}
		}
	}
}

func copySegment(r *bufio.Reader, out *bytes.Buffer) error {
	var lengthBytes [2]byte
	if _, err := io.ReadFull(r, lengthBytes[:]); err != nil {
		return err
	}
	length := int(binary.BigEndian.Uint16(lengthBytes[:]))
	if length < 2 {
		return invalidWire
	}
	out.Write(lengthBytes[:])
	payload := make([]byte, length-2)
	if _, err := io.ReadFull(r, payload); err != nil {
		return err
	}
	out.Write(payload)
	return nil
}
