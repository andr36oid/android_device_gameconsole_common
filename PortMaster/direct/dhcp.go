package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"syscall"
	"time"
)

type dhcpLease struct {
	address, server, mask, router net.IP
	dns                           []net.IP
	seconds                       uint32
}

func dhcpPacket(kind byte, xid [4]byte, mac []byte, offer *dhcpLease) []byte {
	b := make([]byte, 240)
	b[0] = 1
	b[1] = 1
	b[2] = 6
	copy(b[4:8], xid[:])
	b[10] = 0x80
	copy(b[28:34], mac)
	copy(b[236:], []byte{99, 130, 83, 99})
	b = append(b, 53, 1, kind, 61, 7, 1)
	b = append(b, mac...)
	b = append(b, 55, 5, 1, 3, 6, 51, 54)
	if offer != nil {
		b = append(b, 50, 4)
		b = append(b, offer.address.To4()...)
		b = append(b, 54, 4)
		b = append(b, offer.server.To4()...)
	}
	return append(b, 255)
}
func dhcpReply(b []byte, xid [4]byte, mac []byte, want byte) (dhcpLease, error) {
	var l dhcpLease
	bad := errors.New("invalid DHCP reply")
	if len(b) < 240 || b[0] != 2 || b[1] != 1 || b[2] != 6 || !bytes.Equal(b[4:8], xid[:]) || !bytes.Equal(b[28:34], mac) || !bytes.Equal(b[236:240], []byte{99, 130, 83, 99}) {
		return l, bad
	}
	l.address = append(net.IP(nil), b[16:20]...)
	l.seconds = 3600
	kind := byte(0)
	for i := 240; i < len(b); {
		tag := b[i]
		i++
		if tag == 255 {
			break
		}
		if tag == 0 {
			continue
		}
		if i >= len(b) {
			return l, bad
		}
		n := int(b[i])
		i++
		if i+n > len(b) {
			return l, bad
		}
		v := b[i : i+n]
		i += n
		switch tag {
		case 53:
			if n == 1 {
				kind = v[0]
			}
		case 54:
			if n == 4 {
				l.server = append(net.IP(nil), v...)
			}
		case 1:
			if n == 4 {
				l.mask = append(net.IP(nil), v...)
			}
		case 3:
			if n >= 4 {
				l.router = append(net.IP(nil), v[:4]...)
			}
		case 6:
			if n%4 == 0 {
				for j := 0; j < n; j += 4 {
					l.dns = append(l.dns, append(net.IP(nil), v[j:j+4]...))
				}
			}
		case 51:
			if n == 4 {
				l.seconds = binary.BigEndian.Uint32(v)
			}
		}
	}
	if kind != want || l.address.IsUnspecified() || l.address.IsMulticast() || l.address.To4() == nil || l.server.To4() == nil {
		return l, bad
	}
	if l.seconds < 60 {
		l.seconds = 60
	}
	return l, nil
}
func acquireDHCP(ctx context.Context, iface string) (dhcpLease, error) {
	var none dhcpLease
	nic, e := net.InterfaceByName(iface)
	if e != nil || len(nic.HardwareAddr) != 6 {
		return none, errors.New("DHCP interface")
	}
	var xid [4]byte
	if _, e = rand.Read(xid[:]); e != nil {
		return none, e
	}
	// Link-layer DHCP works before the interface has an IPv4 address or route,
	// and does not compete with an Android/other-interface UDP port 68 socket.
	protocol := int(0x0008) // ETH_P_IP in network byte order on both console ABIs.
	fd, e := syscall.Socket(syscall.AF_PACKET, syscall.SOCK_DGRAM|syscall.SOCK_CLOEXEC, protocol)
	if e != nil {
		return none, e
	}
	defer syscall.Close(fd)
	if e = syscall.Bind(fd, &syscall.SockaddrLinklayer{Protocol: uint16(protocol), Ifindex: nic.Index}); e != nil {
		return none, e
	}
	if e = syscall.SetsockoptTimeval(fd, syscall.SOL_SOCKET, syscall.SO_RCVTIMEO, &syscall.Timeval{Sec: 1}); e != nil {
		return none, e
	}
	dest := &syscall.SockaddrLinklayer{Protocol: uint16(protocol), Ifindex: nic.Index, Halen: 6, Addr: [8]uint8{255, 255, 255, 255, 255, 255}}
	var offer *dhcpLease
	for attempt := 0; attempt < 6 && ctx.Err() == nil; attempt++ {
		kind, want := byte(1), byte(2)
		if offer != nil {
			kind, want = 3, 5
		}
		packet := dhcpPacket(kind, xid, nic.HardwareAddr, offer)
		if e = syscall.Sendto(fd, dhcpIPv4(packet, xid), 0, dest); e != nil {
			return none, e
		}
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) && ctx.Err() == nil {
			b := make([]byte, 1500)
			n, _, e := syscall.Recvfrom(fd, b, 0)
			if e != nil {
				if e == syscall.EINTR || e == syscall.EAGAIN {
					continue
				}
				return none, e
			}
			payload, e := dhcpIPv4Reply(b[:n])
			if e != nil {
				continue
			}
			l, e := dhcpReply(payload, xid, nic.HardwareAddr, want)
			if e != nil {
				continue
			}
			if want == 5 {
				if !l.server.Equal(offer.server) || !l.address.Equal(offer.address) {
					continue
				}
				return l, nil
			}
			offer = &l
			break
		}
	}
	return none, errors.New("DHCP unavailable")
}
func applyLease(ctx context.Context, iface string, l dhcpLease) error {
	ones, bits := net.IPMask(l.mask.To4()).Size()
	if bits != 32 || ones < 1 || ones > 30 {
		return errors.New("DHCP netmask")
	}
	address := fmt.Sprintf("%s/%d", l.address.String(), ones)
	if e := command(ctx, "/system/bin/ip", "-4", "addr", "replace", address, "dev", iface); e != nil {
		return e
	}
	if l.router.To4() != nil {
		if e := command(ctx, "/system/bin/ip", "-4", "route", "replace", "default", "via", l.router.String(), "dev", iface, "metric", "426"); e != nil {
			removeLease(iface, l)
			return e
		}
	}
	var dns strings.Builder
	for _, ip := range l.dns {
		if ip.To4() != nil && !ip.IsUnspecified() {
			fmt.Fprintf(&dns, "nameserver %s\n", ip.String())
		}
	}
	if e := os.MkdirAll("/data/misc/andr36oid-subsystem/direct", 0700); e != nil {
		removeLease(iface, l)
		return e
	}
	if e := os.WriteFile("/data/misc/andr36oid-subsystem/direct/resolv.conf", []byte(dns.String()), 0600); e != nil {
		removeLease(iface, l)
		return e
	}
	return nil
}
func removeLease(iface string, l dhcpLease) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	ones, bits := net.IPMask(l.mask.To4()).Size()
	if bits != 32 {
		return
	}
	if l.router.To4() != nil {
		command(ctx, "/system/bin/ip", "-4", "route", "del", "default", "via", l.router.String(), "dev", iface, "metric", "426")
	}
	command(ctx, "/system/bin/ip", "-4", "addr", "del", fmt.Sprintf("%s/%d", l.address.String(), ones), "dev", iface)
}

func ipv4Checksum(b []byte) uint16 {
	var sum uint32
	for len(b) >= 2 {
		sum += uint32(binary.BigEndian.Uint16(b))
		b = b[2:]
	}
	if len(b) > 0 {
		sum += uint32(b[0]) << 8
	}
	for sum>>16 != 0 {
		sum = (sum & 65535) + (sum >> 16)
	}
	return ^uint16(sum)
}
func dhcpIPv4(payload []byte, xid [4]byte) []byte {
	b := make([]byte, 28+len(payload))
	b[0] = 0x45
	b[8] = 64
	b[9] = 17
	copy(b[4:6], xid[2:])
	binary.BigEndian.PutUint16(b[2:4], uint16(len(b)))
	copy(b[16:20], []byte{255, 255, 255, 255})
	binary.BigEndian.PutUint16(b[10:12], ipv4Checksum(b[:20]))
	binary.BigEndian.PutUint16(b[20:22], 68)
	binary.BigEndian.PutUint16(b[22:24], 67)
	binary.BigEndian.PutUint16(b[24:26], uint16(8+len(payload)))
	copy(b[28:], payload)
	return b
}
func dhcpIPv4Reply(b []byte) ([]byte, error) {
	bad := errors.New("invalid DHCP IPv4 datagram")
	if len(b) < 28 || b[0]>>4 != 4 || b[9] != 17 {
		return nil, bad
	}
	header := int(b[0]&15) * 4
	total := int(binary.BigEndian.Uint16(b[2:4]))
	if header < 20 || header+8 > len(b) || total > len(b) || total < header+8 || binary.BigEndian.Uint16(b[6:8])&0x3fff != 0 || ipv4Checksum(b[:header]) != 0 {
		return nil, bad
	}
	u := b[header:total]
	length := int(binary.BigEndian.Uint16(u[4:6]))
	if binary.BigEndian.Uint16(u[:2]) != 67 || binary.BigEndian.Uint16(u[2:4]) != 68 || length < 8 || length > len(u) {
		return nil, bad
	}
	return u[8:length], nil
}
