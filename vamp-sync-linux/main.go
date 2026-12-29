package main

import (
	"bufio"
	"context"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const plainPort = 9471
const dataPort = 9472
const securePort = 9473

var localDisplay = regexp.MustCompile(`^:[0-9]+(\.[0-9]+)?$`)
var sessionName = regexp.MustCompile(`^[a-zA-Z0-9_-]{1,64}$`)
var fingerprintPattern = regexp.MustCompile(`^[a-f0-9]{64}$`)

type networkScope struct {
	ip      net.IP
	subnet  *net.IPNet
	tailnet bool
}

var tailnetRange = &net.IPNet{IP: net.IPv4(100, 64, 0, 0).To4(), Mask: net.CIDRMask(10, 32)}

func scopeFor(value string) (networkScope, error) {
	ip := net.ParseIP(value).To4()
	if ip == nil || (!ip.IsPrivate() && !ip.IsLoopback() && !tailnetRange.Contains(ip)) {
		return networkScope{}, errors.New("bind must be a local private IPv4 address")
	}
	interfaces, err := net.Interfaces()
	if err != nil {
		return networkScope{}, err
	}
	for _, nic := range interfaces {
		addresses, err := nic.Addrs()
		if err != nil {
			continue
		}
		for _, address := range addresses {
			a, ok := address.(*net.IPNet)
			if !ok || !a.IP.Equal(ip) {
				continue
			}
			tailnet := tailnetRange.Contains(ip)
			if tailnet && nic.Name != "tailscale0" {
				continue
			}
			return networkScope{ip, a, tailnet}, nil
		}
	}
	return networkScope{}, errors.New("bind address is not assigned to an eligible interface")
}

func (n networkScope) allows(ip net.IP) bool {
	switch {
	case n.tailnet:
		return tailnetRange.Contains(ip)
	case n.ip.IsLoopback():
		return ip.IsLoopback()
	default:
		return ip.IsPrivate() && n.subnet.Contains(ip)
	}
}

func (n networkScope) listen(port int) (*net.TCPListener, error) {
	return net.ListenTCP("tcp4", &net.TCPAddr{IP: n.ip, Port: port})
}

type tcpAccepter interface {
	AcceptTCP() (*net.TCPConn, error)
}

func isTransientAcceptError(err error) bool {
	if err == nil || errors.Is(err, net.ErrClosed) {
		return false
	}
	for _, errno := range []syscall.Errno{
		syscall.EMFILE,
		syscall.ENFILE,
		syscall.ECONNABORTED,
		syscall.EAGAIN,
		syscall.EWOULDBLOCK,
		syscall.EINTR,
		syscall.ENOBUFS,
		syscall.ENOMEM,
		syscall.EPROTO,
	} {
		if errors.Is(err, errno) {
			return true
		}
	}
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return true
	}
	var tempErr interface{ Temporary() bool }
	if errors.As(err, &tempErr) && tempErr.Temporary() {
		return true
	}
	return false
}

func acceptBackoff(attempt int) time.Duration {
	if attempt < 0 {
		attempt = 0
	}
	if attempt > 6 {
		attempt = 6
	}
	delay := 5 * time.Millisecond << attempt
	if delay > 250*time.Millisecond {
		return 250 * time.Millisecond
	}
	return delay
}

type pendingPair struct {
	peer     peer
	attempt  uint64
	result   chan bool
	ctx      context.Context
	deadline time.Time
}

type host struct {
	ctx         context.Context
	cancel      context.CancelFunc
	id          identity
	store       *state
	debug       *debugger
	tls         *tlsContext
	replay      replayCache
	net         networkScope
	desktop     *desktopGuard
	ffmpeg      string
	encoder     videoEncoder
	backend     captureBackend // nil on Hyprland, which is captured directly
	input       bool
	mu          sync.Mutex
	pending     *pendingPair
	live        *session
	attempt     atomic.Uint64
	apps        launchApps
	launcher    string
	clipboard   string
	panel       *panelOutput
	discovery   atomic.Bool
	wayland     bool // native Hyprland session
	allowLegacy bool
}

func (h *host) pair(ctx context.Context, p peer, attempt uint64) bool {
	if h.store.isTrusted(p) {
		h.debug.add(attempt, "pair.trusted")
		return true
	}
	prompt := &pendingPair{p, attempt, make(chan bool, 1), ctx, time.Now().Add(55 * time.Second)}
	h.mu.Lock()
	if h.pending != nil || h.live != nil {
		h.mu.Unlock()
		return false
	}
	h.pending = prompt
	h.mu.Unlock()
	defer func() {
		h.mu.Lock()
		if h.pending == prompt {
			h.pending = nil
		}
		h.mu.Unlock()
	}()
	h.debug.add(attempt, "pair.pending")
	h.snapshotForPanel()
	// %q escapes terminal control sequences supplied as a device display name.
	fmt.Fprintf(h.logWriter(), "\nPairing request from %.120q\nFingerprint: %s\nAfter verifying it on the client, type approve <fingerprint>. To decline, type deny.\n", p.Name, p.Fingerprint)
	timer := time.NewTimer(time.Until(prompt.deadline))
	defer timer.Stop()
	select {
	case allowed := <-prompt.result:
		return allowed
	case <-timer.C:
		h.debug.add(attempt, "pair.expired")
	case <-ctx.Done():
		h.debug.add(attempt, "pair.abandoned")
	}
	return false
}

func (h *host) console(reader io.Reader) {
	s := bufio.NewScanner(reader)
	s.Buffer(make([]byte, 1024), 4096)
	for s.Scan() {
		parts := strings.Fields(s.Text())
		if len(parts) == 0 {
			continue
		}
		switch parts[0] {
		case "approve", "deny":
			h.mu.Lock()
			p := h.pending
			if p == nil || p.ctx.Err() != nil || time.Now().After(p.deadline) {
				fmt.Fprintln(h.logWriter(), "No pending pairing.")
			} else if parts[0] == "approve" && (len(parts) != 2 || parts[1] != p.peer.Fingerprint) {
				h.debug.add(p.attempt, "pair.fingerprint_mismatch")
				fmt.Fprintln(h.logWriter(), "Fingerprint mismatch.")
			} else if parts[0] == "deny" && len(parts) > 1 && (len(parts) != 2 || parts[1] != p.peer.Fingerprint) {
				fmt.Fprintln(h.logWriter(), "No matching pending pairing.")
			} else {
				approved := parts[0] == "approve"
				if approved && h.store.trust(p.peer) != nil {
					h.debug.add(p.attempt, "pair.storage_failed")
					fmt.Fprintln(h.logWriter(), "Could not save pairing.")
					h.reportToPanel("Could not save pairing.")
				} else {
					h.pending = nil
					event := eventCode("pair.denied")
					if approved {
						event = "pair.approved"
					}
					h.debug.add(p.attempt, event)
					p.result <- approved
				}
			}
			h.mu.Unlock()
		case "diagnose":
			h.debug.add(0, "diagnostics.export_requested")
			path, err := h.debug.export(h.store.dir)
			if err != nil {
				fmt.Fprintln(h.logWriter(), "Diagnostic export failed.")
				h.reportToPanel("Diagnostic export failed.")
				continue
			}
			fmt.Fprintln(h.logWriter(), "Diagnostic report:", path)
			h.panel.emit(fields{"type": "report", "path": path})
		case "status":
			h.mu.Lock()
			fmt.Fprintf(h.logWriter(), "Desktop available: %t, pending pairing: %t, active connection: %t\n", h.desktop.active.Load(), h.pending != nil, h.live != nil)
			h.mu.Unlock()
		case "disconnect":
			h.mu.Lock()
			if h.live != nil {
				h.live.cancel()
			}
			h.mu.Unlock()
		case "revoke":
			if len(parts) != 2 || !fingerprintPattern.MatchString(parts[1]) {
				fmt.Fprintln(h.logWriter(), "Use revoke <fingerprint>.")
				continue
			}
			h.mu.Lock()
			err := h.store.revoke(parts[1])
			if err == nil && h.live != nil && h.live.peer.Fingerprint == parts[1] {
				h.live.cancel()
			}
			h.mu.Unlock()
			if err != nil {
				fmt.Fprintln(h.logWriter(), "Revocation failed.")
				h.reportToPanel("Revocation failed.")
				continue
			}
			h.debug.add(0, "pair.revoked")
			fmt.Fprintln(h.logWriter(), "Revoked.")
		case "quit":
			h.cancel()
			return
		default:
			fmt.Fprintln(h.logWriter(), "Commands: status, approve <fingerprint>, deny, disconnect, revoke <fingerprint>, diagnose, quit")
		}
		h.snapshotForPanel()
	}
	// Pairing authority belongs to the local console.
	h.cancel()
}

func (h *host) logWriter() io.Writer {
	if h.panel != nil {
		return os.Stderr
	}
	return os.Stdout
}

func (h *host) signaling(conn *net.TCPConn, isTLS bool, psk []byte) {
	defer conn.Close()
	attempt := h.attempt.Add(1)
	h.debug.add(attempt, "signal.accepted")
	ctx, cancel := context.WithCancel(h.ctx)
	defer cancel()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	link := io.ReadWriter(conn)
	if isTLS {
		secure, err := h.tls.accept(conn, "remotedesktop", psk)
		if err != nil {
			h.debug.add(attempt, "signal.tls_failed")
			return
		}
		defer secure.free()
		link = secure
		h.debug.add(attempt, "signal.tls_ready")
	}
	read := func() (signalEnvelope, error) {
		_, data, err := packet(link, false, 16<<10)
		if err != nil {
			return signalEnvelope{}, err
		}
		return h.replay.verify(data, h.id.peer)
	}
	send := func(id, kind string, payload any) error {
		data, err := h.id.signed(id, kind, payload)
		if err != nil {
			return err
		}
		conn.SetWriteDeadline(time.Now().Add(4 * time.Second))
		return sendPacket(link, 0, data, false)
	}
	first, err := read()
	if err != nil {
		h.debug.add(attempt, "signal.invalid")
		return
	}
	var offer sessionOffer
	second := first
	var req struct{ Nonce []byte }
	if eventBody(first, "hostKeyRequest", &req) == nil {
		bundle, err := h.id.bundle(req.Nonce)
		if err != nil || send(first.SessionID, "hostKeyBundle", bundle) != nil {
			h.debug.add(attempt, "signal.key_failed")
			return
		}
		h.debug.add(attempt, "signal.key_sent")
		conn.SetReadDeadline(time.Now().Add(115 * time.Second)) // Client may have to approve the host.
		second, err = read()
		if err != nil || !sameID(first.SessionID, second.SessionID) || !sameID(first.Sender.ID, second.Sender.ID) ||
			first.Sender.Fingerprint != second.Sender.Fingerprint {
			h.debug.add(attempt, "signal.offer_invalid")
			return
		}
		if eventBody(second, "offer", &offer) != nil || !sameID(offer.SessionID, second.SessionID) || !offer.valid() {
			h.debug.add(attempt, "signal.offer_invalid")
			return
		}
	} else if eventBody(first, "offer", &offer) == nil && offer.valid() && offer.ClientCapabilities&(1<<17) == 0 {
		// Clients that predate hostKeyRequest sent the offer as their first
		// signed signaling frame. They are only usable with the legacy token
		// opt-in; updated clients always complete the key exchange first.
		if !h.allowLegacy {
			h.debug.add(attempt, "signal.token_rejected")
			return
		}
	} else {
		h.debug.add(attempt, "signal.offer_invalid")
		return
	}
	token, _, err := negotiationToken(offer, h.allowLegacy, h.id.unseal)
	if err != nil {
		h.debug.add(attempt, "signal.token_rejected")
		return
	}
	h.debug.add(attempt, "signal.offer_verified")
	// A read watcher observes an abandoned client before its pending approval can
	// resolve. No more signaling requests are valid after the signed offer.
	conn.SetReadDeadline(time.Time{})
	watchDone := make(chan struct{})
	go func() {
		defer close(watchDone)
		var extra [1]byte
		link.Read(extra[:])
		cancel()
	}()
	defer func() { conn.Close(); <-watchDone }()
	h.mu.Lock()
	previous := h.live
	h.mu.Unlock()
	if previous != nil {
		owner := sameID(previous.peer.ID, second.Sender.ID) && previous.peer.Fingerprint == second.Sender.Fingerprint
		if !owner || !h.store.isTrusted(second.Sender) {
			send(offer.SessionID, "hostBusy", fields{"hostID": h.id.peer.ID, "activeSessionID": previous.id})
			h.debug.add(attempt, "session.busy")
			return
		}
		previous.cancel()
		wait := time.NewTimer(3 * time.Second)
		defer wait.Stop()
		select {
		case <-ctx.Done():
			return
		case <-wait.C:
			return
		case <-previous.finished:
		}
		h.debug.add(attempt, "session.replaced")
	}
	unavailable := func() bool {
		if h.desktop.active.Load() {
			return false
		}
		send(offer.SessionID, "permissionBlocked", fields{"sessionID": offer.SessionID, "blockedPermissions": []any{}})
		h.debug.add(attempt, "desktop.unavailable")
		return true
	}
	// Nobody can approve a device on a locked screen, so say so instead of leaving it waiting.
	if unavailable() || !h.pair(ctx, second.Sender, attempt) || ctx.Err() != nil || unavailable() {
		return
	}
	session := newSession(ctx, h, offer, second.Sender, token, attempt)
	defer session.cancel()
	h.mu.Lock()
	if h.live != nil || h.pending != nil || !h.store.isTrusted(second.Sender) {
		h.mu.Unlock()
		return
	}
	h.live = session
	h.mu.Unlock()
	defer func() {
		h.mu.Lock()
		h.live = nil
		h.mu.Unlock()
		close(session.finished)
		h.debug.add(attempt, "session.closed")
	}()
	session.serve(conn.RemoteAddr().(*net.TCPAddr).IP, send)
}

func (h *host) acceptLoop(listener tcpAccepter, onConn func(*net.TCPConn)) {
	attempt := 0
	for {
		conn, err := listener.AcceptTCP()
		if err != nil {
			if h.ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return
			}
			if isTransientAcceptError(err) {
				delay := acceptBackoff(attempt)
				attempt++
				h.debug.add(0, "signal.accept_transient")
				fmt.Fprintf(h.logWriter(), "Transient accept error (retrying in %v): %v\n", delay, err)
				timer := time.NewTimer(delay)
				select {
				case <-h.ctx.Done():
					timer.Stop()
					return
				case <-timer.C:
					continue
				}
			}
			h.debug.add(0, "signal.accept_failed")
			fmt.Fprintf(h.logWriter(), "Accept failed: %v\n", err)
			h.cancel()
			return
		}
		attempt = 0
		onConn(conn)
	}
}

func (h *host) listen(signaling, secure *net.TCPListener) error {
	psk, err := hkdf.Key(sha256.New, []byte(h.id.peer.Fingerprint), []byte("com.remotedesktop.psk.salt.v1"), "connection-encryption", 32)
	if err != nil {
		return err
	}
	var workers sync.WaitGroup
	var clientsMutex sync.Mutex
	clients := make(map[string]int)
	limit := make(chan struct{}, 8)
	accept := func(listener *net.TCPListener, tls bool) {
		defer workers.Done()
		h.acceptLoop(listener, func(conn *net.TCPConn) {
			if !h.net.allows(conn.RemoteAddr().(*net.TCPAddr).IP) {
				conn.Close()
				return
			}
			remote := conn.RemoteAddr().(*net.TCPAddr).IP.String()
			clientsMutex.Lock()
			if clients[remote] >= 2 {
				clientsMutex.Unlock()
				conn.Close()
				return
			}
			select {
			case limit <- struct{}{}:
				clients[remote]++
				clientsMutex.Unlock()
				workers.Add(1)
				go func() {
					defer workers.Done()
					defer func() {
						clientsMutex.Lock()
						clients[remote]--
						if clients[remote] == 0 {
							delete(clients, remote)
						}
						clientsMutex.Unlock()
						<-limit
					}()
					h.signaling(conn, tls, psk)
				}()
			default:
				clientsMutex.Unlock()
				conn.Close()
			}
		})
	}
	workers.Add(2)
	go accept(signaling, false)
	go accept(secure, true)
	<-h.ctx.Done()
	signaling.Close()
	secure.Close()
	workers.Wait()
	return nil
}

func (h *host) advertise(path string) error {
	args := []string{h.id.peer.Name, "_screenharbor._tcp", strconv.Itoa(plainPort),
		"pv=1", "hostID=" + h.id.peer.ID, "name=" + h.id.peer.Name, "app=" + version, "port=9471",
		"codecs=h264", "availability=available", "fp=" + h.id.peer.Fingerprint,
		"stlsp=9473", "kapk=" + base64.StdEncoding.EncodeToString(h.id.agreement.PublicKey().Bytes()),
		"caps=supportsH264,supportsMultiDisplay,supportsAppStreaming,supportsDesktopControl,supportsMacClient,supportsCursorlessCapture",
	}
	if h.net.tailnet {
		args = append(args, "tsIP="+h.net.ip.String())
	}
	cmd := exec.CommandContext(h.ctx, path, args...)
	if err := cmd.Start(); err != nil {
		return err
	}
	h.debug.add(0, "discovery.started")
	h.discovery.Store(true)
	go func() {
		err := cmd.Wait()
		h.discovery.Store(false)
		if h.ctx.Err() == nil {
			h.debug.add(0, "discovery.failed")
			fmt.Fprintln(h.logWriter(), "Avahi publisher exited. Connect by address.")
		} else if err == nil {
			h.debug.add(0, "discovery.stopped")
		}
	}()
	return nil
}

func logindSessionType(loginctl, id string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, loginctl, "show-session", id, "-p", "Type", "--value").Output()
	if err != nil {
		return "", errors.New("could not query the local logind session; start from the desktop session")
	}
	value := strings.TrimSpace(string(output))
	if value == "" {
		return "", errors.New("logind did not report a session type")
	}
	return value, nil
}

var panelMode bool

func checkX11Desktop(input bool) error {
	d, err := openDesktop()
	if err != nil {
		return err
	}
	defer d.close()
	if !d.unlocked() || (input && !d.inputAvailable()) {
		return errors.New("X11 Screen Saver and, for remote input, XTEST must be available")
	}
	return nil
}

func run() error {
	base, err := os.UserConfigDir()
	if err != nil {
		return err
	}
	bind := flag.String("bind", "127.0.0.1", "local LAN or tailscale0 IPv4 address")
	name := flag.String("name", "Vamp Sync (Linux)", "name shown in Vamp clients")
	stateDir := flag.String("state-dir", base+"/vamp-sync-linux", "private directory for identity, trust and diagnostic exports")
	input := flag.Bool("control", false, "allow remote input from explicitly paired devices")
	discovery := flag.Bool("discover", false, "publish LAN service using Avahi")
	clipboard := flag.Bool("clipboard", false, "enable plaintext clipboard sharing for paired control clients")
	fps := flag.Int("fps", defaultFPS, "frame rate, 60 or 120; 120 needs a graphics card encoder and is ignored without one")
	showVersion := flag.Bool("version", false, "print the host version")
	allowLegacy := flag.Bool("allow-legacy-clients", false, "accept older clients that send a plaintext session token (not recommended)")
	var apps launchApps
	flag.BoolVar(&panelMode, "panel-events", false, "emit companion status as JSON")
	flag.Var(&apps, "app", "locally allowed app to launch (desktop-id,WM_CLASS,Name; repeatable)")
	flag.Parse()
	if *showVersion {
		fmt.Println(version)
		return nil
	}
	if *fps != defaultFPS && *fps != fastFPS {
		return errors.New("--fps must be 60 or 120")
	}
	if runtime.GOOS != "linux" {
		return errors.New("Vamp Sync for Linux requires a Linux desktop session")
	}
	if os.Geteuid() == 0 {
		return errors.New("run from the desktop session as a regular user")
	}
	if flag.NArg() != 0 || len(*name) == 0 || len(*name) > 63 || strings.HasPrefix(*name, "-") ||
		strings.ContainsAny(*name, "\r\n\t\x1b") {
		return errors.New("invalid arguments or discovery name")
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	scope, err := scopeFor(*bind)
	if err != nil {
		return err
	}
	if *discovery && (scope.ip.IsLoopback() || scope.tailnet) {
		return errors.New("Avahi discovery requires a LAN bind address")
	}
	if !sessionName.MatchString(os.Getenv("XDG_SESSION_ID")) {
		return errors.New("start from a local desktop login session with XDG_SESSION_ID set")
	}
	loginctl, err := exec.LookPath("loginctl")
	if err != nil {
		return err
	}
	sessionID := os.Getenv("XDG_SESSION_ID")
	detectedBackend := detectSessionBackend(os.Getenv)
	if kind, err := logindSessionType(loginctl, sessionID); err == nil && kind == string(backendWayland) {
		detectedBackend = backendWayland
	}
	hasDisplay := localDisplay.MatchString(os.Getenv("DISPLAY"))
	hyprland := detectedBackend == backendWayland && hyprSocketPath() != ""
	if detectedBackend == backendX11 && !hasDisplay {
		return errors.New("start from a local X11 login session with DISPLAY set")
	}
	if hyprland && (os.Getenv("WAYLAND_DISPLAY") == "" || os.Getenv("XDG_RUNTIME_DIR") == "") {
		return errors.New("start from a local Wayland login session with WAYLAND_DISPLAY and XDG_RUNTIME_DIR set")
	}
	sessionType := "x11"
	if detectedBackend == backendWayland {
		sessionType = "wayland"
	}
	guard := &desktopGuard{id: sessionID, display: os.Getenv("DISPLAY"), loginctl: loginctl, sessionType: sessionType}
	guard.active.Store(guard.check(ctx))
	x11GuardFallback := false
	if !guard.active.Load() && detectedBackend == backendWayland && !hyprland && hasDisplay {
		guard.sessionType = "x11"
		x11GuardFallback = guard.check(ctx)
		guard.active.Store(x11GuardFallback)
	}
	if !guard.active.Load() {
		return errors.New("an active, unlocked local logind session is required")
	}
	var clipboardTool string
	if *clipboard {
		if !*input {
			return errors.New("--clipboard requires --control")
		}
		if hyprland {
			if _, err := exec.LookPath("wl-copy"); err != nil {
				return errors.New("--clipboard on Wayland requires wl-clipboard (wl-copy and wl-paste)")
			}
			if _, err := exec.LookPath("wl-paste"); err != nil {
				return errors.New("--clipboard on Wayland requires wl-clipboard (wl-copy and wl-paste)")
			}
			clipboardTool = "wl"
		} else {
			clipboardTool, err = exec.LookPath("xclip")
			if err != nil {
				return err
			}
		}
	}
	var launcher string
	if len(apps) > 0 {
		if !*input {
			return errors.New("--app requires --control")
		}
		launcher, err = exec.LookPath("gtk-launch")
		if err != nil {
			return err
		}
	}
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		return err
	}
	encoder := probeVideoEncoder(ctx, ffmpeg).withFPS(*fps)
	sessionEnv := os.Getenv
	if x11GuardFallback {
		sessionEnv = func(key string) string {
			if key == "XDG_SESSION_TYPE" {
				return "x11"
			}
			return os.Getenv(key)
		}
	}
	var backend captureBackend
	fellBackToX11, captureName := false, "hyprland"
	if hyprland {
		d, err := openBackend(true)
		if err != nil {
			return err
		}
		ready := d.unlocked() && (!*input || d.inputAvailable())
		d.close()
		if !ready {
			return errors.New("Hyprland virtual pointer and keyboard protocols are required for remote input")
		}
	} else {
		if detectSessionBackend(sessionEnv) == backendX11 {
			if err := checkX11Desktop(*input); err != nil {
				return err
			}
		}
		backend, fellBackToX11, err = chooseSessionDesktop(sessionEnv, ffmpeg, encoder, hasDisplay, nil, func() bool {
			return checkX11Desktop(*input) == nil
		})
		if err != nil {
			return err
		}
		captureName = backend.Name()
	}
	// Reject a second process before opening or creating host identity state.
	plain, err := scope.listen(plainPort)
	if err != nil {
		return err
	}
	defer plain.Close()
	encrypted, err := scope.listen(securePort)
	if err != nil {
		return err
	}
	defer encrypted.Close()
	releaseState, err := lockStateDir(*stateDir)
	if err != nil {
		return err
	}
	defer releaseState()
	store, err := loadState(*stateDir)
	if err != nil {
		return err
	}
	id, err := store.identity(*name)
	if err != nil {
		return err
	}
	tls, err := newTLSContext()
	if err != nil {
		return err
	}
	defer tls.close()
	h := &host{ctx: ctx, cancel: stop, id: id, store: store, tls: tls, net: scope, desktop: guard, ffmpeg: ffmpeg, encoder: encoder, backend: backend, input: *input, apps: apps, launcher: launcher, clipboard: clipboardTool, wayland: hyprland, allowLegacy: *allowLegacy,
		debug: &debugger{start: time.Now(), input: *input, discovery: *discovery, clipboard: *clipboard}, replay: replayCache{ids: map[string]time.Time{}}}
	if panelMode {
		h.panel = &panelOutput{sink: os.Stdout}
	}
	h.debug.add(0, "host.ready")
	h.debug.add(0, encoder.eventCode())
	if fellBackToX11 {
		h.debug.add(0, "capture.wayland_fallback_x11")
	}
	if *discovery {
		publisher, err := exec.LookPath("avahi-publish-service")
		if err != nil {
			return err
		}
		if err := h.advertise(publisher); err != nil {
			return err
		}
	}
	go guard.watch(ctx, func(ok bool) {
		if ok {
			h.debug.add(0, "desktop.available")
		} else {
			h.debug.add(0, "desktop.unavailable")
			h.mu.Lock()
			if h.live != nil {
				h.live.cancel()
			}
			h.mu.Unlock()
		}
		h.snapshotForPanel()
	}, func() {
		h.debug.add(0, "desktop.dbus_unavailable")
	})
	h.snapshotForPanel()
	fmt.Fprintf(h.logWriter(), "%s listening on %s:%d (signed signaling), :%d (TLS signaling)\nCapture backend: %s, video encoder: %s, up to %d fps\nHost fingerprint: %s\nType diagnose to export a tester report. Type quit to stop.\n",
		*name, *bind, plainPort, securePort, captureName, encoder.name, h.maxFPS(), id.peer.Fingerprint)
	go h.console(os.Stdin)
	return h.listen(plain, encrypted)
}

func main() {
	if err := run(); err != nil {
		if panelMode {
			(&panelOutput{sink: os.Stdout}).emit(fields{"type": "error", "message": err.Error()})
		}
		fmt.Fprintln(os.Stderr, "Vamp Sync:", err)
		os.Exit(1)
	}
}
