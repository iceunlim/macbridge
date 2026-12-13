package linux

import (
	"encoding/binary"
	"testing"
	"time"
)

func TestDNSNameCompressionPointer(t *testing.T) {
	// 12 字节头之后是 www.example.com，后面用压缩指针指回这个名字。
	pkt := make([]byte, 12)
	nameAt := len(pkt)
	pkt = append(pkt, 3, 'w', 'w', 'w', 7, 'e', 'x', 'a', 'm', 'p', 'l', 'e', 3, 'c', 'o', 'm', 0)
	pkt = append(pkt, byte(0xC0|((nameAt>>8)&0x3F)), byte(nameAt))
	got, next, err := readDNSName(pkt, nameAt)
	if err != nil || got != "www.example.com." {
		t.Fatalf("full name = %q err=%v", got, err)
	}
	pointed, nextPtr, err := readDNSName(pkt, next)
	if err != nil || pointed != "www.example.com." {
		t.Fatalf("pointer name = %q next=%d err=%v", pointed, nextPtr, err)
	}
	if nextPtr != next+2 {
		t.Fatalf("pointer should consume 2 bytes, next=%d want %d", nextPtr, next+2)
	}
}

func TestServiceAnnouncementKeepsOnlyPinnedMac(t *testing.T) {
	const (
		deviceID = "0123456789abcdef0123456789abcdef"
		pairID   = "pair-lan"
		otherID  = "ffffffffffffffffffffffffffffffff"
	)
	good := serviceAnnouncement(deviceID, pairID)
	if !containsCompressionPointer(good) {
		t.Fatal("fixture must use a DNS compression pointer")
	}
	got, err := EndpointsFromDNS(good, deviceID, pairID)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].Host != "192.168.1.10" || got[0].Port != 51234 {
		t.Fatalf("endpoint = %+v", got)
	}
	unknown, err := EndpointsFromDNS(serviceAnnouncement(otherID, pairID), deviceID, pairID)
	if err != nil {
		t.Fatal(err)
	}
	if len(unknown) != 0 {
		t.Fatalf("unknown device must be ignored, got %+v", unknown)
	}
	wrongPair, err := EndpointsFromDNS(good, deviceID, "other-pair")
	if err != nil {
		t.Fatal(err)
	}
	if len(wrongPair) != 0 {
		t.Fatalf("wrong pair must be ignored, got %+v", wrongPair)
	}
}

func TestDiscoveryKeepsEveryMacAndOnlyTrustsTheWhitelist(t *testing.T) {
	const (
		homeID   = "0123456789abcdef0123456789abcdef"
		officeID = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
		pairHome = "home"
	)
	browser := NewMDNSBrowser()
	var trusted []TrustedPeer
	browser.OnTrustedFound = func(peer TrustedPeer, targets []LANTarget) {
		if len(targets) == 0 {
			t.Errorf("trusted callback without targets: %+v", peer)
		}
		trusted = append(trusted, peer)
	}
	browser.SetTrusted([]TrustedPeer{{
		DeviceID: homeID,
		PairID:   pairHome,
		Name:     "Home",
		PubB64:   "aG9tZQ==",
	}})
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	browser.observe(serviceAnnouncementNamed(homeID, pairHome, "Home Mac"), now)
	browser.observe(serviceAnnouncementNamed(officeID, "office", "Office Mac"), now)
	snaps := browser.snapshotsAt(now)
	if len(snaps) != 2 {
		t.Fatalf("snapshots = %+v", snaps)
	}
	names := map[string]string{}
	for _, snap := range snaps {
		names[snap.DeviceID] = snap.Name
		if snap.Host != "192.168.1.10" || snap.Port != 51234 {
			t.Fatalf("address = %+v", snap)
		}
	}
	if names[homeID] != "Home Mac" || names[officeID] != "Office Mac" {
		t.Fatalf("names = %+v", names)
	}
	if len(trusted) != 1 || trusted[0].DeviceID != homeID || trusted[0].PairID != pairHome {
		t.Fatalf("trusted callbacks = %+v", trusted)
	}
	if len(browser.snapshotsAt(now.Add(60*time.Second))) != 2 {
		t.Fatal("a peer last seen 60s ago is still visible")
	}
	if len(browser.snapshotsAt(now.Add(61*time.Second))) != 0 {
		t.Fatal("peers unseen for more than 60s must expire")
	}
}

func TestTruncatedDNSPointerIsRejected(t *testing.T) {
	pkt := []byte{0xC0}
	if _, _, err := readDNSName(pkt, 0); err == nil {
		t.Fatal("truncated pointer must fail")
	}
}

func containsCompressionPointer(pkt []byte) bool {
	for _, b := range pkt {
		if b&0xC0 == 0xC0 {
			return true
		}
	}
	return false
}

func serviceAnnouncementNamed(deviceID, pairID, name string) []byte {
	return serviceAnnouncementWithTXT(deviceID, pairID, "name="+name)
}

// serviceAnnouncement 组一条真实的 DNS 响应：PTR、SRV、TXT、A，名字用压缩指针。
func serviceAnnouncement(deviceID, pairID string) []byte {
	return serviceAnnouncementWithTXT(deviceID, pairID)
}

func serviceAnnouncementWithTXT(deviceID, pairID string, extra ...string) []byte {
	pkt := make([]byte, 12)
	binary.BigEndian.PutUint16(pkt[2:4], 0x8400)
	binary.BigEndian.PutUint16(pkt[6:8], 1)
	binary.BigEndian.PutUint16(pkt[10:12], 3)

	serviceAt := len(pkt)
	pkt = appendDNSLabels(pkt, "_macbridge", "_tcp", "local")
	pkt = append(pkt, 0, dnsTypePTR, 0, dnsClassIN, 0, 0, 0, 120)
	rdAt := len(pkt)
	pkt = append(pkt, 0, 0)
	dataAt := len(pkt)
	instanceAt := len(pkt)
	pkt = append(pkt, 3, 'M', 'a', 'c')
	pkt = appendDNSPointer(pkt, serviceAt)
	binary.BigEndian.PutUint16(pkt[rdAt:rdAt+2], uint16(len(pkt)-dataAt))

	pkt = appendDNSPointer(pkt, instanceAt)
	pkt = append(pkt, 0, dnsTypeSRV, 0, dnsClassIN, 0, 0, 0, 120)
	srvRD := len(pkt)
	pkt = append(pkt, 0, 0)
	srvData := len(pkt)
	pkt = append(pkt, 0, 0, 0, 0, byte(51234>>8), byte(51234&0xff))
	targetAt := len(pkt)
	pkt = append(pkt, 2, 'm', 'b')
	pkt = appendDNSPointer(pkt, serviceAt+16) // local.
	binary.BigEndian.PutUint16(pkt[srvRD:srvRD+2], uint16(len(pkt)-srvData))

	txt := []string{"id=" + deviceID, "pair=" + pairID}
	txt = append(txt, extra...)
	txtBody := appendTXT(txt...)
	pkt = appendDNSPointer(pkt, instanceAt)
	pkt = append(pkt, 0, dnsTypeTXT, 0, dnsClassIN, 0, 0, 0, 120)
	pkt = append(pkt, byte(len(txtBody)>>8), byte(len(txtBody)))
	pkt = append(pkt, txtBody...)

	pkt = appendDNSPointer(pkt, targetAt)
	pkt = append(pkt, 0, dnsTypeA, 0, dnsClassIN, 0, 0, 0, 120, 0, 4, 192, 168, 1, 10)
	return pkt
}

func appendDNSLabels(buf []byte, labels ...string) []byte {
	for _, label := range labels {
		buf = append(buf, byte(len(label)))
		buf = append(buf, label...)
	}
	return append(buf, 0)
}

func appendDNSPointer(buf []byte, off int) []byte {
	return append(buf, byte(0xC0|((off>>8)&0x3F)), byte(off&0xFF))
}

func appendTXT(items ...string) []byte {
	var buf []byte
	for _, item := range items {
		buf = append(buf, byte(len(item)))
		buf = append(buf, item...)
	}
	return buf
}
