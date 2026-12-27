package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	portalDestination      = "org.freedesktop.portal.Desktop"
	portalObjectPath       = "/org/freedesktop/portal/desktop"
	portalRequestInterface = "org.freedesktop.portal.Request"
	screenCastInterface    = "org.freedesktop.portal.ScreenCast"
	defaultPortalTimeout   = 60 * time.Second
)

var (
	errPortalDenied      = errors.New("XDG Desktop Portal ScreenCast request was denied or invalid")
	errPortalCancelled   = errors.New("XDG Desktop Portal ScreenCast request was cancelled")
	errPortalTimeout     = errors.New("XDG Desktop Portal request timed out")
	errPortalUnavailable = errors.New("XDG Desktop Portal request could not be sent")
	portalHandlePattern  = regexp.MustCompile(`/org/freedesktop/portal/desktop/[a-zA-Z0-9_/-]+`)
	portalSessionPattern = regexp.MustCompile(`/org/freedesktop/portal/desktop/session/[a-zA-Z0-9_/-]+`)
	portalStreamPattern  = regexp.MustCompile(`\(\s*uint32\s+([0-9]+)\s*,\s*\{([^{}]*)\}\s*\)`)
	portalSizePattern    = regexp.MustCompile(`'size'\s*:\s*<\(\s*([0-9]+)\s*,\s*([0-9]+)\s*\)>`)
)

type portalStream struct {
	nodeID uint32
	width  int
	height int
}

type portalScreenCast interface {
	Open(ctx context.Context) (portalStream, error)
	Close()
}

// portalResponse is the payload of an org.freedesktop.portal.Request::Response
// signal. Code 0 means success, 1 means the user cancelled, 2 means another
// failure. Results is the raw GVariant text of the a{sv} results dictionary so
// the existing stream parsers can handle it without another D-Bus dependency.
type portalResponse struct {
	Code    uint32
	Results string
}

func parsePortalResponseLine(line, requestPath string) (portalResponse, bool) {
	line = strings.TrimSpace(line)
	prefix := requestPath + ": " + portalRequestInterface + ".Response"
	if !strings.HasPrefix(line, prefix) {
		return portalResponse{}, false
	}
	rest := strings.TrimSpace(line[len(prefix):])
	if len(rest) < 2 || rest[0] != '(' || rest[len(rest)-1] != ')' {
		return portalResponse{}, false
	}
	inner := rest[1 : len(rest)-1]
	codeText, results, _ := strings.Cut(inner, ",")
	parts := strings.Fields(codeText)
	if len(parts) != 2 || parts[0] != "uint32" {
		return portalResponse{}, false
	}
	code, err := strconv.ParseUint(parts[1], 10, 32)
	if err != nil {
		return portalResponse{}, false
	}
	return portalResponse{Code: uint32(code), Results: strings.TrimSpace(results)}, true
}

type portalMonitor interface {
	wait(requestPath string, timeout time.Duration) (portalResponse, error)
	close()
}

type portalBus interface {
	call(ctx context.Context, objectPath, method string, args ...string) (string, error)
	monitor(ctx context.Context) (portalMonitor, error)
}

type gdbusBus struct{ gdbus string }

func (b gdbusBus) call(ctx context.Context, objectPath, method string, args ...string) (string, error) {
	if strings.TrimSpace(b.gdbus) == "" {
		return "", errPortalUnavailable
	}
	argv := append([]string{"call", "--session", "--dest", portalDestination,
		"--object-path", objectPath, "--method", method}, args...)
	out, err := exec.CommandContext(ctx, b.gdbus, argv...).Output()
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func (b gdbusBus) monitor(ctx context.Context) (portalMonitor, error) {
	if strings.TrimSpace(b.gdbus) == "" {
		return nil, errPortalUnavailable
	}
	return startGdbusMonitor(ctx, b.gdbus)
}

// gdbusMonitor subscribes to every signal from the portal before a request is
// submitted, then correlates the org.freedesktop.portal.Request::Response signal
// with the request object path returned by the portal method call.
type gdbusMonitor struct {
	ctx       context.Context
	cancel    context.CancelFunc
	cmd       *exec.Cmd
	lines     chan string
	done      chan struct{}
	closeOnce sync.Once
}

func startGdbusMonitor(parent context.Context, gdbus string) (*gdbusMonitor, error) {
	ctx, cancel := context.WithCancel(parent)
	cmd := exec.CommandContext(ctx, gdbus, "monitor", "--session", "--dest", portalDestination)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		cancel()
		return nil, err
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		cancel()
		return nil, err
	}
	m := &gdbusMonitor{ctx: ctx, cancel: cancel, cmd: cmd, lines: make(chan string, 64), done: make(chan struct{})}
	ready := make(chan struct{})
	var readyOnce sync.Once
	go func() {
		defer close(m.done)
		defer close(m.lines)
		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 4096), 1<<20)
		for scanner.Scan() {
			line := scanner.Text()
			if strings.HasPrefix(strings.TrimSpace(line), "Monitoring signals") {
				readyOnce.Do(func() { close(ready) })
				continue
			}
			select {
			case m.lines <- line:
			case <-ctx.Done():
				return
			}
		}
		readyOnce.Do(func() { close(ready) })
	}()
	select {
	case <-ready:
	case <-ctx.Done():
		m.close()
		return nil, ctx.Err()
	case <-time.After(2 * time.Second):
		// Not every gdbus release prints the readiness banner; keep the stream.
	}
	return m, nil
}

func (m *gdbusMonitor) wait(requestPath string, timeout time.Duration) (portalResponse, error) {
	if timeout <= 0 {
		timeout = defaultPortalTimeout
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		select {
		case <-m.ctx.Done():
			return portalResponse{}, m.ctx.Err()
		case line, ok := <-m.lines:
			if !ok {
				return portalResponse{}, errPortalDenied
			}
			if response, ok := parsePortalResponseLine(line, requestPath); ok {
				return response, nil
			}
		case <-timer.C:
			return portalResponse{}, errPortalTimeout
		}
	}
}

func (m *gdbusMonitor) close() {
	m.closeOnce.Do(func() {
		m.cancel()
		<-m.done
		_ = m.cmd.Wait()
	})
}

type gdbusPortalScreenCast struct {
	gdbus         string
	sessionHandle string
	mu            sync.Mutex
	timeout       time.Duration
	bus           portalBus
}

func (p *gdbusPortalScreenCast) busClient() portalBus {
	if p.bus != nil {
		return p.bus
	}
	return gdbusBus{gdbus: p.gdbus}
}

func (p *gdbusPortalScreenCast) requestTimeout() time.Duration {
	if p.timeout > 0 {
		return p.timeout
	}
	return defaultPortalTimeout
}

func (p *gdbusPortalScreenCast) closeObject(objectPath, method string) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_, _ = p.busClient().call(ctx, objectPath, method)
}

// request calls a portal method, parses the request object path returned in the
// immediate method reply, waits for that request's Response signal, and maps the
// portal response code to a Go error. The portal method reply is only a handle;
// the actual result is always delivered asynchronously.
func (p *gdbusPortalScreenCast) request(ctx context.Context, monitor portalMonitor, method string, args ...string) (string, error) {
	reply, err := p.busClient().call(ctx, portalObjectPath, method, args...)
	if err != nil {
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		return "", errPortalUnavailable
	}
	requestPath, err := parsePortalRequestPath(reply)
	if err != nil {
		return "", err
	}
	response, err := monitor.wait(requestPath, p.requestTimeout())
	if err != nil {
		// Cancel the outstanding request so the portal can dismiss its dialog.
		p.closeObject(requestPath, portalRequestInterface+".Close")
		return "", err
	}
	switch response.Code {
	case 0:
		return response.Results, nil
	case 1:
		return "", errPortalCancelled
	default:
		return "", errPortalDenied
	}
}

func (p *gdbusPortalScreenCast) Open(ctx context.Context) (portalStream, error) {
	monitor, err := p.busClient().monitor(ctx)
	if err != nil {
		if ctx.Err() != nil {
			return portalStream{}, ctx.Err()
		}
		return portalStream{}, errPortalDenied
	}
	defer monitor.close()

	token := fmt.Sprintf("vamp_%d", time.Now().UnixNano())
	results, err := p.request(ctx, monitor, screenCastInterface+".CreateSession",
		fmt.Sprintf("{'handle_token': <'%s'>, 'session_handle_token': <'%s_s'>}", token, token))
	if err != nil {
		return portalStream{}, err
	}
	sessionHandle, err := parsePortalSessionHandle(results)
	if err != nil {
		return portalStream{}, err
	}
	p.mu.Lock()
	p.sessionHandle = sessionHandle
	p.mu.Unlock()

	if _, err := p.request(ctx, monitor, screenCastInterface+".SelectSources", sessionHandle,
		fmt.Sprintf("{'handle_token': <'%s_sel'>, 'types': <uint32 3>, 'cursor_mode': <uint32 2>, 'multiple': <false>}", token)); err != nil {
		p.Close()
		return portalStream{}, err
	}

	results, err = p.request(ctx, monitor, screenCastInterface+".Start", sessionHandle, "",
		fmt.Sprintf("{'handle_token': <'%s_start'>}", token))
	if err != nil {
		p.Close()
		return portalStream{}, err
	}
	stream, err := parsePortalStreams(results)
	if err != nil {
		p.Close()
		return portalStream{}, err
	}
	return stream, nil
}

func (p *gdbusPortalScreenCast) Close() {
	p.mu.Lock()
	handle := p.sessionHandle
	p.sessionHandle = ""
	p.mu.Unlock()
	if handle == "" {
		return
	}
	p.closeObject(handle, "org.freedesktop.portal.Session.Close")
}

func parsePortalHandle(output string) (string, error) {
	match := portalHandlePattern.FindString(output)
	if match == "" {
		return "", errPortalDenied
	}
	return match, nil
}

func parsePortalRequestPath(output string) (string, error) {
	for _, match := range portalHandlePattern.FindAllString(output, -1) {
		if strings.Contains(match, "/portal/desktop/request/") {
			return match, nil
		}
	}
	return "", errPortalDenied
}

func parsePortalSessionHandle(output string) (string, error) {
	match := portalSessionPattern.FindString(output)
	if match == "" {
		return "", errPortalDenied
	}
	return match, nil
}

func parsePortalStreams(output string) (portalStream, error) {
	target := output
	if _, rest, ok := strings.Cut(output, "'streams'"); ok {
		target = rest
	}
	match := portalStreamPattern.FindStringSubmatch(target)
	if len(match) < 3 {
		return portalStream{}, errPortalDenied
	}
	nodeID, err := strconv.ParseUint(match[1], 10, 32)
	if err != nil || nodeID == 0 {
		return portalStream{}, errPortalDenied
	}
	stream := portalStream{nodeID: uint32(nodeID)}
	if sizeMatch := portalSizePattern.FindStringSubmatch(match[2]); len(sizeMatch) == 3 {
		w, errW := strconv.Atoi(sizeMatch[1])
		h, errH := strconv.Atoi(sizeMatch[2])
		if errW == nil && errH == nil && w > 0 && h > 0 {
			stream.width, stream.height = w, h
		}
	}
	return stream, nil
}
