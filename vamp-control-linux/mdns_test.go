package main

import (
	"context"
	"os"
	"testing"
	"time"
)

// TestMDNSLive browses the real local network. It is opt-in because CI has no
// Vamp host advertising: VAMP_LIVE_MDNS=1 go test -run TestMDNSLive -v
func TestMDNSLive(t *testing.T) {
	if os.Getenv("VAMP_LIVE_MDNS") != "1" {
		t.Skip("set VAMP_LIVE_MDNS=1 to browse the local network")
	}
	d := newDiscovery(nil)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	d.start(ctx)
	deadline := time.Now().Add(6 * time.Second)
	for time.Now().Before(deadline) {
		time.Sleep(500 * time.Millisecond)
		hosts := d.hostsList()
		if len(hosts) > 0 {
			found := false
			for _, h := range hosts {
				if h.Fingerprint != "" && h.Address != "" && h.Port > 0 && h.HostID != "" {
					found = true
				}
			}
			if found && time.Since(deadline.Add(-6*time.Second)) > 3*time.Second {
				break
			}
		}
	}
	d.mu.Lock()
	for key, inst := range d.seen {
		t.Logf("seen %q instance=%q host=%q port=%d ipv4=%s txt=%v", key, inst.instance, inst.host, inst.port, inst.ipv4, inst.txt)
	}
	d.mu.Unlock()
	for _, h := range d.hostsList() {
		t.Logf("host name=%q id=%q fp=%s addr=%s port=%d tls=%d app=%s kapk=%v", h.Name, h.HostID, h.Fingerprint, h.Address, h.Port, h.TLSPort, h.AppVersion, h.KeyAgreement != "")
	}
}
