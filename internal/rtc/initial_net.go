// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package rtc

import (
	"net"
	"runtime"
	"strings"
	"time"

	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/stdnet"
	"github.com/pion/webrtc/v4"
)

// Pion 4.4.9 calls TURN CreatePermission synchronously on its check loop,
// including for remote private host addresses which a public TURN must deny.
// Give the two host sockets one check interval plus signaling headroom. Only
// UDP TURN ListenPacket and TCP TURN DialTCP are gated. Host/STUN ListenUDP,
// DNS and all later restart allocations proceed without a per-address delay.
const initialDirectWindow = 300 * time.Millisecond

type initialNet struct {
	*stdnet.Net
	until time.Time
}

func initialNetwork(se *webrtc.SettingEngine, direct bool) {
	n, err := stdnet.NewNet()
	if err != nil {
		return
	}
	paths := &initialNet{Net: n}
	// On cellular-only Android there is no Wi-Fi fast path. Keep TURN
	// immediately available. Interface enumeration uses the same Android
	// provider as Pion rather than net.InterfaceAddrs (restricted netlink).
	if direct && runtime.GOOS == "android" {
		direct = false
		if list, err := n.Interfaces(); err == nil {
			for _, i := range list {
				if !strings.HasPrefix(i.Name, "wlan") || i.Flags&net.FlagUp == 0 {
					continue
				}
				addresses, _ := i.Addrs()
				for _, addr := range addresses {
					ip, _, _ := net.ParseCIDR(addr.String())
					if ip.IsGlobalUnicast() {
						direct = true
						break
					}
				}
			}
		}
	}
	if direct {
		paths.until = time.Now().Add(initialDirectWindow)
	}
	se.SetNet(paths)
}

func (n *initialNet) Interfaces() ([]*transport.Interface, error) {
	// stdnet normally snapshots interfaces at agent creation. A phone may
	// acquire a different address between initial gathering and ICE restart.
	// Do not mutate a shared slice while parallel gatherers are using it.
	if runtime.GOOS == "android" && time.Now().After(n.until) {
		current, err := stdnet.NewNet()
		if err != nil {
			return nil, err
		}
		return current.Interfaces()
	}
	return n.Net.Interfaces()
}
func (n *initialNet) waitForDirect() {
	if left := time.Until(n.until); left > 0 {
		<-time.After(left)
	}
}

// Video keyframes and high-bitrate frames can arrive/depart in multi-hundred-KB
// bursts. Default OS UDP socket buffers (Windows 64 KiB send/recv, Ubuntu
// 212 KiB, macOS 786 KiB) overflow on reception or throttle WSASendTo under
// bursts. Request 4 MiB with graceful fallback for lower kernel caps.
var iceUDPBufferSizes = [...]int{4 << 20, 2 << 20, 1 << 20}

func sizeICEUDPConn(c interface {
	SetReadBuffer(int) error
	SetWriteBuffer(int) error
}) {
	if runtime.GOOS == "android" {
		return
	}
	// strategy: S2
	for _, size := range iceUDPBufferSizes {
		if c.SetReadBuffer(size) == nil {
			break
		}
	}
	for _, size := range iceUDPBufferSizes {
		if c.SetWriteBuffer(size) == nil {
			break
		}
	}
}

func (n *initialNet) ListenUDP(network string, addr *net.UDPAddr) (transport.UDPConn, error) {
	c, err := n.Net.ListenUDP(network, addr)
	if err != nil {
		return nil, err
	}
	sizeICEUDPConn(c)
	return c, nil
}

func (n *initialNet) ListenPacket(network, address string) (net.PacketConn, error) {
	n.waitForDirect()
	pc, err := n.Net.ListenPacket(network, address)
	if err != nil {
		return nil, err
	}
	if u, ok := pc.(*net.UDPConn); ok {
		sizeICEUDPConn(u)
	}
	return relayPacketConn{pc}, nil
}
func (n *initialNet) DialTCP(network string, local, remote *net.TCPAddr) (transport.TCPConn, error) {
	n.waitForDirect()
	c, err := n.Net.DialTCP(network, local, remote)
	if err != nil {
		return nil, err
	}
	return relayTCPConn{c}, nil
}
