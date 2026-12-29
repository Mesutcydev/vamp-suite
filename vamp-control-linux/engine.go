package main

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const appVersion = "0.2.0"

type connectRequest struct {
	HostID      string `json:"hostId"`
	Fingerprint string `json:"fingerprint"`
	Address     string `json:"address"`
}

type connectTarget struct {
	Address       string
	Port          int
	TLSPort       int
	HostID        string
	Name          string
	Fingerprint   string // expected fingerprint: verified (trusted) or advertised
	KeyAgreement  string // advertised base64 kapk, used only for legacy/fallback
	Trusted       *trustedHost
	FromDiscovery bool
	Quality       string
}

type engine struct {
	ctx    context.Context
	cancel context.CancelFunc
	store  *store
	hub    *hub
	disc   *discovery
	ffmpeg string

	deviceName      string
	stateDir        string
	defaultQuality  string
	ffmpegAvailable bool
	ffmpegErr       string
	openSSLHint     string

	mu            sync.Mutex
	phase         string
	errMsg        string
	pending       *pendingConfirmation
	confirmCh     chan bool
	waiting       *waitingState
	session       *session
	attemptCancel context.CancelFunc
	attemptID     int
}

func newEngine(store *store, hub *hub, stateDir string, enableDiscovery bool) *engine {
	ctx, cancel := context.WithCancel(context.Background())
	e := &engine{
		ctx: ctx, cancel: cancel, store: store, hub: hub,
		deviceName: store.identity().peer.Name, stateDir: stateDir,
		defaultQuality: "balanced", phase: "idle",
	}
	e.disc = newDiscovery(func() { go e.publish() })
	if enableDiscovery {
		e.disc.start(ctx)
	}
	if ffmpeg, err := findFFmpeg(); err == nil {
		e.ffmpeg = ffmpeg
		e.ffmpegAvailable = true
	} else {
		e.ffmpegErr = err.Error()
	}
	e.openSSLHint = opensslHint()
	e.publish() // the first window must not start from an empty state
	go e.statsLoop()
	return e
}

func (e *engine) close() {
	e.cancel()
	e.disc.stop()
	if s := e.currentSession(); s != nil {
		s.finish("")
	}
}

func (e *engine) currentSession() *session {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.session
}

func (e *engine) statsLoop() {
	tick := time.NewTicker(500 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-e.ctx.Done():
			return
		case <-tick.C:
			e.mu.Lock()
			live := e.session != nil
			e.mu.Unlock()
			if live {
				e.publish()
			}
		}
	}
}

func (e *engine) emitClipboard(text string) {
	e.hub.emit("clipboard", map[string]any{"text": text})
}

// ---- State ----

func (e *engine) publish() {
	e.hub.setState(e.buildState())
}

func (e *engine) buildState() appState {
	e.mu.Lock()
	phase := e.phase
	errMsg := e.errMsg
	pending := e.pending
	waiting := e.waiting
	current := e.session
	e.mu.Unlock()

	app := appInfo{
		Name: "Vamp Control", Version: appVersion, DeviceName: e.deviceName,
		Fingerprint: e.store.identity().peer.Fingerprint, OpenSSL: e.openSSLHint,
	}
	state := appState{
		App: app, Phase: phase, Error: errMsg,
		PendingConfirmation: pending, Waiting: waiting,
		DiscoveryEnabled: e.disc.isEnabled(), FFmpegAvailable: e.ffmpegAvailable,
		StateDir: e.stateDir,
		Hosts:    e.hostViews(),
		Trusted:  e.store.trustedHosts(),
	}
	if current != nil {
		state.Session = current.view()
	}
	if state.Trusted == nil {
		state.Trusted = []trustedHost{}
	}
	if state.Hosts == nil {
		state.Hosts = []hostView{}
	}
	return state
}

func (e *engine) hostViews() []hostView {
	discovered := e.disc.hostsList()
	trusted := e.store.trustedHosts()
	trustedByFP := map[string]trustedHost{}
	trustedByID := map[string]trustedHost{}
	for _, h := range trusted {
		trustedByFP[normalizeFingerprint(h.Fingerprint)] = h
		trustedByID[strings.ToUpper(h.ID)] = h
	}
	views := map[string]*hostView{}
	var order []string
	add := func(key string, v *hostView) {
		if existing, ok := views[key]; ok {
			mergeHostView(existing, v)
			return
		}
		views[key] = v
		order = append(order, key)
	}
	for _, d := range discovered {
		fp := normalizeFingerprint(d.Fingerprint)
		key := "addr:" + d.Instance
		if validFingerprint(fp) {
			key = "fp:" + fp
		} else if uuidPattern.MatchString(d.HostID) {
			key = "id:" + strings.ToUpper(d.HostID)
		}
		_, isTrusted := trustedByFP[fp]
		v := &hostView{
			ID: d.HostID, Name: d.Name, Fingerprint: fp, Address: d.Address,
			Addresses: d.Addresses, Port: d.Port, TLSPort: d.TLSPort,
			AppVersion: d.AppVersion, Codecs: d.Codecs, Caps: d.Caps,
			Tailscale: d.TailscaleIP != "", Discovered: true, Trusted: isTrusted,
			LastSeen: d.LastSeen.UnixMilli(),
		}
		add(key, v)
	}
	for _, t := range trusted {
		fp := normalizeFingerprint(t.Fingerprint)
		var existing *hostView
		if v, ok := views["fp:"+fp]; ok {
			existing = v
		} else if v, ok := views["id:"+strings.ToUpper(t.ID)]; ok {
			existing = v
		}
		if existing != nil {
			existing.Trusted = true
			if existing.Name == "" {
				existing.Name = t.Name
			}
			if existing.Address == "" {
				existing.Address = t.Address
			}
			if existing.Port == 0 {
				existing.Port = t.Port
			}
			if existing.TLSPort == 0 {
				existing.TLSPort = t.TLSPort
			}
			existing.Fingerprint = fp
			existing.ID = t.ID
			continue
		}
		view := &hostView{
			ID: t.ID, Name: t.Name, Fingerprint: fp, Address: t.Address,
			Port: t.Port, TLSPort: t.TLSPort, Trusted: true, Discovered: false,
			LastSeen: int64((t.LastUsed + 978307200) * 1000), // stored in seconds since 2001
		}
		add("fp:"+fp, view)
	}
	out := make([]hostView, 0, len(order))
	for _, key := range order {
		out = append(out, *views[key])
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Discovered != out[j].Discovered {
			return out[i].Discovered
		}
		if out[i].Trusted != out[j].Trusted {
			return out[i].Trusted
		}
		return strings.ToLower(out[i].Name) < strings.ToLower(out[j].Name)
	})
	return out
}

func mergeHostView(dst, src *hostView) {
	if dst.Name == "" {
		dst.Name = src.Name
	}
	if dst.ID == "" {
		dst.ID = src.ID
	}
	if dst.Fingerprint == "" {
		dst.Fingerprint = src.Fingerprint
	}
	if dst.Address == "" {
		dst.Address = src.Address
	}
	if len(dst.Addresses) == 0 {
		dst.Addresses = src.Addresses
	}
	if dst.Port == 0 {
		dst.Port = src.Port
	}
	if dst.TLSPort == 0 {
		dst.TLSPort = src.TLSPort
	}
	if dst.AppVersion == "" {
		dst.AppVersion = src.AppVersion
	}
	if dst.Codecs == "" {
		dst.Codecs = src.Codecs
	}
	if len(dst.Caps) == 0 {
		dst.Caps = src.Caps
	}
	if dst.LastSeen == 0 {
		dst.LastSeen = src.LastSeen
	}
	dst.Discovered = dst.Discovered || src.Discovered
	dst.Trusted = dst.Trusted || src.Trusted
}

// ---- Target resolution ----

func parseAddress(input string) (string, int, error) {
	input = strings.TrimSpace(input)
	if input == "" {
		return "", 0, errors.New("Enter a Mac's IP address or hostname")
	}
	if strings.HasPrefix(input, "vamp://") {
		input = strings.TrimPrefix(input, "vamp://")
	}
	if host, portText, err := net.SplitHostPort(input); err == nil {
		port, convErr := strconv.Atoi(portText)
		if convErr != nil || port <= 0 || port > 65535 {
			return "", 0, errors.New("Enter a valid port")
		}
		if host == "" {
			return "", 0, errors.New("Enter a Mac's IP address or hostname")
		}
		return host, port, nil
	}
	// Bare hostname or IPv4/IPv6 literal without a port.
	if strings.Contains(input, ":") && !strings.HasPrefix(input, "[") {
		// Could be an unbracketed IPv6 literal; validate as an IP.
		if net.ParseIP(input) != nil {
			return input, plainSignalingPort, nil
		}
	}
	if strings.ContainsAny(input, " \t\r\n/") {
		return "", 0, errors.New("Enter an address like 192.168.1.20:9471")
	}
	return input, plainSignalingPort, nil
}

func (e *engine) resolveTarget(req connectRequest) (connectTarget, error) {
	discovered := e.disc.hostsList()
	findDiscovered := func(match func(discoveredHost) bool) *discoveredHost {
		for i := range discovered {
			if match(discovered[i]) {
				return &discovered[i]
			}
		}
		return nil
	}
	var target connectTarget
	reqFP := normalizeFingerprint(req.Fingerprint)
	trusted := e.store.trustedHost(reqFP)
	if trusted == nil {
		if t := e.store.trustedHosts(); len(t) > 0 && req.HostID != "" {
			for i := range t {
				if strings.EqualFold(t[i].ID, req.HostID) {
					trusted = &t[i]
					break
				}
			}
		}
	}

	if strings.TrimSpace(req.Address) != "" {
		address, port, err := parseAddress(req.Address)
		if err != nil {
			return target, err
		}
		target = connectTarget{Address: address, Port: port, Name: address, Quality: e.defaultQuality}
		// Match a discovered host by name, address, or host target so a typed
		// MagicDNS name still inherits the advertised fingerprint and TLS port.
		lower := strings.ToLower(address)
		if d := findDiscovered(func(h discoveredHost) bool {
			return strings.ToLower(h.Name) == lower || strings.ToLower(h.Host) == lower ||
				strings.ToLower(strings.TrimSuffix(h.Host, ".local")) == lower ||
				strings.ToLower(h.Address) == lower || strings.ToLower(h.Instance) == lower ||
				strings.ToLower(strings.Split(h.Instance, ".")[0]) == lower
		}); d != nil {
			target.Address = d.Address
			if target.Address == "" {
				target.Address = address
			}
			if port == plainSignalingPort && d.Port > 0 {
				target.Port = d.Port
			}
			target.TLSPort = d.TLSPort
			target.HostID = d.HostID
			target.Name = d.Name
			target.Fingerprint = d.Fingerprint
			target.KeyAgreement = d.KeyAgreement
			target.FromDiscovery = true
		}
		if t := e.matchTrusted(trusted, target.Fingerprint, target.HostID); t != nil {
			trusted = t
		}
		if trusted != nil {
			target.Trusted = trusted
			target.Fingerprint = trusted.Fingerprint
			target.HostID = trusted.ID
			target.Name = trusted.Name
			if target.TLSPort == 0 {
				target.TLSPort = trusted.TLSPort
			}
			if trusted.Address != "" && target.FromDiscovery == false {
				target.Address = trusted.Address
			}
		}
		if trusted != nil && validQualityPreset(trusted.Quality) {
			target.Quality = trusted.Quality
		}
		if !validFingerprint(target.Fingerprint) {
			target.Fingerprint = ""
		}
		return target, nil
	}

	// Pick from the discovered/trusted lists.
	var d *discoveredHost
	if reqFP != "" || req.HostID != "" {
		d = findDiscovered(func(h discoveredHost) bool {
			return (reqFP != "" && normalizeFingerprint(h.Fingerprint) == reqFP) ||
				(req.HostID != "" && strings.EqualFold(h.HostID, req.HostID))
		})
	}
	if strings.TrimSpace(req.HostID) == "" && strings.TrimSpace(req.Fingerprint) == "" {
		return target, errors.New("Choose a Mac or enter its address")
	}
	if d == nil && trusted == nil {
		return target, errors.New("That Mac is no longer available. Refresh and try again")
	}
	target.FromDiscovery = d != nil
	if d != nil {
		target.Address = d.Address
		target.Port = d.Port
		target.TLSPort = d.TLSPort
		target.HostID = d.HostID
		target.Name = d.Name
		target.Fingerprint = d.Fingerprint
		target.KeyAgreement = d.KeyAgreement
	}
	if trusted != nil {
		target.Trusted = trusted
		target.Fingerprint = trusted.Fingerprint
		target.HostID = trusted.ID
		if target.Name == "" {
			target.Name = trusted.Name
		}
		if target.Address == "" {
			target.Address = trusted.Address
		}
		if target.Port == 0 {
			target.Port = trusted.Port
		}
		if target.TLSPort == 0 {
			target.TLSPort = trusted.TLSPort
		}
	}
	if target.Port == 0 {
		target.Port = plainSignalingPort
	}
	if target.Name == "" {
		target.Name = target.Address
	}
	if target.Address == "" {
		return target, errors.New("That Mac has no saved address. Add it by IP address")
	}
	if !validFingerprint(target.Fingerprint) {
		target.Fingerprint = ""
	}
	if trusted != nil && validQualityPreset(trusted.Quality) {
		target.Quality = trusted.Quality
	} else {
		target.Quality = e.defaultQuality
	}
	return target, nil
}

func (e *engine) matchTrusted(current *trustedHost, fp, id string) *trustedHost {
	if current != nil {
		return current
	}
	if validFingerprint(fp) {
		if t := e.store.trustedHost(fp); t != nil {
			return t
		}
	}
	if uuidPattern.MatchString(id) {
		for _, t := range e.store.trustedHosts() {
			if strings.EqualFold(t.ID, id) {
				copy := t
				return &copy
			}
		}
	}
	return nil
}

// ---- Connection lifecycle ----

func (e *engine) Connect(req connectRequest) error {
	e.mu.Lock()
	if e.session != nil {
		e.mu.Unlock()
		return errors.New("Disconnect from the current Mac first")
	}
	if e.phase != "idle" && e.phase != "error" {
		e.mu.Unlock()
		return errors.New("A connection is already in progress")
	}
	e.mu.Unlock()

	target, err := e.resolveTarget(req)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(e.ctx)
	e.mu.Lock()
	e.attemptID++
	id := e.attemptID
	e.attemptCancel = cancel
	e.phase = "connecting"
	e.errMsg = ""
	e.pending = nil
	e.waiting = nil
	e.mu.Unlock()
	e.publish()
	go e.runConnect(ctx, id, target)
	return nil
}

func (e *engine) Cancel() {
	e.mu.Lock()
	cancel := e.attemptCancel
	wasPending := e.pending != nil
	ch := e.confirmCh
	e.attemptCancel = nil
	if wasPending {
		e.pending = nil
		e.confirmCh = nil
		e.phase = "idle"
		e.waiting = nil
	}
	if e.session == nil && cancel != nil {
		e.phase = "idle"
		e.waiting = nil
	}
	e.errMsg = ""
	e.mu.Unlock()
	if wasPending && ch != nil {
		select {
		case ch <- false:
		default:
		}
	}
	if cancel != nil {
		cancel()
	}
	e.publish()
}

func (e *engine) Disconnect() {
	s := e.currentSession()
	e.mu.Lock()
	wasError := e.phase == "error"
	if s == nil {
		e.phase = "idle"
		e.errMsg = ""
		e.pending = nil
		e.waiting = nil
	}
	e.mu.Unlock()
	if s != nil {
		s.close("")
	} else if wasError {
		e.publish()
	}
}

func (e *engine) ConfirmHost(accept bool) {
	e.mu.Lock()
	ch := e.confirmCh
	e.confirmCh = nil
	if !accept && e.pending != nil {
		e.pending = nil
		e.phase = "idle"
		e.errMsg = ""
	}
	e.mu.Unlock()
	if ch != nil {
		select {
		case ch <- accept:
		default:
		}
	}
	if !accept {
		e.publish()
	}
}

func (e *engine) Forget(fingerprint string) error {
	if e.currentSession() != nil {
		return errors.New("Disconnect before forgetting a Mac")
	}
	if err := e.store.forgetHost(fingerprint); err != nil {
		return err
	}
	e.publish()
	return nil
}

func (e *engine) sessionEnded(s *session, reason string) {
	e.mu.Lock()
	if e.session == s {
		e.session = nil
		if reason != "" {
			e.phase = "error"
			e.errMsg = reason
		} else {
			e.phase = "idle"
			e.errMsg = ""
		}
		e.waiting = nil
		e.pending = nil
		e.attemptCancel = nil
	}
	e.mu.Unlock()
	e.hub.clearFrames()
	e.hub.resetFrameStats()
	e.publish()
}

func (e *engine) attemptActive(id int) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.attemptID == id
}

func (e *engine) setAttemptError(id int, message string) {
	e.mu.Lock()
	if e.attemptID != id || e.session != nil {
		e.mu.Unlock()
		return
	}
	e.phase = "error"
	e.errMsg = message
	e.pending = nil
	e.waiting = nil
	e.confirmCh = nil
	e.attemptCancel = nil
	e.mu.Unlock()
	e.publish()
}

func (e *engine) clearAttempt(id int) {
	e.mu.Lock()
	if e.attemptID == id && e.session == nil {
		e.phase = "idle"
		e.errMsg = ""
		e.pending = nil
		e.waiting = nil
		e.confirmCh = nil
		e.attemptCancel = nil
	}
	e.mu.Unlock()
	e.publish()
}

func (e *engine) setPhase(id int, phase string) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.attemptID != id {
		return false
	}
	e.phase = phase
	return true
}

// runConnect performs the signaling handshake, host key verification, pairing
// offer, and data-channel setup. Every failure path produces a specific
// user-facing message mirrored from the macOS client's guidance.
func (e *engine) runConnect(ctx context.Context, attempt int, target connectTarget) {
	fail := func(message string) { e.setAttemptError(attempt, message) }
	hostName := target.Name
	if hostName == "" {
		hostName = "the Mac"
	}
	trustedBefore := target.Trusted
	senderHostID := strings.ToUpper(target.HostID)
	senderHostName := ""

	// 1. Signaling connection: TLS-PSK on 9473 when a fingerprint is known
	// and the host is discovered/trusted; plaintext 9471 only for a manually
	// typed first contact with no fingerprint.
	var conn streamConn
	var tlsUsed bool
	fp := normalizeFingerprint(target.Fingerprint)
	if validFingerprint(fp) && (target.FromDiscovery || target.Trusted != nil || target.TLSPort > 0) {
		tlsPort := target.TLSPort
		if tlsPort == 0 {
			tlsPort = tlsSignalingPort
		}
		pskConn, err := dialPSK(ctx, target.Address, tlsPort, "remotedesktop", pskKeyFromFingerprint(fp))
		if err != nil {
			fail("Secure connection to the Mac failed. Make sure Vamp Sync is open and up to date on that Mac, then try again.")
			return
		}
		conn = pskConn
		tlsUsed = true
	} else {
		plain, err := dialPlain(ctx, target.Address, target.Port, 6*time.Second)
		if err != nil {
			fail(fmt.Sprintf("Could not reach %s. Make sure Vamp Sync is running and that the firewall allows port %d.", hostName, target.Port))
			return
		}
		conn = plain
	}
	stopClose := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stopClose()
	defer func() {
		// Keep the signaling socket alive through the session? Only the
		// initial exchange needs it; spawning the data channel continues
		// independently. Closing here keeps no idle socket open.
		if e.currentSession() == nil {
			_ = conn.Close()
		}
	}()

	replay := &replayCache{}
	ours := e.store.identity().peer
	readUntil := func(deadline time.Time, handle func(signalEnvelope, string) (bool, error)) error {
		for {
			_ = conn.SetReadDeadline(deadline)
			_, data, err := packet(conn, false, signalingLimit)
			if err != nil {
				return err
			}
			env, senderFP, err := verifySignal(data, ours)
			if err != nil {
				return errInvalidSignal
			}
			if !replay.admit(env.ID, env.SentAt) {
				continue
			}
			if done, herr := handle(env, senderFP); herr != nil {
				return herr
			} else if done {
				return nil
			}
		}
	}

	// 2. Signed host key bundle exchange.
	sessionID := uuid()
	nonce := make([]byte, 32)
	if _, err := rand.Read(nonce); err != nil {
		fail("Could not start a secure connection.")
		return
	}
	keyReq, err := e.store.identity().signed(sessionID, "hostKeyRequest", fields{"nonce": nonce})
	if err != nil {
		fail("Could not start a secure connection.")
		return
	}
	_ = conn.SetDeadline(time.Now().Add(6 * time.Second))
	if err := sendPacket(conn, 0, keyReq, false); err != nil {
		fail(fmt.Sprintf("Could not reach %s. Make sure Vamp Sync is running and that the firewall allows port 9471.", hostName))
		return
	}
	bundleTimeout := 4 * time.Second
	if trustedBefore != nil && trustedBefore.RequiresSignedKeyExchange {
		bundleTimeout = 10 * time.Second
	}
	var bundle *hostKeyBundle
	var bundleFingerprint string
	var agreement *ecdh.PublicKey
	bundleDeadline := time.Now().Add(bundleTimeout)
	readErr := readUntil(bundleDeadline, func(env signalEnvelope, senderFP string) (bool, error) {
		var b hostKeyBundle
		if eventBody(env, "hostKeyBundle", &b) != nil {
			return false, nil
		}
		key, fingerprint, verr := verifyKeyBundle(b, nonce)
		if verr != nil {
			return true, errInvalidBundle
		}
		// The signing key that produced the bundle must be the same key that
		// signed the signaling envelope carrying it.
		if senderFP != "" && senderFP != fingerprint {
			return true, errInvalidBundle
		}
		if uuidPattern.MatchString(env.Sender.ID) {
			senderHostID = strings.ToUpper(env.Sender.ID)
		}
		if env.Sender.Name != "" {
			senderHostName = env.Sender.Name
		}
		bundle = &b
		bundleFingerprint = fingerprint
		agreement = key
		return true, nil
	})
	if readErr != nil && !errors.Is(readErr, errInvalidBundle) && !isTimeout(readErr) && !errors.Is(readErr, net.ErrClosed) {
		// A clean timeout means the host predates the signed key exchange;
		// other errors mean the signaling connection broke.
		if !isTimeout(readErr) {
			fail(fmt.Sprintf("Vamp Sync on %s ended the connection before it could be verified. Check that it is up to date, then try again.", hostName))
			return
		}
	}
	if errors.Is(readErr, errInvalidBundle) {
		fail("The Mac's security information could not be verified. Make sure Vamp Sync is up to date, then try again.")
		return
	}

	verifiedFingerprint := ""
	if bundle != nil {
		verifiedFingerprint = bundleFingerprint
		if trustedBefore != nil {
			if normalizeFingerprint(trustedBefore.Fingerprint) != verifiedFingerprint {
				fail("This Mac's identity changed since you last connected. If you reinstalled the Mac host, forget this Mac and reconnect; otherwise don't proceed.")
				return
			}
		} else if validFingerprint(fp) && fp != verifiedFingerprint {
			// The advertised fingerprint (or one learned before) disagrees with
			// the signed bundle. Never adopt a different identity silently.
			fail("This Mac's identity changed since you last connected. If you reinstalled the Mac host, forget this Mac and reconnect; otherwise don't proceed.")
			return
		}
	} else {
		// No signed key bundle.
		if trustedBefore != nil && trustedBefore.RequiresSignedKeyExchange {
			fail("This Mac used a verified connection before but didn't offer one now, so the connection was stopped. Check that Vamp Sync is open and up to date. If you reinstalled an older Vamp Sync, forget this Mac and pair again.")
			return
		}
		if trustedBefore == nil {
			fail(fmt.Sprintf("Vamp Sync on %s could not prove its identity. Update Vamp Sync on that Mac, then try again.", hostName))
			return
		}
		// A known host that never completed the signed exchange can only be
		// sealed with its advertised key-agreement key, if one exists.
		if target.KeyAgreement != "" {
			raw, derr := base64.StdEncoding.DecodeString(target.KeyAgreement)
			if derr == nil {
				if key, kerr := ecdh.P256().NewPublicKey(raw); kerr == nil {
					agreement = key
					verifiedFingerprint = normalizeFingerprint(target.Fingerprint)
				}
			}
		}
		if agreement == nil {
			fail(fmt.Sprintf("Vamp Sync on %s could not prove its identity. Update Vamp Sync on that Mac, then try again.", hostName))
			return
		}
	}

	// 3. First contact: the user must compare the verified fingerprint with the
	// one Vamp Sync shows on the Mac before anything secret is sent.
	if senderHostName != "" && (hostName == target.Address || hostName == "" || hostName == "the Mac") {
		hostName = senderHostName
	}
	wasTrusted := trustedBefore != nil
	if !wasTrusted {
		confirmCh := make(chan bool, 1)
		e.mu.Lock()
		if e.attemptID != attempt {
			e.mu.Unlock()
			return
		}
		e.pending = &pendingConfirmation{HostName: hostName, Fingerprint: verifiedFingerprint}
		e.confirmCh = confirmCh
		e.phase = "verifying"
		e.waiting = nil
		e.mu.Unlock()
		e.publish()
		select {
		case <-ctx.Done():
			return
		case accepted := <-confirmCh:
			if !accepted {
				return
			}
		}
		e.mu.Lock()
		if e.attemptID != attempt {
			e.mu.Unlock()
			return
		}
		e.pending = nil
		e.phase = "connecting"
		e.mu.Unlock()
		// Remember the verified host identity before the pairing offer goes out
		// so reconnects never have to re-confirm it.
		record := trustedHost{
			ID: senderHostID, Name: hostName, Fingerprint: verifiedFingerprint,
			Address: target.Address, Port: target.Port, TLSPort: target.TLSPort,
			RequiresSignedKeyExchange: bundle != nil, Quality: target.Quality,
		}
		if uuidPattern.MatchString(record.ID) {
			_ = e.store.rememberHost(record)
		}
		if bundle != nil {
			e.store.markSignedKeyExchange(verifiedFingerprint)
		}
		e.publish()
	}

	// 4. Offer: sealed session token, desktop-control capabilities.
	token := make([]byte, 32)
	if _, err := rand.Read(token); err != nil {
		fail("Could not start a secure session.")
		return
	}
	sealed, err := sealToken(token, agreement)
	if err != nil {
		fail("Could not secure the connection to the Mac. Try again.")
		return
	}
	quality := target.Quality
	if !validQualityPreset(quality) {
		quality = "balanced"
	}
	sdpJSON, _ := json.Marshal(descriptor{SessionID: sessionID, Channels: []string{}})
	offer := sessionOffer{
		SessionID: sessionID, SDP: string(sdpJSON), QualityPreset: quality,
		SealedSessionToken: sealed, ClientCapabilities: clientCapabilities,
		ClientProductRole: clientProductRoleName,
	}
	offerMsg, err := e.store.identity().signed(sessionID, "offer", offer)
	if err != nil {
		fail("Could not start a secure session.")
		return
	}
	_ = conn.SetDeadline(time.Now().Add(6 * time.Second))
	if err := sendPacket(conn, 0, offerMsg, false); err != nil {
		fail(fmt.Sprintf("Vamp Sync on %s ended the connection before the session could start.", hostName))
		return
	}

	e.mu.Lock()
	if e.attemptID != attempt {
		e.mu.Unlock()
		return
	}
	e.phase = "waiting_approval"
	e.waiting = &waitingState{
		HostName: hostName, DeviceName: e.deviceName,
		Fingerprint: e.store.identity().peer.Fingerprint, ShowFingerprint: true,
	}
	e.mu.Unlock()
	e.publish()

	// 5. Wait for answer + sessionReady (host prompts its user to approve).
	deadline := time.Now().Add(70 * time.Second)
	if wasTrusted {
		deadline = time.Now().Add(20 * time.Second)
	}
	var answer *sessionAnswer
	var data descriptor
	var ready *sessionReady
	gotAnswer := false
	readErr = readUntil(deadline, func(env signalEnvelope, senderFP string) (bool, error) {
		// The answer and sessionReady must come from the same host key that
		// signed the verified bundle (or the pinned trusted fingerprint).
		expected := verifiedFingerprint
		if expected != "" && senderFP != "" && senderFP != expected {
			return true, errInvalidSignal
		}
		if env.SessionID != "" && !sameID(env.SessionID, sessionID) {
			return false, nil
		}
		// An answer's sender is the host even if no bundle was requested.
		if uuidPattern.MatchString(env.Sender.ID) {
			senderHostID = strings.ToUpper(env.Sender.ID)
		}
		if env.Sender.Name != "" && senderHostName == "" {
			senderHostName = env.Sender.Name
		}
		switch {
		case env.Event["answer"] != nil:
			var a sessionAnswer
			if eventBody(env, "answer", &a) != nil {
				return false, nil
			}
			var desc descriptor
			if json.Unmarshal([]byte(a.SDP), &desc) != nil {
				return true, errInvalidSignal
			}
			if desc.DataPort == 0 {
				desc.DataPort = defaultDataPort
			}
			answer = &a
			data = desc
			gotAnswer = true
			return false, nil
		case env.Event["sessionReady"] != nil:
			var r sessionReady
			if eventBody(env, "sessionReady", &r) != nil {
				return false, nil
			}
			ready = &r
			return true, nil
		case env.Event["hostBusy"] != nil:
			return true, errHostBusy
		case env.Event["permissionBlocked"] != nil:
			var p permissionBlockedMessage
			_ = eventBody(env, "permissionBlocked", &p)
			switch p.Reason {
			case "terminalOnlyHost":
				return true, errTerminalOnly
			case "captureFailure":
				return true, errCaptureFailure
			default:
				return true, errPermissionBlocked
			}
		default:
			// displayLayoutChanged / streamRestartRequired / reconnecting and
			// other signed events are not part of the initial negotiation.
			return false, nil
		}
	})
	switch {
	case errors.Is(readErr, errHostBusy):
		fail("This Mac is already in a session with another device. Close that session or try again shortly.")
		return
	case errors.Is(readErr, errTerminalOnly):
		fail("This Mac accepts Vamp Terminal clients only.")
		return
	case errors.Is(readErr, errCaptureFailure):
		fail(fmt.Sprintf("Vamp Sync on %s couldn't start screen capture. Check that Screen Recording is allowed for Vamp Sync, then try again.", hostName))
		return
	case errors.Is(readErr, errPermissionBlocked):
		fail(fmt.Sprintf("Vamp Sync needs Screen Recording permission on %s. Allow it in System Settings, then try again.", hostName))
		return
	case errors.Is(readErr, errInvalidSignal):
		fail(fmt.Sprintf("Vamp Sync on %s sent an invalid response. Make sure it is up to date, then try again.", hostName))
		return
	case readErr != nil:
		if isTimeout(readErr) {
			if gotAnswer {
				fail("The Mac did not finish starting the screen stream. Make sure the Mac is awake and unlocked, then try again.")
			} else if !wasTrusted {
				fail(fmt.Sprintf("The Mac didn't approve this device. Open Vamp Sync on %s, check that the codes match, and approve it.", hostName))
			} else {
				fail("No answer from the Mac. Make sure Vamp Sync is running and that your firewall isn't blocking it.")
			}
			return
		}
		if ctx.Err() != nil {
			e.clearAttempt(attempt)
			return
		}
		if gotAnswer {
			fail("The Mac closed the connection before the screen started.")
		} else if !wasTrusted {
			fail(fmt.Sprintf("Vamp Sync on %s ended the connection before approval. Approve this device on the Mac, then try again.", hostName))
		} else {
			fail(fmt.Sprintf("Vamp Sync on %s ended the connection. Make sure it is running and up to date, then try again.", hostName))
		}
		return
	}
	if answer == nil || ready == nil {
		fail("The Mac did not finish negotiation. Try again.")
		return
	}
	_ = tlsUsed

	// 6. Open the encrypted data channel on the host's data port.
	dataPort := data.DataPort
	if dataPort <= 0 {
		dataPort = defaultDataPort
	}
	controlTag := byte(controlTagDefault)
	videoTag := byte(videoTagDefault)
	if t, ok := data.ChannelTags["control"]; ok {
		controlTag = t
	}
	if t, ok := data.ChannelTags["video"]; ok {
		videoTag = t
	}
	if !e.setPhase(attempt, "connecting_data") {
		return
	}
	e.publish()
	dataConn, err := dialPSK(ctx, target.Address, dataPort, "vamp-data-channel-v1", token)
	if err != nil {
		fail("Could not open the secure screen channel.")
		return
	}

	hostID := senderHostID
	if hostID == "" {
		hostID = strings.ToUpper(target.HostID)
	}
	if senderHostName != "" && hostName != senderHostName && (hostName == target.Address || hostName == "" || hostName == "the Mac") {
		hostName = senderHostName
	}
	sess, err := newSession(e, e.ctx, sessionID, dataConn, token, controlTag, videoTag, hostName, verifiedFingerprint, hostID, quality)
	if err != nil {
		_ = dataConn.Close()
		fail("Video decoder could not start. " + err.Error())
		return
	}
	sess.signalConn = conn
	sess.cursorless = ready != nil && ready.NegotiatedCapabilities.SupportsCursorless
	e.hub.clearFrames()
	e.hub.resetFrameStats()
	sess.sendControlAuth()
	sess.start()

	e.mu.Lock()
	if e.attemptID != attempt {
		e.mu.Unlock()
		sess.finish("")
		return
	}
	e.session = sess
	e.phase = "connected"
	e.errMsg = ""
	e.pending = nil
	e.waiting = nil
	e.attemptCancel = nil
	e.mu.Unlock()

	if validFingerprint(verifiedFingerprint) {
		tlsPort := target.TLSPort
		if tlsUsed && tlsPort == 0 {
			tlsPort = tlsSignalingPort
		}
		e.store.touchHost(verifiedFingerprint, target.Address, target.Port, tlsPort, quality)
		if bundle != nil {
			e.store.markSignedKeyExchange(verifiedFingerprint)
		}
		// Ensure the verified host is remembered (covers hosts confirmed in a
		// previous session where the record was pruned).
		if e.store.trustedHost(verifiedFingerprint) == nil && uuidPattern.MatchString(hostID) {
			_ = e.store.rememberHost(trustedHost{
				ID: hostID, Name: hostName, Fingerprint: verifiedFingerprint,
				Address: target.Address, Port: target.Port, TLSPort: tlsPort,
				RequiresSignedKeyExchange: bundle != nil, Quality: quality, LastUsed: wireTime(),
			})
		}
	}
	e.publish()

	// Keep the attempt goroutine alive for the life of the session so its
	// cleanup path shares one lifetime with the data channel.
	<-sess.done
}

var (
	errInvalidSignal     = errors.New("invalid signaling message")
	errInvalidBundle     = errors.New("invalid host key bundle")
	errHostBusy          = errors.New("host busy")
	errTerminalOnly      = errors.New("terminal-only host")
	errCaptureFailure    = errors.New("capture failure")
	errPermissionBlocked = errors.New("permission blocked")
)

func isTimeout(err error) bool {
	var ne net.Error
	return errors.As(err, &ne) && ne.Timeout()
}

// ---- Session command surfaces ----

func (e *engine) SetQuality(preset string) error {
	s := e.currentSession()
	if s == nil {
		return errors.New("Not connected")
	}
	if !validQualityPreset(preset) {
		return errors.New("Unknown quality preset")
	}
	s.setQuality(preset)
	return nil
}

func (e *engine) SetViewOnly(viewOnly bool) error {
	s := e.currentSession()
	if s == nil {
		return errors.New("Not connected")
	}
	s.setViewOnly(viewOnly)
	return nil
}

func (e *engine) SwitchDisplay(id string) error {
	s := e.currentSession()
	if s == nil {
		return errors.New("Not connected")
	}
	return s.switchDisplay(id)
}

func (e *engine) SendInputCommand(rawInput inputRequest) error {
	s := e.currentSession()
	if s == nil {
		return errors.New("Not connected")
	}
	command, err := buildInputCommand(rawInput)
	if err != nil {
		return err
	}
	return s.sendInput(command)
}

func (e *engine) SendKey(keyCode int, action string, modifiers int) error {
	s := e.currentSession()
	if s == nil {
		return errors.New("Not connected")
	}
	if keyCode < 0 || keyCode > 127 || (action != "down" && action != "up") {
		return errors.New("invalid key")
	}
	return s.sendInput(fields{"key": fields{"_0": fields{"keyCode": keyCode, "action": action, "modifiers": modifiers}}})
}

func (e *engine) SendText(text string) error {
	s := e.currentSession()
	if s == nil {
		return errors.New("Not connected")
	}
	if text == "" || len(text) > 4096 {
		return errors.New("invalid text")
	}
	return s.sendInput(fields{"text": fields{"_0": fields{"text": text}}})
}

func (e *engine) SendClipboard(text string) error {
	s := e.currentSession()
	if s == nil {
		return errors.New("Not connected")
	}
	if len(text) > 65_536 {
		return errors.New("clipboard text too large")
	}
	s.sendClipboard(text)
	return nil
}

func (e *engine) RequestClipboard() error {
	s := e.currentSession()
	if s == nil {
		return errors.New("Not connected")
	}
	s.requestClipboard()
	return nil
}

func (e *engine) RequestKeyframe() error {
	s := e.currentSession()
	if s == nil {
		return errors.New("Not connected")
	}
	return s.requestKeyframe()
}
