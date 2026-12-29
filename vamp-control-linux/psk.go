package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
)

// pskConn is a TLS-PSK stream backed by an `openssl s_client` subprocess.
//
// Vamp's transport is TLS 1.2 with pre-shared-key cipher suites (PSK-only,
// RSA-PSK and ECDHE-PSK). Go's crypto/tls has no external-PSK support, and a
// single-process native build keeps the Linux app dependency-light: the
// system OpenSSL CLI supplies the handshake while this type exposes the same
// stream semantics as a net.Conn.
type pskConn struct {
	cmd       *exec.Cmd
	in        io.WriteCloser
	chunks    chan []byte
	stderr    *cappedBuffer
	writeMu   sync.Mutex
	readMu    sync.Mutex
	pending   []byte
	readErr   error
	deadline  time.Time
	deadlineM sync.Mutex
	closeOnce sync.Once
	closed    chan struct{}
	host      string
}

type timeoutError struct{}

func (timeoutError) Error() string   { return "i/o timeout" }
func (timeoutError) Timeout() bool   { return true }
func (timeoutError) Temporary() bool { return true }

type cappedBuffer struct {
	mu  sync.Mutex
	buf []byte
	max int
}

func (c *cappedBuffer) Write(p []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.max == 0 {
		c.max = 4096
	}
	c.buf = append(c.buf, p...)
	if len(c.buf) > c.max {
		c.buf = c.buf[len(c.buf)-c.max:]
	}
	return len(p), nil
}

func (c *cappedBuffer) String() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return strings.TrimSpace(string(c.buf))
}

// tlsCipherList covers the suites both Vamp host implementations offer:
// ECDHE-PSK forward-secret CHACHA20 (macOS host), RSA-PSK and plain PSK
// AES-256-GCM (Linux host).
const tlsCipherList = "ECDHE-PSK-CHACHA20-POLY1305:RSA-PSK-AES256-GCM-SHA384:PSK-AES256-GCM-SHA384"

var (
	openSSLOnce sync.Once
	openSSLPath string
	openSSLErr  error
)

// findOpenSSL locates an OpenSSL (not LibreSSL) CLI with PSK support.
// macOS ships LibreSSL at /usr/bin/openssl, which lacks -psk_identity, so
// Homebrew's openssl@3 is preferred there.
func findOpenSSL() (string, error) {
	openSSLOnce.Do(func() {
		var candidates []string
		if override := os.Getenv("VAMP_OPENSSL"); override != "" {
			candidates = append(candidates, override)
		}
		if runtime.GOOS == "darwin" {
			candidates = append(candidates,
				"/opt/homebrew/opt/openssl@3/bin/openssl",
				"/opt/homebrew/bin/openssl",
				"/usr/local/opt/openssl@3/bin/openssl",
				"/usr/local/bin/openssl",
			)
		}
		if path, err := exec.LookPath("openssl"); err == nil {
			candidates = append(candidates, path)
		}
		candidates = append(candidates, "/usr/bin/openssl", "/bin/openssl", "/usr/local/bin/openssl")
		seen := map[string]bool{}
		for _, candidate := range candidates {
			if candidate == "" || seen[candidate] {
				continue
			}
			seen[candidate] = true
			if _, err := os.Stat(candidate); err != nil {
				continue
			}
			output, err := exec.Command(candidate, "version").CombinedOutput()
			if err != nil {
				continue
			}
			version := strings.TrimSpace(string(output))
			if !strings.HasPrefix(version, "OpenSSL ") {
				continue
			}
			// Confirm PSK client options exist in this build.
			help, _ := exec.Command(candidate, "s_client", "-help").CombinedOutput()
			if !bytes.Contains(help, []byte("-psk_identity")) {
				continue
			}
			openSSLPath = candidate
			return
		}
		openSSLErr = errors.New("OpenSSL CLI not found (install openssl; on macOS `brew install openssl@3`)")
	})
	return openSSLPath, openSSLErr
}

// pskKeyFromFingerprint derives the signaling-port PSK from a host
// fingerprint exactly as ConnectionSecurity.deriveKey does.
func pskKeyFromFingerprint(fingerprint string) []byte {
	key, err := hkdf.Key(sha256.New, []byte(fingerprint), []byte(pskSalt), pskInfo, 32)
	if err != nil {
		panic(err)
	}
	return key
}

// dialPSK starts an OpenSSL PSK client for host:port. identity is the PSK
// identity ("remotedesktop" for signaling, "vamp-data-channel-v1" for data).
func dialPSK(ctx context.Context, host string, port int, pskIdentity string, key []byte) (*pskConn, error) {
	if len(key) != 32 {
		return nil, errors.New("PSK must be 32 bytes")
	}
	openssl, err := findOpenSSL()
	if err != nil {
		return nil, err
	}
	address := net.JoinHostPort(host, fmt.Sprintf("%d", port))
	cmd := exec.Command(openssl, "s_client",
		"-connect", address,
		"-tls1_2",
		"-cipher", tlsCipherList,
		"-psk_identity", pskIdentity,
		"-psk", hex.EncodeToString(key),
		"-quiet",
	)
	stderr := &cappedBuffer{}
	cmd.Stderr = stderr
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("could not start OpenSSL: %w", err)
	}
	c := &pskConn{
		cmd:    cmd,
		in:     stdin,
		chunks: make(chan []byte, 16),
		stderr: stderr,
		closed: make(chan struct{}),
		host:   host,
	}
	go func() {
		defer close(c.chunks)
		reader := bufio.NewReaderSize(stdout, 64<<10)
		for {
			buf := make([]byte, 32<<10)
			n, readErr := reader.Read(buf)
			if n > 0 {
				select {
				case c.chunks <- buf[:n]:
				case <-c.closed:
					return
				}
			}
			if readErr != nil {
				if !errors.Is(readErr, io.EOF) {
					c.readMu.Lock()
					c.readErr = readErr
					c.readMu.Unlock()
				}
				_ = cmd.Wait()
				return
			}
		}
	}()
	go func() {
		select {
		case <-ctx.Done():
			c.Close()
		case <-c.closed:
		}
	}()
	return c, nil
}

func (c *pskConn) Read(p []byte) (int, error) {
	c.readMu.Lock()
	if len(c.pending) > 0 {
		n := copy(p, c.pending)
		c.pending = c.pending[n:]
		c.readMu.Unlock()
		return n, nil
	}
	if c.readErr != nil {
		err := c.readErr
		c.readMu.Unlock()
		return 0, err
	}
	c.readMu.Unlock()

	c.deadlineM.Lock()
	deadline := c.deadline
	c.deadlineM.Unlock()
	var timer *time.Timer
	var timeout <-chan time.Time
	if !deadline.IsZero() {
		wait := time.Until(deadline)
		if wait <= 0 {
			return 0, timeoutError{}
		}
		timer = time.NewTimer(wait)
		defer timer.Stop()
		timeout = timer.C
	}
	select {
	case chunk, ok := <-c.chunks:
		if !ok {
			c.readMu.Lock()
			err := c.readErr
			c.readMu.Unlock()
			if err != nil {
				return 0, err
			}
			if detail := c.stderr.String(); detail != "" {
				return 0, fmt.Errorf("secure connection closed: %s", tail(detail, 240))
			}
			return 0, io.EOF
		}
		n := copy(p, chunk)
		if n < len(chunk) {
			c.readMu.Lock()
			c.pending = append(c.pending[:0], chunk[n:]...)
			c.readMu.Unlock()
		}
		return n, nil
	case <-timeout:
		return 0, timeoutError{}
	case <-c.closed:
		return 0, io.EOF
	}
}

func tail(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return "…" + s[len(s)-n:]
}

func (c *pskConn) Write(p []byte) (int, error) {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	total := 0
	for total < len(p) {
		n, err := c.in.Write(p[total:])
		total += n
		if err != nil {
			detail := c.stderr.String()
			if detail != "" {
				return total, fmt.Errorf("secure connection write failed: %w (%s)", err, tail(detail, 200))
			}
			return total, err
		}
	}
	return total, nil
}

func (c *pskConn) SetReadDeadline(t time.Time) error {
	c.deadlineM.Lock()
	c.deadline = t
	c.deadlineM.Unlock()
	return nil
}

func (c *pskConn) SetWriteDeadline(time.Time) error { return nil }
func (c *pskConn) SetDeadline(t time.Time) error {
	return c.SetReadDeadline(t)
}

func (c *pskConn) Close() error {
	c.closeOnce.Do(func() {
		close(c.closed)
		_ = c.in.Close()
		if c.cmd.Process != nil {
			_ = c.cmd.Process.Kill()
		}
	})
	return nil
}

// streamConn is the small interface the protocol layers need from either a
// plain TCP socket or a TLS-PSK subprocess stream.
type streamConn interface {
	io.ReadWriteCloser
	SetReadDeadline(time.Time) error
	SetDeadline(time.Time) error
}

// dialPlain opens a keepalive TCP connection with a dial timeout.
func dialPlain(ctx context.Context, host string, port int, timeout time.Duration) (net.Conn, error) {
	dialer := &net.Dialer{Timeout: timeout, KeepAlive: 5 * time.Second}
	return dialer.DialContext(ctx, "tcp4", net.JoinHostPort(host, fmt.Sprintf("%d", port)))
}

// ensure the subprocess stream satisfies the shared interface.
var _ streamConn = (*pskConn)(nil)

// opensslHint reports the OpenSSL path in use for diagnostics/UI.
func opensslHint() string {
	path, err := findOpenSSL()
	if err != nil {
		return err.Error()
	}
	return filepath.Base(path)
}
