package main

import (
	"crypto/ecdsa"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// trustedHost is a Mac the user verified by comparing fingerprints. The
// fingerprint is the primary key; the host ID and last known address ride
// along so reconnects use TLS-PSK signaling without re-discovery.
type trustedHost struct {
	ID                        string  `json:"id"`
	Name                      string  `json:"name"`
	Fingerprint               string  `json:"fingerprint"`
	Address                   string  `json:"address,omitempty"`
	Port                      int     `json:"port,omitempty"`
	TLSPort                   int     `json:"tlsPort,omitempty"`
	RequiresSignedKeyExchange bool    `json:"requiresSignedKeyExchange,omitempty"`
	Quality                   string  `json:"quality,omitempty"`
	LastUsed                  float64 `json:"lastUsed,omitempty"`
}

type persistedState struct {
	ID         string                  `json:"id"`
	PrivateKey []byte                  `json:"privateKey"`
	Name       string                  `json:"name,omitempty"`
	Trusted    map[string]*trustedHost `json:"trusted"`
}

type store struct {
	dir  string
	path string
	mu   sync.Mutex
	data persistedState
	id   *identity
}

func defaultStateDir() string {
	if base, err := os.UserConfigDir(); err == nil && base != "" {
		return filepath.Join(base, "vamp-control-linux")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".config", "vamp-control-linux")
}

func defaultDeviceName() string {
	name, err := os.Hostname()
	if err != nil || strings.TrimSpace(name) == "" {
		return "Vamp Control (Linux)"
	}
	if i := strings.IndexByte(name, '.'); i > 0 && net.ParseIP(name) == nil {
		name = name[:i]
	}
	name = strings.TrimSpace(name)
	// A DHCP-assigned hostname that is just an IP address makes a poor label
	// in the Mac's approval prompt.
	if name == "" || net.ParseIP(name) != nil {
		return "Vamp Control (Linux)"
	}
	return name
}

func privateDir(dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0o077 != 0 {
		return errors.New("state directory must be a private directory (0700)")
	}
	return nil
}

func loadStore(dir, nameOverride string) (*store, error) {
	if dir == "" {
		dir = defaultStateDir()
	}
	if err := privateDir(dir); err != nil {
		return nil, err
	}
	s := &store{dir: dir, path: filepath.Join(dir, "state.json")}
	info, err := os.Lstat(s.path)
	if err == nil {
		if !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 || info.Size() > 1<<20 {
			return nil, errors.New("state file must be a private regular file")
		}
		raw, readErr := os.ReadFile(s.path)
		if readErr != nil {
			return nil, readErr
		}
		if json.Unmarshal(raw, &s.data) != nil || !uuidPattern.MatchString(s.data.ID) || len(s.data.PrivateKey) == 0 {
			return nil, errors.New("invalid client state file")
		}
		if s.data.Trusted == nil {
			s.data.Trusted = map[string]*trustedHost{}
		}
	} else if errors.Is(err, os.ErrNotExist) {
		fresh, identityErr := newIdentity(nameOverride)
		if identityErr != nil {
			return nil, identityErr
		}
		der, marshalErr := x509.MarshalPKCS8PrivateKey(fresh.signing)
		if marshalErr != nil {
			return nil, marshalErr
		}
		s.data = persistedState{ID: fresh.peer.ID, PrivateKey: der, Name: fresh.peer.Name, Trusted: map[string]*trustedHost{}}
		if err := s.saveLocked(); err != nil {
			return nil, err
		}
	} else {
		return nil, err
	}

	key, err := x509.ParsePKCS8PrivateKey(s.data.PrivateKey)
	if err != nil {
		return nil, fmt.Errorf("invalid stored identity: %w", err)
	}
	ecKey, ok := key.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("stored identity is not a P-256 key")
	}
	name := s.data.Name
	if strings.TrimSpace(nameOverride) != "" {
		name = strings.TrimSpace(nameOverride)
	}
	if name == "" {
		name = defaultDeviceName()
	}
	s.data.Name = name
	public := publicKeyBytes(ecKey)
	s.id = &identity{
		signing: ecKey,
		public:  public,
		peer: peer{
			ID:          strings.ToUpper(s.data.ID),
			Role:        "client",
			Name:        name,
			Fingerprint: fingerprintOf(public),
		},
	}
	return s, nil
}

func (s *store) saveLocked() error {
	raw, err := json.MarshalIndent(&s.data, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(s.dir, ".state-")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return err
	}
	_, writeErr := tmp.Write(raw)
	if err := errors.Join(writeErr, tmp.Sync(), tmp.Close()); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), s.path)
}

func (s *store) save() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.saveLocked()
}

func (s *store) identity() *identity { return s.id }

func (s *store) trustedHosts() []trustedHost {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]trustedHost, 0, len(s.data.Trusted))
	for _, h := range s.data.Trusted {
		if h != nil {
			out = append(out, *h)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].LastUsed != out[j].LastUsed {
			return out[i].LastUsed > out[j].LastUsed
		}
		return strings.ToLower(out[i].Name) < strings.ToLower(out[j].Name)
	})
	return out
}

func (s *store) trustedHost(fingerprint string) *trustedHost {
	fp := normalizeFingerprint(fingerprint)
	if fp == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if h := s.data.Trusted[fp]; h != nil {
		copy := *h
		return &copy
	}
	return nil
}

// rememberHost upserts a verified host and persists it atomically. The
// fingerprint stays the key; a host claiming a different fingerprint is a
// different entry and never silently replaces another.
func (s *store) rememberHost(h trustedHost) error {
	fp := normalizeFingerprint(h.Fingerprint)
	if !validFingerprint(fp) || !uuidPattern.MatchString(h.ID) {
		return errors.New("invalid host identity")
	}
	h.Fingerprint = fp
	h.ID = strings.ToUpper(h.ID)
	h.Name = strings.TrimSpace(h.Name)
	if h.Port == 0 {
		h.Port = plainSignalingPort
	}
	if h.Quality == "" {
		h.Quality = "balanced"
	}
	if h.LastUsed == 0 {
		h.LastUsed = wireTime()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	previous, had := s.data.Trusted[fp]
	s.data.Trusted[fp] = &h
	if err := s.saveLocked(); err != nil {
		if had {
			s.data.Trusted[fp] = previous
		} else {
			delete(s.data.Trusted, fp)
		}
		return err
	}
	return nil
}

func (s *store) forgetHost(fingerprint string) error {
	fp := normalizeFingerprint(fingerprint)
	s.mu.Lock()
	defer s.mu.Unlock()
	previous, had := s.data.Trusted[fp]
	if !had {
		return nil
	}
	delete(s.data.Trusted, fp)
	if err := s.saveLocked(); err != nil {
		s.data.Trusted[fp] = previous
		return err
	}
	return nil
}

// touchHost records a successful connection: the address that worked and the
// timestamp used for ordering.
func (s *store) touchHost(fingerprint, address string, port, tlsPort int, quality string) {
	fp := normalizeFingerprint(fingerprint)
	s.mu.Lock()
	defer s.mu.Unlock()
	h := s.data.Trusted[fp]
	if h == nil {
		return
	}
	if address != "" {
		h.Address = address
	}
	if port > 0 {
		h.Port = port
	}
	if tlsPort > 0 {
		h.TLSPort = tlsPort
	}
	if quality != "" {
		h.Quality = quality
	}
	h.LastUsed = wireTime()
	_ = s.saveLocked()
}

func (s *store) setHostQuality(fingerprint, quality string) {
	fp := normalizeFingerprint(fingerprint)
	s.mu.Lock()
	defer s.mu.Unlock()
	if h := s.data.Trusted[fp]; h != nil {
		h.Quality = quality
		_ = s.saveLocked()
	}
}

func (s *store) markSignedKeyExchange(fingerprint string) {
	fp := normalizeFingerprint(fingerprint)
	s.mu.Lock()
	defer s.mu.Unlock()
	if h := s.data.Trusted[fp]; h != nil {
		h.RequiresSignedKeyExchange = true
		_ = s.saveLocked()
	}
}

func (s *store) dirPath() string { return s.dir }

var _ = time.Now
