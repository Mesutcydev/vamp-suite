package main

import (
	"context"
	"encoding/binary"
	"errors"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"
)

const mdnsService = "_screenharbor._tcp.local"

type discoveredHost struct {
	Instance     string
	Name         string
	HostID       string
	Fingerprint  string
	KeyAgreement string
	Host         string
	Address      string
	Addresses    []string
	Port         int
	TLSPort      int
	AppVersion   string
	Codecs       string
	Caps         []string
	TailscaleIP  string
	Available    bool
	LastSeen     time.Time
}

// discovery is a small pure-Go mDNS browser for Vamp's _screenharbor._tcp
// service, so it needs neither avahi nor any cgo libraries. It asks twice: from
// its own port for a direct answer, and from port 5353 for a multicast one. A
// default-deny firewall, as on Omarchy, only lets the multicast answer through.
type discovery struct {
	mu      sync.Mutex
	hosts   map[string]*discoveredHost
	changed func()
	enabled bool

	conn    *net.UDPConn
	passive *net.UDPConn
	cancel  context.CancelFunc
	seen    map[string]*mdnsInstance
}

type mdnsInstance struct {
	instance  string
	host      string
	port      int
	txt       map[string]string
	ipv4      string
	ipv6      string
	expires   time.Time
	updatedAt time.Time
}

func newDiscovery(onChange func()) *discovery {
	return &discovery{
		hosts:   map[string]*discoveredHost{},
		seen:    map[string]*mdnsInstance{},
		changed: onChange,
	}
}

func (d *discovery) start(parent context.Context) {
	ctx, cancel := context.WithCancel(parent)
	d.cancel = cancel

	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: 0})
	if err == nil {
		_ = conn.SetReadBuffer(1 << 20)
		d.conn = conn
		go d.readLoop(ctx, conn)
	}
	// Passive listener on 5353 is best-effort: it catches multicast answers
	// from responders that ignore the QU bit. Avahi/mDNSResponder let us
	// share the port via SO_REUSEADDR/PORT.
	if passive, perr := net.ListenMulticastUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(224, 0, 0, 251), Port: 5353}); perr == nil {
		_ = passive.SetReadBuffer(1 << 20)
		d.passive = passive
		go d.readLoop(ctx, passive)
	}
	d.mu.Lock()
	d.enabled = true
	d.mu.Unlock()
	go d.queryLoop(ctx)
	go d.expireLoop(ctx)
}

func (d *discovery) stop() {
	if d.cancel != nil {
		d.cancel()
	}
	if d.conn != nil {
		_ = d.conn.Close()
	}
	if d.passive != nil {
		_ = d.passive.Close()
	}
	d.mu.Lock()
	d.enabled = false
	d.mu.Unlock()
}

func (d *discovery) isEnabled() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.enabled
}

func (d *discovery) hostsList() []discoveredHost {
	d.mu.Lock()
	defer d.mu.Unlock()
	out := make([]discoveredHost, 0, len(d.hosts))
	for _, h := range d.hosts {
		out = append(out, *h)
	}
	return out
}

func (d *discovery) queryLoop(ctx context.Context) {
	tick := time.NewTicker(2 * time.Second)
	defer tick.Stop()
	d.sendQueries()
	fast := 0
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			d.sendQueries()
			fast++
			_ = fast
		}
	}
}

func (d *discovery) sendQueries() {
	if d.conn == nil {
		return
	}
	target := &net.UDPAddr{IP: net.IPv4(224, 0, 0, 251), Port: 5353}
	ask := func(name string, qtype uint16) {
		_ = d.conn.SetWriteDeadline(time.Now().Add(time.Second))
		_, _ = d.conn.WriteToUDP(buildMDNSQuery(name, qtype, true), target)
		if d.passive != nil {
			_ = d.passive.SetWriteDeadline(time.Now().Add(time.Second))
			_, _ = d.passive.WriteToUDP(buildMDNSQuery(name, qtype, false), target)
		}
	}
	ask(mdnsService, 12) // PTR
	// Follow up for details of known/partial instances.
	d.mu.Lock()
	type need struct {
		instance string
		host     string
		haveTXT  bool
		haveSRV  bool
		haveA    bool
	}
	var needs []need
	for key, inst := range d.seen {
		needs = append(needs, need{key, inst.host, len(inst.txt) > 0, inst.port != 0, inst.ipv4 != ""})
	}
	d.mu.Unlock()
	for _, n := range needs {
		if !n.haveSRV {
			ask(n.instance, 33)
		}
		if !n.haveTXT {
			ask(n.instance, 16)
		}
		if !n.haveA && n.host != "" {
			ask(n.host, 1)
		}
	}
}

func (d *discovery) expireLoop(ctx context.Context) {
	tick := time.NewTicker(2 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			now := time.Now()
			changed := false
			d.mu.Lock()
			for key, inst := range d.seen {
				if now.After(inst.expires) && !inst.expires.IsZero() {
					delete(d.seen, key)
					changed = true
				}
			}
			if d.pruneLocked(now) {
				changed = true
			}
			d.mu.Unlock()
			if changed && d.changed != nil {
				d.changed()
			}
		}
	}
}

func (d *discovery) readLoop(ctx context.Context, conn *net.UDPConn) {
	buf := make([]byte, 9000)
	for {
		n, _, err := conn.ReadFromUDP(buf)
		if err != nil {
			select {
			case <-ctx.Done():
				return
			default:
				if errors.Is(err, net.ErrClosed) {
					return
				}
				continue
			}
		}
		if n > 0 {
			d.ingest(buf[:n])
		}
	}
}

// ---- DNS message handling ----

func buildMDNSQuery(name string, qtype uint16, unicast bool) []byte {
	msg := make([]byte, 12, 12+len(name)+6)
	binary.BigEndian.PutUint16(msg[4:6], 1) // QDCOUNT
	msg = appendName(msg, name)
	msg = binary.BigEndian.AppendUint16(msg, qtype)
	class := uint16(1) // IN
	if unicast {
		class |= 0x8000 // QU
	}
	return binary.BigEndian.AppendUint16(msg, class)
}

func appendName(msg []byte, name string) []byte {
	name = strings.TrimSuffix(name, ".")
	for _, label := range strings.Split(name, ".") {
		if len(label) > 63 {
			label = label[:63]
		}
		msg = append(msg, byte(len(label)))
		msg = append(msg, label...)
	}
	return append(msg, 0)
}

func readName(msg []byte, offset int) (string, int, error) {
	var labels []string
	origEnd := -1
	hops := 0
	for {
		if offset >= len(msg) {
			return "", 0, errors.New("dns name out of range")
		}
		length := int(msg[offset])
		if length == 0 {
			offset++
			break
		}
		if length&0xC0 == 0xC0 {
			if offset+1 >= len(msg) {
				return "", 0, errors.New("dns pointer truncated")
			}
			ptr := int(binary.BigEndian.Uint16(msg[offset:offset+2]) & 0x3FFF)
			if origEnd < 0 {
				origEnd = offset + 2
			}
			hops++
			if hops > 32 || ptr >= len(msg) {
				return "", 0, errors.New("dns pointer loop")
			}
			offset = ptr
			continue
		}
		if offset+1+length > len(msg) {
			return "", 0, errors.New("dns label out of range")
		}
		labels = append(labels, string(msg[offset+1:offset+1+length]))
		offset += 1 + length
	}
	if origEnd < 0 {
		origEnd = offset
	}
	return strings.Join(labels, "."), origEnd, nil
}

func (d *discovery) ingest(msg []byte) {
	if len(msg) < 12 {
		return
	}
	qd := int(binary.BigEndian.Uint16(msg[4:6]))
	an := int(binary.BigEndian.Uint16(msg[6:8]))
	ns := int(binary.BigEndian.Uint16(msg[8:10]))
	ar := int(binary.BigEndian.Uint16(msg[10:12]))
	offset := 12
	for i := 0; i < qd; i++ {
		_, next, err := readName(msg, offset)
		if err != nil || next+4 > len(msg) {
			return
		}
		offset = next + 4
	}
	changed := false
	now := time.Now()
	for i := 0; i < an+ns+ar; i++ {
		name, next, err := readName(msg, offset)
		if err != nil || next+10 > len(msg) {
			return
		}
		if next+10 > len(msg) {
			return
		}
		rtype := binary.BigEndian.Uint16(msg[next : next+2])
		ttl := binary.BigEndian.Uint32(msg[next+4 : next+8])
		rdLen := int(binary.BigEndian.Uint16(msg[next+8 : next+10]))
		rdataStart := next + 10
		rdataEnd := rdataStart + rdLen
		if rdataEnd > len(msg) {
			return
		}
		offset = rdataEnd
		if ttl > 7200 {
			ttl = 7200
		}
		if ttl == 0 {
			continue
		}
		expiry := now.Add(time.Duration(ttl) * time.Second)
		if time.Duration(ttl)*time.Second > 30*time.Second {
			// Cap our own cache so vanished hosts disappear promptly.
			expiry = now.Add(30 * time.Second)
		}
		lowerName := instanceKey(name)
		isOurs := strings.Contains(lowerName, "._screenharbor._tcp.") || strings.HasSuffix(lowerName, "_screenharbor._tcp.local")
		switch rtype {
		case 12: // PTR
			inst, _, err := readName(msg, rdataStart)
			if err != nil {
				continue
			}
			key := instanceKey(inst)
			if strings.Contains(key, "_screenharbor._tcp") {
				d.touchInstanceLocked(key, inst, expiry, now)
				changed = true
			}
		case 33: // SRV
			if !isOurs || rdLen < 6 {
				continue
			}
			port := int(binary.BigEndian.Uint16(msg[rdataStart+4 : rdataStart+6]))
			target, _, err := readName(msg, rdataStart+6)
			if err != nil {
				continue
			}
			inst := d.touchInstanceLocked(lowerName, name, expiry, now)
			inst.port = port
			inst.host = instanceKey(target)
			inst.expires = expiry
			changed = true
		case 16: // TXT
			if !isOurs {
				continue
			}
			txt := map[string]string{}
			for pos := rdataStart; pos < rdataEnd; {
				l := int(msg[pos])
				pos++
				if pos+l > rdataEnd {
					break
				}
				entry := string(msg[pos : pos+l])
				pos += l
				if k, v, ok := strings.Cut(entry, "="); ok {
					txt[strings.ToLower(k)] = v
				}
			}
			inst := d.touchInstanceLocked(lowerName, name, expiry, now)
			if inst.txt == nil {
				inst.txt = map[string]string{}
			}
			for k, v := range txt {
				inst.txt[k] = v
			}
			inst.expires = expiry
			changed = true
		case 1: // A
			if rdLen != 4 {
				continue
			}
			ip := net.IPv4(msg[rdataStart], msg[rdataStart+1], msg[rdataStart+2], msg[rdataStart+3]).String()
			changed = d.assignIPLocked(lowerName, ip, "", expiry) || changed
		case 28: // AAAA
			if rdLen != 16 {
				continue
			}
			ip := net.IP(append([]byte(nil), msg[rdataStart:rdataEnd]...)).String()
			changed = d.assignIPLocked(lowerName, "", ip, expiry) || changed
		}
	}
	if changed {
		d.mu.Lock()
		d.pruneLocked(now)
		d.mu.Unlock()
		if d.changed != nil {
			d.changed()
		}
	}
}

func instanceKey(name string) string {
	return strings.ToLower(strings.TrimSuffix(name, "."))
}

func (d *discovery) touchInstanceLocked(key, instance string, expiry, now time.Time) *mdnsInstance {
	inst := d.seen[key]
	if inst == nil {
		inst = &mdnsInstance{instance: strings.TrimSuffix(instance, ".")}
		d.seen[key] = inst
	}
	if inst.expires.Before(expiry) || inst.expires.IsZero() {
		inst.expires = expiry
	}
	inst.updatedAt = now
	return inst
}

func (d *discovery) assignIPLocked(host, ipv4, ipv6 string, expiry time.Time) bool {
	changed := false
	host = instanceKey(host)
	for _, inst := range d.seen {
		if inst.host == host {
			if ipv4 != "" && inst.ipv4 != ipv4 {
				inst.ipv4 = ipv4
				changed = true
			}
			if ipv6 != "" && inst.ipv6 != ipv6 {
				inst.ipv6 = ipv6
				changed = true
			}
		}
	}
	return changed
}

// pruneLocked merges instance records into the public discoveredHost map.
func (d *discovery) pruneLocked(now time.Time) bool {
	changed := false
	// Placeholders that never got an instance label stay internal.
	next := map[string]*discoveredHost{}
	for key, inst := range d.seen {
		if inst.instance == "" {
			continue
		}
		txt := inst.txt
		name := txt["name"]
		if name == "" {
			name = strings.Split(inst.instance, ".")[0]
		}
		fp := normalizeFingerprint(txt["fp"])
		address := inst.ipv4
		addresses := []string{}
		if inst.ipv4 != "" {
			addresses = append(addresses, inst.ipv4)
		}
		bareHost := strings.TrimSuffix(inst.host, ".")
		bareHost = strings.TrimSuffix(bareHost, ".local")
		if bareHost != "" {
			addresses = append(addresses, bareHost)
		}
		if inst.ipv6 != "" {
			addresses = append(addresses, inst.ipv6)
		}
		tsIP := txt["tsip"]
		if address == "" && tsIP != "" {
			address = tsIP
		}
		if tsIP != "" && tsIP != address {
			addresses = append(addresses, tsIP)
		}
		if address == "" && inst.ipv6 != "" {
			address = inst.ipv6
		}
		port := inst.port
		if port == 0 {
			if p, err := strconv.Atoi(txt["port"]); err == nil && p > 0 {
				port = p
			}
		}
		if port == 0 {
			port = plainSignalingPort
		}
		tlsPort := 0
		if p, err := strconv.Atoi(txt["stlsp"]); err == nil && p > 0 {
			tlsPort = p
		}
		var caps []string
		if c := txt["caps"]; c != "" {
			for _, part := range strings.Split(c, ",") {
				if part = strings.TrimSpace(part); part != "" {
					caps = append(caps, part)
				}
			}
		}
		host := &discoveredHost{
			Instance:     inst.instance,
			Name:         name,
			HostID:       strings.ToUpper(txt["hostid"]),
			Fingerprint:  fp,
			KeyAgreement: txt["kapk"],
			Host:         inst.host,
			Address:      address,
			Addresses:    addresses,
			Port:         port,
			TLSPort:      tlsPort,
			AppVersion:   txt["app"],
			Codecs:       txt["codecs"],
			Caps:         caps,
			TailscaleIP:  tsIP,
			Available:    strings.EqualFold(txt["availability"], "available"),
			LastSeen:     inst.updatedAt,
		}
		// Keep an existing entry if this update is missing fields (e.g. SRV
		// arrived before TXT); the merge keeps the richer record.
		if prev := d.hosts[key]; prev != nil {
			mergeHost(host, prev)
		}
		next[key] = host
	}
	for key, prev := range d.hosts {
		if cur := next[key]; cur == nil {
			// Preserve until expiry already handled by seen; drop stale.
			_ = prev
			changed = true
			continue
		}
	}
	if len(next) != len(d.hosts) {
		changed = true
	}
	for key, h := range next {
		prev := d.hosts[key]
		if prev == nil || prev.Fingerprint != h.Fingerprint || prev.Address != h.Address || prev.Name != h.Name || prev.AppVersion != h.AppVersion {
			changed = true
		}
	}
	d.hosts = next
	return changed
}

func mergeHost(dst, src *discoveredHost) {
	if dst.Name == "" {
		dst.Name = src.Name
	}
	if dst.HostID == "" {
		dst.HostID = src.HostID
	}
	if dst.Fingerprint == "" {
		dst.Fingerprint = src.Fingerprint
	}
	if dst.KeyAgreement == "" {
		dst.KeyAgreement = src.KeyAgreement
	}
	if dst.Address == "" {
		dst.Address = src.Address
	}
	if dst.Host == "" {
		dst.Host = src.Host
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
	if dst.TailscaleIP == "" {
		dst.TailscaleIP = src.TailscaleIP
	}
	if dst.Instance == "" {
		dst.Instance = src.Instance
	}
	if dst.LastSeen.IsZero() {
		dst.LastSeen = src.LastSeen
	}
	if len(dst.Addresses) == 0 {
		dst.Addresses = src.Addresses
	}
}
