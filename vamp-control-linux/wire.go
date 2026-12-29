package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	plainSignalingPort = 9471
	tlsSignalingPort   = 9473
	defaultDataPort    = 9472
	appleEpoch         = 978307200
	signalingLimit     = 16 << 10
	wireLimit          = 1 << 20
	sealingSalt        = "vamp-hkdf-salt-v1"
	sealingInfo        = "vamp-session-token-sealing-v1"
	bundleDomain       = "vamp-host-key-bundle-v1"
	pskSalt            = "com.remotedesktop.psk.salt.v1"
	pskInfo            = "connection-encryption"
	controlTagDefault  = 0
	videoTagDefault    = 1
)

// HostCapabilityFlags values shared with Sources/SharedModels/HostCapabilities.swift.
const (
	capH264               = 1 << 1
	capMultiDisplay       = 1 << 2
	capMacClient          = 1 << 4
	capCursorlessCapture  = 1 << 15
	capDesktopControl     = 1 << 16
	capSignedKeyExchange  = 1 << 17
	clientCapabilities    = capH264 | capMultiDisplay | capMacClient | capCursorlessCapture | capDesktopControl | capSignedKeyExchange
	clientProductRoleName = "remoteControl"
)

// protocolVersion matches RemoteDesktopConstants.protocolVersion in the Swift
// apps. A newer host stays readable as long as its minimum is not above this.
const protocolVersion = 2

var invalidWire = errors.New("invalid wire message")
var uuidPattern = regexp.MustCompile(`(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
var fingerprintPattern = regexp.MustCompile(`^[a-f0-9]{64}$`)

type fields = map[string]any

func uuid() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err)
	}
	b[6], b[8] = b[6]&15|64, b[8]&63|128
	return strings.ToUpper(fmt.Sprintf("%x-%x-%x-%x-%x", b[:4], b[4:6], b[6:8], b[8:10], b[10:]))
}

// wireTime returns seconds since the Apple epoch (2001-01-01), matching
// Foundation's default Date JSON encoding.
func wireTime() float64 {
	return wireTimeAt(time.Now())
}

func wireTimeAt(t time.Time) float64 {
	return float64(t.Unix()-appleEpoch) + float64(t.Nanosecond())/1e9
}

func sameID(a, b string) bool {
	return uuidPattern.MatchString(a) && strings.EqualFold(a, b)
}

func normalizeFingerprint(fp string) string {
	return strings.ToLower(strings.TrimSpace(fp))
}

func validFingerprint(fp string) bool {
	return fingerprintPattern.MatchString(normalizeFingerprint(fp))
}

func digest(data []byte) []byte {
	sum := sha256.Sum256(data)
	return sum[:]
}

func fingerprintOf(public []byte) string { return hex.EncodeToString(digest(public)) }

type peer struct {
	ID          string `json:"id"`
	Role        string `json:"role"`
	Name        string `json:"displayName,omitempty"`
	Fingerprint string `json:"publicKeyFingerprint"`
}

type signalEnvelope struct {
	ID        string                                `json:"id"`
	Version   int                                   `json:"protocolVersion"`
	SentAt    float64                               `json:"sentAt"`
	SessionID string                                `json:"sessionID"`
	Sender    peer                                  `json:"sender"`
	Recipient *peer                                 `json:"recipient,omitempty"`
	Event     map[string]map[string]json.RawMessage `json:"event"`
}

type signalMessage struct {
	Minimum   int            `json:"minimumProtocolVersion"`
	Envelope  signalEnvelope `json:"envelope"`
	Key       []byte         `json:"senderPublicKey"`
	Signature []byte         `json:"signature"`
}

// unsignedMessage reconstructs the bytes a signer signed: the message without
// senderPublicKey/signature, serialized with sorted keys and escaped slashes to
// match Foundation's JSONEncoder(.sortedKeys).
func unsignedMessage(raw []byte) ([]byte, error) {
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.UseNumber()
	var message map[string]any
	if err := decoder.Decode(&message); err != nil {
		return nil, err
	}
	delete(message, "senderPublicKey")
	delete(message, "signature")
	var result bytes.Buffer
	encoder := json.NewEncoder(&result)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(message); err != nil {
		return nil, err
	}
	return bytes.ReplaceAll(bytes.TrimSuffix(result.Bytes(), []byte("\n")), []byte("/"), []byte(`\/`)), nil
}

func rejectDuplicateKeys(raw []byte) error {
	decoder := json.NewDecoder(bytes.NewReader(raw))
	var walk func() error
	walk = func() error {
		token, err := decoder.Token()
		if err != nil {
			return err
		}
		delim, ok := token.(json.Delim)
		if !ok {
			return nil
		}
		switch delim {
		case '{':
			seen := map[string]bool{}
			for decoder.More() {
				keyToken, err := decoder.Token()
				if err != nil {
					return err
				}
				key, _ := keyToken.(string)
				if seen[key] {
					return invalidWire
				}
				seen[key] = true
				if err := walk(); err != nil {
					return err
				}
			}
			_, err = decoder.Token()
			return err
		case '[':
			for decoder.More() {
				if err := walk(); err != nil {
					return err
				}
			}
			_, err = decoder.Token()
			return err
		}
		return nil
	}
	if err := walk(); err != nil || decoder.More() {
		return invalidWire
	}
	return nil
}

type identity struct {
	signing *ecdsa.PrivateKey
	public  []byte
	peer    peer
}

func newIdentity(displayName string) (*identity, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	public := publicKeyBytes(key)
	return &identity{
		signing: key,
		public:  public,
		peer:    peer{ID: uuid(), Role: "client", Name: displayName, Fingerprint: fingerprintOf(public)},
	}, nil
}

func publicKeyBytes(key *ecdsa.PrivateKey) []byte {
	// P-256 public point in x9.62 uncompressed form, matching CryptoKit's
	// x963Representation and the host's fingerprints.
	raw, err := key.PublicKey.ECDH()
	if err != nil {
		panic(err)
	}
	return raw.Bytes()
}

func (i *identity) signed(session, kind string, payload any) ([]byte, error) {
	message := fields{
		"minimumProtocolVersion": 1,
		"envelope": fields{
			"id": uuid(), "protocolVersion": protocolVersion, "sentAt": wireTime(), "sessionID": session,
			"sender": i.peer, "event": fields{kind: fields{"_0": payload}},
		},
	}
	raw, err := json.Marshal(message)
	if err != nil {
		return nil, err
	}
	unsigned, err := unsignedMessage(raw)
	if err != nil {
		return nil, err
	}
	signature, err := ecdsa.SignASN1(rand.Reader, i.signing, digest(unsigned))
	if err != nil {
		return nil, err
	}
	message["signature"], message["senderPublicKey"] = signature, i.public
	return json.Marshal(message)
}

type replayCache struct {
	mu  sync.Mutex
	ids map[string]time.Time
}

func (r *replayCache) admit(id string, sentAt float64) bool {
	age := wireTime() - sentAt
	if age > 30 || age < -30 {
		return false
	}
	now := time.Now()
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.ids == nil {
		r.ids = map[string]time.Time{}
	}
	for key, received := range r.ids {
		if now.Sub(received) > time.Minute {
			delete(r.ids, key)
		}
	}
	id = strings.ToUpper(id)
	if _, exists := r.ids[id]; exists || len(r.ids) >= 20_000 {
		return false
	}
	r.ids[id] = now
	return true
}

// verifySignal authenticates a host signaling message: signed by the carried
// key, whose SHA-256 matches the claimed fingerprint, addressed to us, and not
// replayed.
func verifySignal(raw []byte, ours peer) (signalEnvelope, string, error) {
	var m signalMessage
	if rejectDuplicateKeys(raw) != nil || json.Unmarshal(raw, &m) != nil {
		return m.Envelope, "", invalidWire
	}
	e := m.Envelope
	if m.Minimum < 1 || m.Minimum > protocolVersion || e.Version < 1 || e.SentAt == 0 || e.Sender.Role != "host" ||
		!uuidPattern.MatchString(e.ID) || !uuidPattern.MatchString(e.SessionID) || !uuidPattern.MatchString(e.Sender.ID) {
		return e, "", invalidWire
	}
	if e.Recipient != nil && (!sameID(e.Recipient.ID, ours.ID) || e.Recipient.Role != "client") {
		return e, "", invalidWire
	}
	derived := fingerprintOf(m.Key)
	if e.Sender.Fingerprint != "" && normalizeFingerprint(e.Sender.Fingerprint) != derived {
		return e, "", invalidWire
	}
	pub, err := ecdh.P256().NewPublicKey(m.Key)
	if err != nil {
		return e, "", invalidWire
	}
	x, y := elliptic.Unmarshal(elliptic.P256(), pub.Bytes())
	if x == nil {
		return e, "", invalidWire
	}
	key := &ecdsa.PublicKey{Curve: elliptic.P256(), X: x, Y: y}
	unsigned, err := unsignedMessage(raw)
	if err != nil || !ecdsa.VerifyASN1(key, digest(unsigned), m.Signature) {
		return e, "", invalidWire
	}
	return e, derived, nil
}

func eventBody(e signalEnvelope, kind string, dest any) error {
	body := e.Event[kind]
	if len(e.Event) != 1 || len(body) != 1 || body["_0"] == nil {
		return invalidWire
	}
	return json.Unmarshal(body["_0"], dest)
}

// ---- Host key bundle + session token sealing ----

type hostKeyBundle struct {
	SigningPublicKey      []byte `json:"signingPublicKey"`
	KeyAgreementPublicKey []byte `json:"keyAgreementPublicKey"`
	Nonce                 []byte `json:"nonce"`
	Signature             []byte `json:"signature"`
}

func bundleTranscript(signingPublicKey, keyAgreementPublicKey, nonce []byte) []byte {
	transcript := []byte(bundleDomain)
	for _, part := range [][]byte{nonce, signingPublicKey, keyAgreementPublicKey} {
		transcript = binary.BigEndian.AppendUint32(transcript, uint32(len(part)))
		transcript = append(transcript, part...)
	}
	return transcript
}

// verifyKeyBundle checks the host's signed key bundle against the nonce we
// sent. It returns the host's authenticated key-agreement key and fingerprint.
func verifyKeyBundle(b hostKeyBundle, nonce []byte) (*ecdh.PublicKey, string, error) {
	if len(nonce) < 16 || len(nonce) > 64 || !bytes.Equal(b.Nonce, nonce) {
		return nil, "", invalidWire
	}
	signingPub, err := ecdh.P256().NewPublicKey(b.SigningPublicKey)
	if err != nil {
		return nil, "", invalidWire
	}
	x, y := elliptic.Unmarshal(elliptic.P256(), signingPub.Bytes())
	if x == nil {
		return nil, "", invalidWire
	}
	key := &ecdsa.PublicKey{Curve: elliptic.P256(), X: x, Y: y}
	if !ecdsa.VerifyASN1(key, digest(bundleTranscript(b.SigningPublicKey, b.KeyAgreementPublicKey, b.Nonce)), b.Signature) {
		return nil, "", invalidWire
	}
	agreement, err := ecdh.P256().NewPublicKey(b.KeyAgreementPublicKey)
	if err != nil {
		return nil, "", invalidWire
	}
	return agreement, fingerprintOf(b.SigningPublicKey), nil
}

// sealToken performs the ECIES-style sealing the host expects in the offer:
// version 1 || ephemeral x963 public key || 12-byte nonce || ciphertext || tag.
func sealToken(token []byte, recipient *ecdh.PublicKey) ([]byte, error) {
	ephemeral, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	shared, err := ephemeral.ECDH(recipient)
	if err != nil {
		return nil, err
	}
	key, err := hkdf.Key(sha256.New, shared, []byte(sealingSalt), sealingInfo, 32)
	if err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	box := append(append([]byte{1}, ephemeral.PublicKey().Bytes()...), nonce...)
	return gcm.Seal(box, nonce, token, nil), nil
}

// ---- Data-channel control envelope ----

type control struct {
	Kind      string  `json:"kind"`
	SessionID string  `json:"sessionID,omitempty"`
	Timestamp float64 `json:"timestamp"`
	Payload   []byte  `json:"payload"`
	Counter   uint64  `json:"authCounter,omitempty"`
	Nonce     []byte  `json:"authNonce,omitempty"`
	Tag       []byte  `json:"authTag,omitempty"`
}

// appleTimestampString renders the envelope timestamp exactly as Swift's
// String(Date.timeIntervalSince1970) does for the HMAC input: the Unix-epoch
// value in shortest round-trip decimal form with a trailing ".0" for integers.
func appleTimestampString(timestamp float64) string {
	value := timestamp + appleEpoch
	stamp := strconv.FormatFloat(value, 'f', -1, 64)
	if !strings.Contains(stamp, ".") {
		stamp += ".0"
	}
	return stamp
}

func (c control) mac(token []byte) []byte {
	mac := hmac.New(sha256.New, token)
	io.WriteString(mac, c.Kind)
	io.WriteString(mac, strings.ToUpper(c.SessionID))
	io.WriteString(mac, appleTimestampString(c.Timestamp))
	mac.Write(c.Payload)
	io.WriteString(mac, strconv.FormatUint(c.Counter, 10))
	mac.Write(c.Nonce)
	return mac.Sum(nil)
}

func (c control) fresh(now float64) bool {
	age := now - c.Timestamp
	return c.Timestamp != 0 && age >= -5 && age <= 30
}

func (c control) valid(token []byte, previous uint64, now float64) bool {
	return c.fresh(now) && c.Counter > previous && c.Counter-previous <= 10_000 &&
		len(c.Nonce) == 12 && len(c.Tag) == 32 && hmac.Equal(c.Tag, c.mac(token))
}

// ---- Packet framing ----

// packet reads one framed packet: [tag?][length:4 BE][payload]. Signaling
// frames omit the tag byte; data-channel frames (control/video) include it.
func packet(r io.Reader, tagged bool, limit uint32) (byte, []byte, error) {
	var header [5]byte
	start := 0
	if !tagged {
		start = 1
	}
	if _, err := io.ReadFull(r, header[start:]); err != nil {
		return 0, nil, err
	}
	size := binary.BigEndian.Uint32(header[1:])
	if size == 0 || size > limit {
		return 0, nil, invalidWire
	}
	payload := make([]byte, size)
	_, err := io.ReadFull(r, payload)
	return header[0], payload, err
}

func sendPacket(w io.Writer, tag byte, payload []byte, tagged bool) error {
	start := 0
	if !tagged {
		start = 1
	}
	var header [5]byte
	header[0] = tag
	binary.BigEndian.PutUint32(header[1:], uint32(len(payload)))
	if _, err := w.Write(header[start:]); err != nil {
		return err
	}
	_, err := w.Write(payload)
	return err
}

// ---- Video wire format (VF v2/v3, 34-byte header) ----

type videoFrame struct {
	version   byte
	codec     byte
	key       bool
	displayID byte
	sequence  uint64
	pts       float64
	width     int
	height    int
	params    []byte
	sample    []byte
}

func parseVideoWire(data []byte) (videoFrame, error) {
	var f videoFrame
	if len(data) < 34 || data[0] != 'V' || data[1] != 'F' {
		return f, invalidWire
	}
	f.version = data[2]
	if f.version != 2 && f.version != 3 {
		return f, invalidWire
	}
	f.codec = data[3]
	f.key = data[4]&1 != 0
	f.displayID = data[6]
	f.sequence = binary.BigEndian.Uint64(data[8:16])
	f.pts = math.Float64frombits(binary.BigEndian.Uint64(data[16:24]))
	w := binary.BigEndian.Uint32(data[24:28])
	h := binary.BigEndian.Uint32(data[28:32])
	if w == 0 || h == 0 || w > 16384 || h > 16384 {
		return f, invalidWire
	}
	f.width, f.height = int(w), int(h)
	paramLen := int(binary.BigEndian.Uint16(data[32:34]))
	if len(data) < 34+paramLen {
		return f, invalidWire
	}
	f.params = data[34 : 34+paramLen]
	f.sample = data[34+paramLen:]
	return f, nil
}

// ---- Small JSON helpers for host payloads ----

type descriptor struct {
	DataPort    int              `json:"dataPort,omitempty"`
	SessionID   string           `json:"sessionID"`
	Channels    []string         `json:"channels"`
	ChannelTags map[string]uint8 `json:"channelTags,omitempty"`
}

type sessionOffer struct {
	SessionID          string  `json:"sessionID"`
	SDP                string  `json:"sdp"`
	QualityPreset      string  `json:"qualityPreset"`
	SealedSessionToken []byte  `json:"sealedSessionToken"`
	ClientCapabilities int64   `json:"clientCapabilities"`
	ClientProductRole  string  `json:"clientProductRole"`
	PreferredRange     *string `json:"preferredDynamicRange,omitempty"`
}

type sessionAnswer struct {
	SessionID         string `json:"sessionID"`
	SDP               string `json:"sdp"`
	AcceptedDisplayID string `json:"acceptedDisplayID,omitempty"`
}

type sessionReady struct {
	SessionID              string `json:"sessionID"`
	SelectedDisplayID      string `json:"selectedDisplayID,omitempty"`
	NegotiatedCapabilities struct {
		VideoCodec           string `json:"videoCodec"`
		SupportsMultiDisplay bool   `json:"supportsMultiDisplay"`
		SupportsAudio        bool   `json:"supportsAudio"`
		SupportsMacClient    bool   `json:"supportsMacClient"`
		SupportsAppStreaming bool   `json:"supportsAppStreaming"`
		SupportsHDR10        bool   `json:"supportsHDR10"`
		SupportsCursorless   bool   `json:"supportsCursorlessCapture"`
	} `json:"negotiatedCapabilities"`
	LockState string `json:"lockState,omitempty"`
}

type hostBusyMessage struct {
	HostID          string   `json:"hostID"`
	ActiveSessionID string   `json:"activeSessionID,omitempty"`
	RetryAfter      *float64 `json:"retryAfter,omitempty"`
}

type permissionBlockedMessage struct {
	SessionID          string `json:"sessionID"`
	BlockedPermissions []any  `json:"blockedPermissions"`
	Reason             string `json:"reason,omitempty"`
}

// ---- Data channel payload structs ----

type point struct {
	X float64 `json:"x"`
	Y float64 `json:"y"`
}

type size struct {
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
}

type rect struct {
	Origin point `json:"origin"`
	Size   size  `json:"size"`
}

type displayDescriptor struct {
	ID           string   `json:"id"`
	Name         string   `json:"name"`
	Frame        rect     `json:"frame"`
	VisibleFrame *rect    `json:"visibleFrame,omitempty"`
	PixelSize    size     `json:"pixelSize"`
	ScaleFactor  float64  `json:"scaleFactor"`
	RefreshRate  *float64 `json:"refreshRate,omitempty"`
	Rotation     float64  `json:"rotation"`
	IsPrimary    bool     `json:"isPrimary"`
	IsActive     bool     `json:"isActive"`
}

type displayLayout struct {
	Displays         []displayDescriptor `json:"displays"`
	PrimaryDisplayID *string             `json:"primaryDisplayID"`
	VirtualBounds    rect                `json:"virtualBounds"`
}

type displayStreamConfiguration struct {
	DisplayID          string  `json:"displayID"`
	DisplayName        string  `json:"displayName"`
	PixelWidth         float64 `json:"pixelWidth"`
	PixelHeight        float64 `json:"pixelHeight"`
	LogicalWidth       float64 `json:"logicalWidth"`
	LogicalHeight      float64 `json:"logicalHeight"`
	BackingScaleFactor float64 `json:"backingScaleFactor"`
	OriginX            float64 `json:"originX"`
	OriginY            float64 `json:"originY"`
	Rotation           float64 `json:"rotation"`
	IsMain             bool    `json:"isMain"`
	IsActive           bool    `json:"isActive"`
	StreamWidth        float64 `json:"streamWidth"`
	StreamHeight       float64 `json:"streamHeight"`
	CaptureRect        rect    `json:"captureRect"`
}

type displayConfigurationChanged struct {
	SessionID     string                     `json:"sessionID"`
	Configuration displayStreamConfiguration `json:"configuration"`
	Layout        *displayLayout             `json:"layout,omitempty"`
	Reason        string                     `json:"reason,omitempty"`
	ChangedAt     float64                    `json:"changedAt"`
}

type displayLayoutMessage struct {
	Layout displayLayout `json:"layout"`
}

type hostStatusMessage struct {
	HostID               string         `json:"hostID"`
	ConnectionState      string         `json:"connectionState"`
	ActiveSessionID      string         `json:"activeSessionID,omitempty"`
	DisplayLayout        *displayLayout `json:"displayLayout,omitempty"`
	SelectedDisplayID    string         `json:"selectedDisplayID,omitempty"`
	SessionMode          string         `json:"sessionMode,omitempty"`
	LockState            string         `json:"lockState,omitempty"`
	SupportsRemoteUnlock *bool          `json:"supportsRemoteUnlock,omitempty"`
}

type displaySwitchRequest struct {
	SessionID       string  `json:"sessionID"`
	TargetDisplayID string  `json:"targetDisplayID"`
	SenderDeviceID  string  `json:"senderDeviceID"`
	RequestedAt     float64 `json:"requestedAt"`
}

type displaySwitchResult struct {
	SessionID         string  `json:"sessionID"`
	SelectedDisplayID string  `json:"selectedDisplayID"`
	SenderDeviceID    string  `json:"senderDeviceID"`
	Status            string  `json:"status"`
	Reason            string  `json:"reason,omitempty"`
	StartedAt         float64 `json:"startedAt"`
	CompletedAt       float64 `json:"completedAt"`
}

type pingMessage struct {
	ID           string  `json:"id"`
	SentAt       float64 `json:"sentAt"`
	LossPermille *int    `json:"lossPermille,omitempty"`
}

type pongMessage struct {
	ID         string  `json:"id"`
	SentAt     float64 `json:"sentAt"`
	ReceivedAt float64 `json:"receivedAt"`
}

type qualityAdjustMessage struct {
	RequestedPreset string `json:"requestedPreset"`
	Reason          string `json:"reason"`
}

type clipboardSyncMessage struct {
	SessionID string `json:"sessionID"`
	Text      string `json:"text"`
	Source    string `json:"source"`
}

type clipboardRequestMessage struct {
	SessionID string `json:"sessionID"`
}

type errorMessage struct {
	Code          string `json:"code"`
	Message       string `json:"message"`
	IsRecoverable bool   `json:"isRecoverable"`
}

func decodeBase64(s string) ([]byte, error) {
	return base64.StdEncoding.DecodeString(s)
}
