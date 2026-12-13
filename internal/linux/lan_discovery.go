package linux

import (
	"context"
	"encoding/binary"
	"errors"
	"log/slog"
	"net"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	mdnsGroup    = "224.0.0.251"
	mdnsPort     = 5353
	mdnsService  = "_macbridge._tcp.local."
	dnsTypeA     = 1
	dnsTypePTR   = 12
	dnsTypeTXT   = 16
	dnsTypeSRV   = 33
	dnsClassIN   = 1
	dnsClassMask = 0x7fff
	dnsUnicastQ  = 0x8000
)

var errDNS = errors.New("invalid dns message")

// DiscoveredPeer 是局域网上一台正在广播的 MacBridge。给设置界面和 IPC 用。
type DiscoveredPeer struct {
	DeviceID string    `json:"device_id"`
	PairID   string    `json:"pair_id"`
	Name     string    `json:"name,omitempty"`
	Host     string    `json:"host"`
	Port     uint16    `json:"port"`
	LastSeen time.Time `json:"last_seen"`
}

// MDNSBrowser 监听局域网上全部 _macbridge._tcp 服务。
// 陌生人只进入快照，供界面点选配对。OnTrustedFound 只对白名单里的 Mac 触发。
type MDNSBrowser struct {
	OnChange       func([]DiscoveredPeer)
	OnTrustedFound func(TrustedPeer, []LANTarget)
	Interval       time.Duration

	mu             sync.Mutex
	peers          map[string]*liveService
	trusted        []TrustedPeer
	conn           *net.UDPConn
	requestUnicast bool
	scan           chan struct{}
}

type liveService struct {
	DeviceID string
	PairID   string
	Name     string
	Targets  []LANTarget
	LastSeen time.Time
}

func NewMDNSBrowser() *MDNSBrowser {
	return &MDNSBrowser{
		Interval: 10 * time.Second,
		peers:    map[string]*liveService{},
		scan:     make(chan struct{}, 1),
	}
}

// SetTrusted 更新白名单。已经出现在局域网里的匹配项会立刻回调，不用等下一条公告。
func (b *MDNSBrowser) SetTrusted(peers []TrustedPeer) {
	if b == nil {
		return
	}
	copied := append([]TrustedPeer(nil), peers...)
	b.mu.Lock()
	b.trusted = copied
	var matched []liveService
	for _, svc := range b.peers {
		if _, ok := matchTrusted(copied, svc.DeviceID, svc.PairID); ok && len(svc.Targets) > 0 {
			matched = append(matched, *svc)
		}
	}
	onTrusted := b.OnTrustedFound
	b.mu.Unlock()
	if onTrusted == nil {
		return
	}
	for _, svc := range matched {
		peer, ok := matchTrusted(copied, svc.DeviceID, svc.PairID)
		if ok {
			onTrusted(peer, append([]LANTarget(nil), svc.Targets...))
		}
	}
}

// ScanNow 立刻再发一次 PTR 查询。监听还没起来时先记一笔，启动后补发。
func (b *MDNSBrowser) ScanNow() {
	if b == nil || b.scan == nil {
		return
	}
	select {
	case b.scan <- struct{}{}:
	default:
	}
}

// Snapshots 返回当前还能看见的设备。超过 60 秒没有再出现的会被丢掉。
func (b *MDNSBrowser) Snapshots() []DiscoveredPeer {
	if b == nil {
		return nil
	}
	return b.snapshotsAt(time.Now())
}

func (b *MDNSBrowser) snapshotsAt(now time.Time) []DiscoveredPeer {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.expireLocked(now)
	return b.snapshotListLocked()
}

// Run 监听 mDNS，并定期查询 PTR。已连接时也继续查询，设置页才能看到其他 Mac。
func (b *MDNSBrowser) Run(ctx context.Context) {
	if b == nil {
		return
	}
	interval := b.Interval
	if interval <= 0 {
		interval = 10 * time.Second
	}
	conn, requestUnicast, err := listenMDNS()
	if err != nil {
		slog.Default().Warn("mDNS 监听失败，局域网只使用手动地址和中继端点", "err", err)
		return
	}
	defer conn.Close()

	b.mu.Lock()
	b.conn = conn
	b.requestUnicast = requestUnicast
	b.mu.Unlock()

	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		b.readLoop(ctx, conn)
	}()
	b.sendQuery()
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-readDone:
			return
		case <-b.scan:
			b.sendQuery()
		case <-ticker.C:
			b.sendQuery()
			b.notifyExpired(time.Now())
		}
	}
}

func (b *MDNSBrowser) sendQuery() {
	b.mu.Lock()
	conn := b.conn
	unicast := b.requestUnicast
	b.mu.Unlock()
	if conn == nil {
		return
	}
	dst := &net.UDPAddr{IP: net.ParseIP(mdnsGroup), Port: mdnsPort}
	_, _ = conn.WriteToUDP(mdnsPTRQuery(unicast), dst)
}

func (b *MDNSBrowser) readLoop(ctx context.Context, conn *net.UDPConn) {
	buf := make([]byte, 2048)
	for {
		if ctx.Err() != nil {
			return
		}
		_ = conn.SetReadDeadline(time.Now().Add(time.Second))
		n, _, err := conn.ReadFromUDP(buf)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			continue
		}
		if n <= 0 {
			continue
		}
		b.observe(append([]byte(nil), buf[:n]...), time.Now())
	}
}

func (b *MDNSBrowser) observe(packet []byte, now time.Time) {
	found, err := servicesFromDNS(packet)
	if err != nil || len(found) == 0 {
		return
	}
	b.mu.Lock()
	changed := false
	var matched []liveService
	for _, svc := range found {
		key := svc.DeviceID + "\n" + svc.PairID
		prev := b.peers[key]
		if prev != nil && prev.Name == svc.Name && sameTargetList(prev.Targets, svc.Targets) {
			prev.LastSeen = now
		} else {
			b.peers[key] = &liveService{
				DeviceID: svc.DeviceID,
				PairID:   svc.PairID,
				Name:     svc.Name,
				Targets:  append([]LANTarget(nil), svc.Targets...),
				LastSeen: now,
			}
			changed = true
		}
		current := b.peers[key]
		if _, ok := matchTrusted(b.trusted, current.DeviceID, current.PairID); ok {
			matched = append(matched, *current)
		}
	}
	if b.expireLocked(now) {
		changed = true
	}
	snaps := b.snapshotListLocked()
	trusted := append([]TrustedPeer(nil), b.trusted...)
	onChange := b.OnChange
	onTrusted := b.OnTrustedFound
	b.mu.Unlock()
	if changed && onChange != nil {
		onChange(snaps)
	}
	if onTrusted == nil {
		return
	}
	for _, svc := range matched {
		peer, ok := matchTrusted(trusted, svc.DeviceID, svc.PairID)
		if ok {
			onTrusted(peer, append([]LANTarget(nil), svc.Targets...))
		}
	}
}

func (b *MDNSBrowser) notifyExpired(now time.Time) {
	b.mu.Lock()
	changed := b.expireLocked(now)
	snaps := b.snapshotListLocked()
	onChange := b.OnChange
	b.mu.Unlock()
	if changed && onChange != nil {
		onChange(snaps)
	}
}

func (b *MDNSBrowser) expireLocked(now time.Time) bool {
	changed := false
	for key, svc := range b.peers {
		if now.Sub(svc.LastSeen) > 60*time.Second {
			delete(b.peers, key)
			changed = true
		}
	}
	return changed
}

func (b *MDNSBrowser) snapshotListLocked() []DiscoveredPeer {
	var out []DiscoveredPeer
	for _, svc := range b.peers {
		for _, target := range svc.Targets {
			out = append(out, DiscoveredPeer{
				DeviceID: svc.DeviceID,
				PairID:   svc.PairID,
				Name:     svc.Name,
				Host:     target.Host,
				Port:     target.Port,
				LastSeen: svc.LastSeen,
			})
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Name != out[j].Name {
			return out[i].Name < out[j].Name
		}
		if out[i].DeviceID != out[j].DeviceID {
			return out[i].DeviceID < out[j].DeviceID
		}
		if out[i].Host != out[j].Host {
			return out[i].Host < out[j].Host
		}
		return out[i].Port < out[j].Port
	})
	return out
}

func matchTrusted(peers []TrustedPeer, deviceID, pairID string) (TrustedPeer, bool) {
	for _, peer := range peers {
		if peer.DeviceID == deviceID && peer.PairID == pairID {
			return peer, true
		}
	}
	return TrustedPeer{}, false
}

func listenMDNS() (*net.UDPConn, bool, error) {
	if conn, err := listenReuse("0.0.0.0:5353"); err == nil {
		_ = joinMDNS(conn)
		return conn, false, nil
	}
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: 0})
	if err != nil {
		return nil, false, err
	}
	return conn, true, nil
}

func listenReuse(address string) (*net.UDPConn, error) {
	lc := net.ListenConfig{
		Control: func(_, _ string, c syscall.RawConn) error {
			var sockErr error
			err := c.Control(func(fd uintptr) {
				sockErr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
				if sockErr != nil {
					return
				}
				// 和系统 mDNS 进程一起收 5353。失败时仍尝试绑定。
				_ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, soReusePort, 1)
			})
			if err != nil {
				return err
			}
			return sockErr
		},
	}
	pc, err := lc.ListenPacket(context.Background(), "udp4", address)
	if err != nil {
		return nil, err
	}
	conn, ok := pc.(*net.UDPConn)
	if !ok {
		_ = pc.Close()
		return nil, errors.New("mDNS socket is not udp")
	}
	return conn, nil
}

func joinMDNS(conn *net.UDPConn) error {
	raw, err := conn.SyscallConn()
	if err != nil {
		return err
	}
	var sockErr error
	err = raw.Control(func(fd uintptr) {
		mreq := &syscall.IPMreq{Multiaddr: [4]byte{224, 0, 0, 251}}
		sockErr = syscall.SetsockoptIPMreq(int(fd), syscall.IPPROTO_IP, syscall.IP_ADD_MEMBERSHIP, mreq)
	})
	if err != nil {
		return err
	}
	return sockErr
}

func mdnsPTRQuery(requestUnicast bool) []byte {
	name := encodeDNSName(mdnsService)
	class := uint16(dnsClassIN)
	if requestUnicast {
		class |= dnsUnicastQ
	}
	buf := make([]byte, 12+len(name)+4)
	binary.BigEndian.PutUint16(buf[4:6], 1)
	copy(buf[12:], name)
	off := 12 + len(name)
	binary.BigEndian.PutUint16(buf[off:off+2], dnsTypePTR)
	binary.BigEndian.PutUint16(buf[off+2:off+4], class)
	return buf
}

func encodeDNSName(name string) []byte {
	name = strings.TrimSuffix(strings.TrimSpace(name), ".")
	var buf []byte
	if name == "" {
		return []byte{0}
	}
	for _, label := range strings.Split(name, ".") {
		buf = append(buf, byte(len(label)))
		buf = append(buf, label...)
	}
	return append(buf, 0)
}

type dnsRR struct {
	Name   string
	Type   uint16
	Class  uint16
	Data   []byte
	DataAt int
}

type dnsService struct {
	DeviceID string
	PairID   string
	Name     string
	Targets  []LANTarget
}

// EndpointsFromDNS 从一条 mDNS 响应里取出属于这台已配对 Mac 的 IPv4 地址。
// TXT 的 id 或 pair 不匹配时返回空列表，不报错。报文损坏时返回错误。
func EndpointsFromDNS(packet []byte, deviceID, pairID string) ([]LANTarget, error) {
	services, err := servicesFromDNS(packet)
	if err != nil {
		return nil, err
	}
	var targets []LANTarget
	for _, svc := range services {
		if svc.DeviceID != deviceID || svc.PairID != pairID {
			continue
		}
		targets = append(targets, svc.Targets...)
	}
	return normalizeTargets(targets), nil
}

// servicesFromDNS 解析报文里全部 MacBridge 服务，不按白名单过滤。
func servicesFromDNS(packet []byte) ([]dnsService, error) {
	records, err := parseDNSRecords(packet)
	if err != nil {
		return nil, err
	}
	type instance struct {
		id, pair, display string
		hasTXT            bool
		port              uint16
		target            string
		hasSRV            bool
		fromPTR           bool
	}
	known := map[string]*instance{}
	slot := func(name string) *instance {
		name = normDNSName(name)
		if known[name] == nil {
			known[name] = &instance{}
		}
		return known[name]
	}
	addrs := map[string][]string{}
	for _, rr := range records {
		switch rr.Type {
		case dnsTypePTR:
			if rr.Name != mdnsService {
				continue
			}
			target, _, err := readDNSName(packet, rr.DataAt)
			if err != nil {
				return nil, err
			}
			slot(target).fromPTR = true
		case dnsTypeTXT:
			fields := parseTXT(rr.Data)
			inst := slot(rr.Name)
			if id, ok := fields["id"]; ok {
				inst.id = id
				inst.hasTXT = true
			}
			if pair, ok := fields["pair"]; ok {
				inst.pair = pair
			}
			if name, ok := fields["name"]; ok {
				inst.display = name
			}
		case dnsTypeSRV:
			if len(rr.Data) < 6 {
				continue
			}
			target, _, err := readDNSName(packet, rr.DataAt+6)
			if err != nil {
				return nil, err
			}
			inst := slot(rr.Name)
			inst.port = binary.BigEndian.Uint16(rr.Data[4:6])
			inst.target = normDNSName(target)
			inst.hasSRV = inst.port > 0 && inst.target != ""
		case dnsTypeA:
			if len(rr.Data) != 4 {
				continue
			}
			ip := net.IP(rr.Data).To4()
			if ip == nil {
				continue
			}
			name := normDNSName(rr.Name)
			addrs[name] = append(addrs[name], ip.String())
		}
	}
	var services []dnsService
	for name, inst := range known {
		if !inst.hasTXT || !inst.hasSRV || inst.id == "" || inst.pair == "" {
			continue
		}
		if !inst.fromPTR && !strings.HasSuffix(name, "._macbridge._tcp.local.") {
			continue
		}
		var targets []LANTarget
		for _, ip := range addrs[inst.target] {
			targets = append(targets, LANTarget{Host: ip, Port: inst.port})
		}
		targets = normalizeTargets(targets)
		if len(targets) == 0 {
			continue
		}
		services = append(services, dnsService{
			DeviceID: inst.id,
			PairID:   inst.pair,
			Name:     inst.display,
			Targets:  targets,
		})
	}
	sort.Slice(services, func(i, j int) bool {
		if services[i].DeviceID == services[j].DeviceID {
			return services[i].PairID < services[j].PairID
		}
		return services[i].DeviceID < services[j].DeviceID
	})
	return services, nil
}

func parseDNSRecords(packet []byte) ([]dnsRR, error) {
	if len(packet) < 12 {
		return nil, errDNS
	}
	qd := int(binary.BigEndian.Uint16(packet[4:6]))
	total := int(binary.BigEndian.Uint16(packet[6:8])) +
		int(binary.BigEndian.Uint16(packet[8:10])) +
		int(binary.BigEndian.Uint16(packet[10:12]))
	off := 12
	for i := 0; i < qd; i++ {
		_, next, err := readDNSName(packet, off)
		if err != nil {
			return nil, err
		}
		if next+4 > len(packet) {
			return nil, errDNS
		}
		off = next + 4
	}
	records := make([]dnsRR, 0, total)
	for i := 0; i < total; i++ {
		name, next, err := readDNSName(packet, off)
		if err != nil {
			return nil, err
		}
		if next+10 > len(packet) {
			return nil, errDNS
		}
		rdlen := int(binary.BigEndian.Uint16(packet[next+8 : next+10]))
		dataAt := next + 10
		if rdlen < 0 || dataAt+rdlen > len(packet) {
			return nil, errDNS
		}
		records = append(records, dnsRR{
			Name:   normDNSName(name),
			Type:   binary.BigEndian.Uint16(packet[next : next+2]),
			Class:  binary.BigEndian.Uint16(packet[next+2:next+4]) & dnsClassMask,
			Data:   packet[dataAt : dataAt+rdlen],
			DataAt: dataAt,
		})
		off = dataAt + rdlen
	}
	return records, nil
}

func readDNSName(packet []byte, off int) (string, int, error) {
	if off < 0 || off >= len(packet) {
		return "", off, errDNS
	}
	var labels []string
	jumped := false
	next := off
	for depth := 0; depth < 16; depth++ {
		if off >= len(packet) {
			return "", next, errDNS
		}
		n := int(packet[off])
		if n == 0 {
			if !jumped {
				next = off + 1
			}
			if len(labels) == 0 {
				return ".", next, nil
			}
			return strings.Join(labels, ".") + ".", next, nil
		}
		if n&0xC0 == 0xC0 {
			if off+1 >= len(packet) {
				return "", next, errDNS
			}
			ptr := int(n&^0xC0)<<8 | int(packet[off+1])
			if ptr < 0 || ptr >= len(packet) || ptr == off {
				return "", next, errDNS
			}
			if !jumped {
				next = off + 2
				jumped = true
			}
			off = ptr
			continue
		}
		if n&0xC0 != 0 {
			return "", next, errDNS
		}
		off++
		if off+n > len(packet) {
			return "", next, errDNS
		}
		labels = append(labels, string(packet[off:off+n]))
		off += n
	}
	return "", next, errDNS
}

func parseTXT(data []byte) map[string]string {
	out := map[string]string{}
	for len(data) > 0 {
		n := int(data[0])
		data = data[1:]
		if n > len(data) {
			break
		}
		item := string(data[:n])
		data = data[n:]
		key, value, ok := strings.Cut(item, "=")
		if ok && key != "" {
			out[key] = value
		}
	}
	return out
}

func normDNSName(name string) string {
	name = strings.ToLower(strings.TrimSpace(name))
	if name == "" || name == "." {
		return "."
	}
	if !strings.HasSuffix(name, ".") {
		name += "."
	}
	return name
}
