package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"net"
	"path/filepath"
	"testing"
	"time"
)

func testOffer(t *testing.T, caps int, role string, sealed, plaintext []byte) sessionOffer {
	t.Helper()
	sdp, _ := json.Marshal(descriptor{SessionID: uuid(), Channels: []string{}})
	offer := sessionOffer{
		SessionID: uuid(), SDP: string(sdp), QualityPreset: "balanced",
		ClientCapabilities: caps, ClientProductRole: role,
	}
	if sealed != nil {
		offer.SealedSessionToken = sealed
	}
	if plaintext != nil {
		text := hex.EncodeToString(plaintext)
		offer.SessionToken = &text
	}
	return offer
}

func TestSessionOfferAndLegacyTokenPolicy(t *testing.T) {
	store, err := loadState(filepath.Join(t.TempDir(), "host"))
	if err != nil {
		t.Fatal(err)
	}
	hostID, err := store.identity("Host")
	if err != nil {
		t.Fatal(err)
	}
	token := make([]byte, 32)
	rand.Read(token)
	sealed := sealForTest(t, hostID.agreement.PublicKey(), token)
	signedCaps := 1<<1 | 1<<17
	legacyCaps := 1 << 1

	sealedOffer := testOffer(t, signedCaps, "remoteControl", sealed, nil)
	if !sealedOffer.valid() {
		t.Fatal("valid sealed signed offer rejected")
	}
	got, legacy, err := negotiationToken(sealedOffer, false, hostID.unseal)
	if err != nil || legacy || string(got) != string(token) {
		t.Fatalf("sealed token: %x legacy=%v err=%v", got, legacy, err)
	}

	// Updated clients must seal; a plaintext token beside the sealed flag is rejected.
	plainSigned := testOffer(t, signedCaps, "remoteControl", nil, token)
	if !plainSigned.valid() {
		t.Fatal("shape-valid signed plaintext offer should reach policy")
	}
	if _, _, err := negotiationToken(plainSigned, true, hostID.unseal); err == nil {
		t.Fatal("accepted plaintext token from a signed-key-exchange client")
	}
	bothSigned := testOffer(t, signedCaps, "remoteControl", sealed, token)
	if _, _, err := negotiationToken(bothSigned, true, hostID.unseal); err == nil {
		t.Fatal("accepted sealed and plaintext token together from a signed client")
	}

	legacyOffer := testOffer(t, legacyCaps, "remoteControl", nil, token)
	if !legacyOffer.valid() {
		t.Fatal("legacy offer shape rejected")
	}
	if _, _, err := negotiationToken(legacyOffer, false, hostID.unseal); err == nil {
		t.Fatal("accepted legacy plaintext token without opt-in")
	}
	got, legacy, err = negotiationToken(legacyOffer, true, hostID.unseal)
	if err != nil || !legacy || string(got) != string(token) {
		t.Fatalf("legacy token with opt-in: %x legacy=%v err=%v", got, legacy, err)
	}

	// A legacy client that can seal is accepted without weakening the policy.
	legacySealed := testOffer(t, legacyCaps, "remoteControl", sealed, nil)
	if _, legacy, err := negotiationToken(legacySealed, false, hostID.unseal); err != nil || legacy {
		t.Fatalf("sealed token from legacy client: legacy=%v err=%v", legacy, err)
	}

	// Truly old offers omit capabilities and product role; macOS treats them as
	// view-only remote-control clients.
	oldOffer := testOffer(t, 0, "", nil, token)
	if !oldOffer.valid() {
		t.Fatal("offer without capabilities/role rejected")
	}
	if _, legacy, err := negotiationToken(oldOffer, true, hostID.unseal); err != nil || !legacy {
		t.Fatalf("old offer with opt-in: legacy=%v err=%v", legacy, err)
	}
	badToken := make([]byte, 16)
	badOffer := testOffer(t, legacyCaps, "remoteControl", nil, badToken)
	if _, _, err := negotiationToken(badOffer, true, hostID.unseal); err == nil {
		t.Fatal("accepted short legacy session token")
	}
	noToken := testOffer(t, legacyCaps, "remoteControl", nil, nil)
	if noToken.valid() {
		t.Fatal("offer without any session token accepted")
	}
}

func inputPayload(t *testing.T, kind string, command any) []byte {
	t.Helper()
	raw, err := json.Marshal(fields{
		"sessionID": uuid(),
		"command":   fields{kind: fields{"_0": command}},
	})
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func TestInputPayloadValidation(t *testing.T) {
	valid := []struct {
		kind string
		body any
	}{
		{"text", fields{"text": "hello\nworld\t✓"}},
		{"scroll", fields{"deltaX": 0, "deltaY": 30, "isPrecise": true}},
		{"pointerMove", fields{"location": fields{"x": 200, "y": 150}, "displayID": "1", "isAbsolute": true}},
		{"pointerMove", fields{"location": fields{"x": -20, "y": 40}, "displayID": "1", "isAbsolute": false}},
		{"key", fields{"keyCode": 8, "action": "down", "modifiers": 1}},
	}
	for _, test := range valid {
		if err := validateInputPayload(inputPayload(t, test.kind, test.body)); err != nil {
			t.Fatalf("rejected valid %s %v: %v", test.kind, test.body, err)
		}
	}
	invalid := []struct {
		kind string
		body any
	}{
		{"text", fields{"text": ""}},
		{"text", fields{"text": "bad\x01"}},
		{"text", fields{"text": string(make([]byte, 2001))}},
		{"scroll", fields{"deltaX": 0, "deltaY": 10001, "isPrecise": true}},
		{"pointerMove", fields{"location": fields{"x": 4001, "y": 0}, "displayID": "1", "isAbsolute": false}},
		{"pointerMove", fields{"location": fields{"x": 100001, "y": 0}, "displayID": "1", "isAbsolute": true}},
		{"key", fields{"keyCode": 51, "action": "down", "modifiers": 5}},
		{"unknown", fields{}},
	}
	for _, test := range invalid {
		if err := validateInputPayload(inputPayload(t, test.kind, test.body)); err == nil {
			t.Fatalf("accepted invalid %s %v", test.kind, test.body)
		}
	}
}

func TestLegacyOfferFirstSignaling(t *testing.T) {
	// The desktop is locked throughout: a new device must hear that at once, not wait for an approval.
	for _, test := range []struct{ allow, trusted bool }{{false, true}, {true, true}, {true, false}} {
		allow := test.allow
		store, err := loadState(filepath.Join(t.TempDir(), "host"))
		if err != nil {
			t.Fatal(err)
		}
		clients, err := loadState(filepath.Join(t.TempDir(), "client"))
		if err != nil {
			t.Fatal(err)
		}
		hostID, err := store.identity("Legacy Host")
		if err != nil {
			t.Fatal(err)
		}
		client, err := clients.identity("Legacy Client")
		if err != nil {
			t.Fatal(err)
		}
		client.peer.Role = "client"
		if test.trusted {
			if err := store.trust(client.peer); err != nil {
				t.Fatal(err)
			}
		}
		token := make([]byte, 32)
		rand.Read(token)
		// A pre-key-exchange client sends the offer as its first signaling
		// frame and supplies the token in plaintext.
		sessionID := uuid()
		sdp, _ := json.Marshal(descriptor{SessionID: uuid(), Channels: []string{}})
		raw, err := client.signed(sessionID, "offer", fields{
			"sessionID": sessionID, "sdp": string(sdp), "qualityPreset": "performance",
			"sessionToken": hex.EncodeToString(token), "clientCapabilities": 1 << 1,
			"clientProductRole": "remoteControl",
		})
		if err != nil {
			t.Fatal(err)
		}
		scope, err := scopeFor("127.0.0.1")
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithCancel(context.Background())
		host := host{ctx: ctx, cancel: cancel, id: hostID, store: store, net: scope, desktop: &desktopGuard{},
			debug: &debugger{start: time.Now()}, replay: replayCache{ids: map[string]time.Time{}}, allowLegacy: allow}
		ln := testListen(t)
		finished := make(chan struct{})
		go func() {
			defer close(finished)
			if c, err := ln.AcceptTCP(); err == nil {
				host.signaling(c, false, nil)
			}
		}()
		conn, err := net.Dial("tcp4", ln.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		conn.SetDeadline(time.Now().Add(3 * time.Second))
		if err := sendPacket(conn, 0, raw, false); err != nil {
			t.Fatal(err)
		}
		if allow {
			_, reply, err := packet(conn, false, 16<<10)
			if err != nil {
				t.Fatalf("legacy offer was not answered: %v", err)
			}
			var message signalMessage
			if err := json.Unmarshal(reply, &message); err != nil || message.Envelope.Event["permissionBlocked"] == nil {
				t.Fatalf("expected permissionBlocked after legacy token acceptance, got %s: %v", reply, err)
			}
		} else {
			var buf [1]byte
			if _, err := conn.Read(buf[:]); err == nil {
				t.Fatal("legacy offer without opt-in received a reply")
			}
		}
		conn.Close()
		cancel()
		<-finished
	}
}
