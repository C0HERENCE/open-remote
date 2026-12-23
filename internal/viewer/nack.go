// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"encoding/binary"
	"strings"
	"sync"
	"time"

	"github.com/pion/interceptor"
	"github.com/pion/rtcp"
	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

const (
	// How long a missing sequence number may still turn up by itself: packets
	// swap places on Wi-Fi, and the parity of its group follows within 1 ms.
	nackReorderWait = time.Millisecond
	// A gap that is still open after three requests needs the fourth: nothing
	// is asked for again once it is repaired.
	nackMaxTries = 4
)

type nackGap struct {
	seq   uint16
	due   time.Time
	tries int
}

// gapNACK asks for a missing packet as soon as a later one shows the gap.
// Pion's generator looks every nackInterval, so a 2K90 picture waited for the
// next look and the pictures behind it came out in one burst (3% loss: 25 gaps
// under 7 ms a second). It sits behind the RTX and parity repairs, unlike
// Pion's, and stops asking for a packet once any of them delivered it.
type gapNACK struct {
	started       bool
	highest       uint16
	retryInterval time.Duration
	gaps          []nackGap // by sequence number; due times rise too, except for retries
}

// setRTT adapts the NACK retry cadence to the observed round-trip time so
// retries are not exhausted in 61 ms during a Wi-Fi RTT spike.
func (g *gapNACK) setRTT(rtt time.Duration) {
	g.retryInterval = max(nackInterval, min(75*time.Millisecond, rtt/2))
}

// pruneBefore drops missing sequence numbers older than next once the video
// assembler has expired or skipped past them, preventing futile RTX traffic
// for discarded frames from blocking host keyframe recovery.
func (g *gapNACK) pruneBefore(next uint16) {
	if len(g.gaps) == 0 {
		return
	}
	kept := g.gaps[:0]
	for _, gap := range g.gaps {
		if int16(gap.seq-next) >= 0 {
			kept = append(kept, gap)
		}
	}
	g.gaps = kept
}

// note takes every packet that reaches the assembler, repairs included.
func (g *gapNACK) note(seq uint16, now time.Time) {
	if !g.started {
		g.started, g.highest = true, seq
		return
	}
	ahead := int(int16(seq - g.highest))
	if ahead <= 0 {
		for i := range g.gaps {
			if g.gaps[i].seq == seq {
				g.gaps = append(g.gaps[:i], g.gaps[i+1:]...)
				break
			}
		}
		return
	}
	if ahead > maxHighRateReorder/2 { // a new stream, not a gap
		g.gaps = g.gaps[:0]
	} else {
		for missing := g.highest + 1; missing != seq; missing++ {
			g.gaps = append(g.gaps, nackGap{seq: missing, due: now.Add(nackReorderWait)})
		}
	}
	g.highest = seq
}

// due is when take has something to ask for; zero if never.
func (g *gapNACK) due() (next time.Time) {
	for _, gap := range g.gaps {
		if next.IsZero() || gap.due.Before(next) {
			next = gap.due
		}
	}
	return next
}

// take returns the sequence numbers to request now, at most nackMaxTries times
// each.
func (g *gapNACK) take(now time.Time) (ask []uint16) {
	// strategy: V1
	retry := g.retryInterval
	if retry < nackInterval {
		retry = nackInterval
	}
	kept := g.gaps[:0]
	for _, gap := range g.gaps {
		if !now.Before(gap.due) {
			ask = append(ask, gap.seq)
			// The request may be lost too, and on a long route the host turns
			// a late one down, so do not wait a round trip: the host resends a
			// packet only once per RTT + 5 ms. Repeats every 14 ms on a LAN
			// prolonged the pause when a link became slow.
			gap.due = now.Add(retry)
			if gap.tries++; gap.tries >= nackMaxTries {
				continue
			}
		}
		kept = append(kept, gap)
	}
	g.gaps = kept
	return ask
}

func requestVideoRepairs(pc *webrtc.PeerConnection, track *webrtc.TrackRemote, seqs []uint16) {
	// 250 pairs stay inside one datagram.
	for pairs := rtcp.NackPairsFromSequenceNumbers(seqs); len(pairs) > 0; {
		n := min(250, len(pairs))
		_ = pc.WriteRTCP([]rtcp.Packet{&rtcp.TransportLayerNack{MediaSSRC: uint32(track.SSRC()), Nacks: pairs[:n]}})
		pairs = pairs[n:]
	}
}

// repairTap hands a retransmission over the moment it arrives. Pion keeps it
// in a queue that TrackRemote.Read only looks at before it blocks for the next
// media packet, so the last repair of a picture came out with the first packet
// of the next one, a whole frame interval late.
type repairTap struct {
	interceptor.NoOp
	mu   sync.Mutex
	subs map[uint32]chan *rtp.Packet // by RTX SSRC
}

type repairTapKey struct{}

type repairTapFactory struct{}

func (repairTapFactory) NewInterceptor(string) (interceptor.Interceptor, error) {
	return &repairTap{subs: make(map[uint32]chan *rtp.Packet)}, nil
}

func (t *repairTap) BindRemoteStream(info *interceptor.StreamInfo, reader interceptor.RTPReader) interceptor.RTPReader {
	if !strings.HasPrefix(strings.ToLower(info.MimeType), "video/") {
		return reader
	}
	return interceptor.RTPReaderFunc(func(b []byte, a interceptor.Attributes) (int, interceptor.Attributes, error) {
		n, a, err := reader.Read(b, a)
		if err != nil {
			return n, a, err
		}
		t.mu.Lock()
		out := t.subs[info.SSRC]
		t.mu.Unlock()
		if out != nil {
			if packet := repairedPacket(b[:n]); packet != nil {
				select {
				case out <- packet:
				default: // Pion's own queue still has it
				}
			}
			return n, a, nil
		}
		if a == nil {
			a = make(interceptor.Attributes, 1)
		}
		a.Set(repairTapKey{}, t)
		return n, a, nil
	})
}

// repairsFor finds the tap through a media packet's attributes. Packets come
// out with the media stream's sequence number; Pion delivers each again later.
func repairsFor(a interceptor.Attributes, track *webrtc.TrackRemote) <-chan *rtp.Packet {
	t, ok := a.Get(repairTapKey{}).(*repairTap)
	if !ok || !track.HasRTX() {
		return nil
	}
	out := make(chan *rtp.Packet, 64)
	t.mu.Lock()
	t.subs[uint32(track.RtxSSRC())] = out
	t.mu.Unlock()
	return out
}

// repairedPacket undoes the RFC 4588 wrapping.
func repairedPacket(raw []byte) *rtp.Packet {
	packet := &rtp.Packet{}
	if packet.Unmarshal(append([]byte(nil), raw...)) != nil || len(packet.Payload) < 2 {
		return nil
	}
	packet.SequenceNumber = binary.BigEndian.Uint16(packet.Payload)
	packet.Payload = packet.Payload[2:]
	return packet
}
