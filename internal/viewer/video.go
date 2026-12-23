// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"bytes"
	"strings"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/interceptor"
	"github.com/pion/rtcp"
	"github.com/pion/rtp"
	"github.com/pion/rtp/codecs"
	"github.com/pion/webrtc/v4"
)

const (
	// High-detail 1080p60/2K120 H.265 IDR frames reach 300-519 KB (~250-440 RTP
	// packets at ~1,180 B/pkt). Leave room for the full burst while waiting
	// for retransmissions. Skip remaining gaps once a frame has expired.
	// In-order frames still drain immediately with zero added latency.
	maxVideoReorder = 512
	// While waiting for a keyframe (needIDR), hold at least 1,024 packets (~1.2 MB)
	// so a 300-700 KB IDR plus 60-300 ms of following P-frames survive NACK/RTX.
	keyframeReorderFloor = 1024
	// Large IDR bursts (350-519 KB) paced at 15 Mbps (1.5x = 22.5 Mbps) take up to
	// ~185 ms to drain, and retransmissions queue behind them in the pacer FIFO; a
	// second NACK round (needed on ~50% of 400-pkt IDRs at 3% loss) lands around
	// 220-280 ms. Allow up to maxVideoReorderWait (300 ms) only while needIDR is
	// set and an IDR or large burst (>=128 packets) is in flight.
	keyframeReorderWait      = maxVideoReorderWait
	keyframeBurstPacketCount = 128
	// 500 Mbps of 1,200-byte RTP packets is about 52,000 packets per second.
	// Keep the high-rate window large enough for the 300 ms repair deadline.
	maxHighRateReorder = 16384
	// How long a gap may wait for its retransmission (NACK) before the frame
	// is given up and a keyframe requested: at least videoReorderWait, more
	// on slower routes (one NACK tick plus about 1.5 round trips).
	videoReorderWait    = 60 * time.Millisecond
	maxVideoReorderWait = 300 * time.Millisecond
	// How often a missing packet is asked for again (see gapNACK).
	nackInterval          = 20 * time.Millisecond
	keyframeRetryInterval = 500 * time.Millisecond
)

// reorderWaitFor sizes the wait for a gap from the route's round trip.
func reorderWaitFor(rtt time.Duration) time.Duration {
	return hostio.RepairWait(rtt)
}

// Video carries its own frame boundary in the RTP marker bit. Presentation in
// the native viewer is immediate, so no future RTP timestamp is needed.
type videoAssembler struct {
	pending  map[uint16]*rtp.Packet
	arrivals map[uint16]time.Time
	next     uint16
	started  bool
	gapStart time.Time
	due      time.Time
	frame    videoFrame
	// A late tail may still complete in sequence after a keyframe request.
	tailStalled bool
	needIDR     bool
	wait        time.Duration // zero: videoReorderWait
	reorder     int
	// now: the arrival being processed; assembled: see receiveVideoFrames.
	now       time.Time
	assembled func(time.Duration)
	timedEmit func([]byte, time.Time) bool
	hevc      bool // H.265 payloads (RFC 7798).
	av1       bool
}

type videoFrame struct {
	active, discard, fragmented bool
	timestamp                   uint32
	first                       time.Time // arrival of its first packet
	wireBytes                   int
	data                        []byte
	h264                        codecs.H264Packet
	h265                        codecs.H265Depacketizer
	av1                         codecs.AV1Depacketizer
}

// receiveVideoFrames emits only complete access units, allowing a caller to
// fence output by peer before an assembled frame reaches the renderer.
// [assembled] (optional) gets each emitted frame's first-packet-to-complete time.
func receiveVideoFrames(pc *webrtc.PeerConnection, track *webrtc.TrackRemote, emit func([]byte, time.Time), assembled func(time.Duration)) {
	mime := track.Codec().MimeType
	output := newFrameQueue(emit)
	defer output.close()
	a := videoAssembler{
		pending: make(map[uint16]*rtp.Packet), assembled: assembled,
		timedEmit: func(data []byte, first time.Time) bool {
			return output.push(time.Now(), data, first)
		},
		hevc: strings.EqualFold(mime, webrtc.MimeTypeH265), av1: strings.EqualFold(mime, webrtc.MimeTypeAV1),
	}
	type rtpReadResult struct {
		pkt   *rtp.Packet
		attrs interceptor.Attributes
		mime  string
		err   error
	}
	rtpCh := make(chan rtpReadResult, 64)
	go func() {
		defer close(rtpCh)
		for {
			pkt, attrs, err := track.ReadRTP()
			var pktMime string
			if err == nil {
				pktMime = track.Codec().MimeType
			}
			rtpCh <- rtpReadResult{pkt: pkt, attrs: attrs, mime: pktMime, err: err}
			if err != nil {
				return
			}
		}
	}()
	ssrc, payloadType := uint32(track.SSRC()), uint8(track.PayloadType())
	var fecRec *fecReceiver
	var fecCh <-chan *rtp.Packet
	if entry, ok := viewerFECs.Load(pc); ok {
		fecRec = entry.(*fecReceiver)
		fecCh = fecRec.attach(ssrc)
		defer fecRec.detach(ssrc)
	}
	var timer *time.Timer
	var timerArmed bool
	stopTimer := func() {
		if timerArmed {
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timerArmed = false
		}
	}
	defer stopTimer()

	var installedDeadline, lastPLI, lastRTT time.Time
	receiveWindow := time.Now()
	var receivedPackets int
	var gaps gapNACK
	var repairs <-chan *rtp.Packet
	for {
		deadline := a.readDeadline(lastPLI)
		if next := gaps.due(); !tickNACK && !next.IsZero() && (deadline.IsZero() || next.Before(deadline)) {
			deadline = next
		}
		if deadline != installedDeadline {
			stopTimer()
			if !deadline.IsZero() {
				d := max(time.Duration(0), time.Until(deadline))
				if timer == nil {
					timer = time.NewTimer(d)
				} else {
					timer.Reset(d)
				}
				timerArmed = true
			}
			installedDeadline = deadline
		}
		var timerCh <-chan time.Time
		if timerArmed {
			timerCh = timer.C
		}
		var now time.Time
		wasNeedIDR := a.needIDR
		select {
		case res, ok := <-rtpCh:
			if !ok || res.err != nil {
				return
			}
			now = time.Now()
			receivedPackets++
			if res.pkt.PayloadType != payloadType {
				nextMime := res.mime
				nextHEVC := strings.EqualFold(nextMime, webrtc.MimeTypeH265)
				nextAV1 := strings.EqualFold(nextMime, webrtc.MimeTypeAV1)
				if nextHEVC != a.hevc || nextAV1 != a.av1 {
					a.hevc, a.av1 = nextHEVC, nextAV1
					a.frame = videoFrame{}
					clear(a.pending)
					a.started = false
					a.needIDR = true
					a.tailStalled = false
					a.due = time.Time{}
					gaps = gapNACK{}
				}
				payloadType = res.pkt.PayloadType
			}
			if repairs == nil && !lateRepairs {
				repairs = repairsFor(res.attrs, track)
			}
			if fecRec != nil {
				fecRec.onMedia(res.pkt)
			}
			gaps.note(res.pkt.SequenceNumber, now)
			a.push(res.pkt, now, nil)
		case rec := <-fecCh:
			now = time.Now()
			receivedPackets++
			gaps.note(rec.SequenceNumber, now)
			a.push(rec, now, nil)
		case rec := <-repairs:
			now = time.Now()
			rec.SSRC, rec.PayloadType = ssrc, payloadType
			if fecRec != nil {
				fecRec.onMedia(rec)
			}
			gaps.note(rec.SequenceNumber, now)
			a.push(rec, now, nil)
		case <-timerCh:
			timerArmed = false
			installedDeadline = time.Time{}
			now = time.Now()
			if !a.due.IsZero() && !now.Before(a.due) {
				a.expire(now, nil)
			}
		}
		if a.started {
			gaps.pruneBefore(a.next)
		}
		if wasNeedIDR && !a.needIDR {
			// Recovery completed; allow an immediate PLI if another burst hits soon.
			lastPLI = time.Time{}
		}
		if !tickNACK {
			if ask := gaps.take(now); len(ask) > 0 {
				requestVideoRepairs(pc, track, ask)
			}
		}
		if now.Sub(lastRTT) >= time.Second {
			lastRTT = now
			if stats, ok := pc.SCTP().Transport().ICETransport().GetSelectedCandidatePairStats(); ok && stats.CurrentRoundTripTime > 0 {
				rtt := time.Duration(stats.CurrentRoundTripTime * float64(time.Second))
				a.wait = reorderWaitFor(rtt)
				gaps.setRTT(rtt)
			}
		}
		if elapsed := now.Sub(receiveWindow); elapsed >= 250*time.Millisecond {
			a.updateReorderWindow(receivedPackets, elapsed)
			receivedPackets, receiveWindow = 0, now
		}
		if (a.needIDR || a.tailStalled) && now.Sub(lastPLI) >= keyframeRetryInterval {
			requestVideoKeyframe(pc, track)
			lastPLI = now
		}
	}
}

func requestVideoKeyframe(pc *webrtc.PeerConnection, track *webrtc.TrackRemote) {
	_ = pc.WriteRTCP([]rtcp.Packet{&rtcp.PictureLossIndication{MediaSSRC: uint32(track.SSRC())}})
}

// While waiting for a reference picture, retry even if the previous PLI or
// its reply was lost and the desktop has stopped producing new pictures.
// A healthy, idle desktop can still block indefinitely without requesting IDRs.
func (a *videoAssembler) readDeadline(lastPLI time.Time) time.Time {
	if a.needIDR || a.tailStalled {
		retry := lastPLI.Add(keyframeRetryInterval)
		if a.due.IsZero() || retry.Before(a.due) {
			return retry
		}
	}
	return a.due
}

// updateReorderWindow sizes the receive window to hold a gap for the whole
// repair wait at the current packet rate, with 3x margin because pacing bursts
// (an IDR leaves at the pacer's 1.5x) run above the 250 ms average. Floor is
// maxVideoReorder (512 packets, 1024 while needIDR) so a 300-519 KB IDR never
// overflows its own reorder window before NACK/RTX arrives.
func (a *videoAssembler) updateReorderWindow(packets int, elapsed time.Duration) {
	wait := max(a.wait, videoReorderWait)
	a.reorder = max(maxVideoReorder, min(maxHighRateReorder, int(3*float64(packets)*float64(wait)/float64(elapsed))))
}

func (a *videoAssembler) reorderWindow() int {
	w := max(maxVideoReorder, a.reorder)
	if a.needIDR {
		w = max(w, keyframeReorderFloor)
	}
	return w
}

func (a *videoAssembler) gapWait() time.Duration {
	// strategy: V2
	wait := a.wait
	if wait == 0 {
		wait = videoReorderWait
	}
	if a.needIDR && (len(a.pending) >= keyframeBurstPacketCount || (a.frame.active && !a.frame.discard && a.isKeyframe(a.frame.data))) {
		return min(maxVideoReorderWait, max(wait, keyframeReorderWait))
	}
	return wait
}

func (a *videoAssembler) push(packet *rtp.Packet, now time.Time, emit func([]byte)) {
	a.now = now
	seq := packet.SequenceNumber
	if !a.started {
		if len(packet.Payload) == 0 {
			return
		}
		if len(a.pending) == 0 {
			a.next = seq
		}
	}
	distance := int(int16(seq - a.next))
	window := a.reorderWindow()
	if distance < 0 {
		if a.started || distance <= -window {
			return // Duplicate or too late for the current receive window.
		}
		a.next = seq
	}
	if distance >= window || len(a.pending) >= window {
		clear(a.pending)
		clear(a.arrivals)
		a.next = seq
		a.markLoss(packet.Timestamp)
		a.started = true
	}
	if _, duplicate := a.pending[seq]; duplicate {
		return
	}
	if a.arrivals == nil {
		a.arrivals = make(map[uint16]time.Time)
	}
	a.pending[seq] = packet
	a.arrivals[seq] = now
	if !a.started {
		if !a.partitionHead(a.pending[a.next].Payload) {
			a.arm(now, false)
			return
		}
		a.started = true
	}
	if a.needIDR {
		a.skipToKeyframe(packet)
	}
	a.drain(now, emit)
}

// skipToKeyframe drops everything older once a complete keyframe is buffered.
// The older pictures cannot be shown without a reference, yet each of their
// gaps would hold the keyframe back for another reorder wait.
func (a *videoAssembler) skipToKeyframe(packet *rtp.Packet) {
	// strategy: V3
	same := func(seq uint16) bool {
		p := a.pending[seq]
		return p != nil && p.Timestamp == packet.Timestamp
	}
	first, last := packet.SequenceNumber, packet.SequenceNumber
	for same(first - 1) {
		first--
	}
	if first == a.next {
		return
	}
	missingPrev := a.pending[first-1] == nil
	if missingPrev && (len(a.pending[first].Payload) == 0 || !a.partitionHead(a.pending[first].Payload)) {
		return
	}
	for !a.pending[last].Marker {
		if last++; !same(last) {
			return
		}
	}
	held := a.frame
	a.frame = videoFrame{}
	complete := true
	for seq := first; complete && seq != last+1; seq++ {
		complete = len(a.pending[seq].Payload) == 0 || a.appendPayload(a.pending[seq].Payload)
	}
	if !complete || a.frame.fragmented || !a.isKeyframe(a.frame.data) || (missingPrev && !a.hasKeyframeHead(a.frame.data)) {
		a.frame = held
		return
	}
	a.frame = videoFrame{}
	for seq := range a.pending {
		if int16(seq-first) < 0 {
			delete(a.pending, seq)
			delete(a.arrivals, seq)
		}
	}
	a.next, a.tailStalled = first, false
}

func (a *videoAssembler) drain(now time.Time, emit func([]byte)) {
	before := a.next
	for packet := a.pending[a.next]; packet != nil; packet = a.pending[a.next] {
		arrived := a.arrivals[a.next]
		delete(a.pending, a.next)
		delete(a.arrivals, a.next)
		a.next++
		a.consume(packet, arrived, emit)
	}
	if a.next != before {
		a.tailStalled = false
	}
	a.arm(now, a.next != before)
}

func (a *videoAssembler) arm(now time.Time, advanced bool) {
	if len(a.pending) == 0 && (!a.frame.active || a.frame.discard) {
		a.due = time.Time{}
		a.gapStart = time.Time{}
		return
	}
	if advanced || a.due.IsZero() {
		a.gapStart = now
		a.due = now.Add(a.gapWait())
		return
	}
	if !a.gapStart.IsZero() {
		if extended := a.gapStart.Add(a.gapWait()); extended.After(a.due) {
			a.due = extended
		}
	}
}

func (a *videoAssembler) expire(now time.Time, emit func([]byte)) {
	a.now = now
	a.due = time.Time{}
	a.gapStart = time.Time{}
	if len(a.pending) == 0 {
		// No higher sequence number has arrived. Request a refresh in case the
		// tail is lost, but keep it eligible to complete after a pacing pause.
		a.tailStalled = a.frame.active && !a.frame.discard
		return
	}
	nearest := a.nearestPending()
	// Lost padding shares the video sequence space during ICE migration.
	// Even a previously healthy stream can have a complete refresh picture
	// right after the gap. Require the same head and marker checks as when
	// already waiting for an IDR, never jumping into a partially read frame.
	if a.started && (!a.frame.active || a.frame.timestamp != nearest.Timestamp) {
		a.skipToKeyframe(nearest)
		if a.next == nearest.SequenceNumber {
			a.drain(now, emit)
			return
		}
	}
	// Without proof of a complete head, discard the first affected frame.
	deadTimestamp := nearest.Timestamp
	a.next = nearest.SequenceNumber
	a.started = true
	a.markLoss(deadTimestamp)
	a.drain(now, emit)
	// Do not spend another full reorder wait on subsequent missing packets of
	// the exact same already-discarded frame (e.g., 10+ lost packets in one
	// unrecoverable 400-packet IDR would otherwise stall recovery for 2-3 s).
	for len(a.pending) > 0 && a.frame.active && a.frame.discard && a.frame.timestamp == deadTimestamp {
		next := a.nearestPending()
		if next.Timestamp != deadTimestamp {
			break
		}
		a.next = next.SequenceNumber
		a.drain(now, emit)
	}
}

func (a *videoAssembler) nearestPending() *rtp.Packet {
	var nearest *rtp.Packet
	for _, packet := range a.pending {
		if nearest == nil || packet.SequenceNumber-a.next < nearest.SequenceNumber-a.next {
			nearest = packet
		}
	}
	return nearest
}

func (a *videoAssembler) markLoss(timestamp uint32) {
	a.frame = videoFrame{active: true, discard: true, timestamp: timestamp}
	a.needIDR = true
}

func (a *videoAssembler) consume(packet *rtp.Packet, arrived time.Time, emit func([]byte)) {
	if len(packet.Payload) == 0 { // RTP padding still advances the sequence.
		return
	}
	frame := &a.frame
	if !frame.active || frame.timestamp != packet.Timestamp {
		if frame.active && !frame.discard {
			a.needIDR = true
		}
		*frame = videoFrame{active: true, timestamp: packet.Timestamp, first: arrived}
	} else if !arrived.IsZero() && (frame.first.IsZero() || arrived.Before(frame.first)) {
		frame.first = arrived
	}
	if !frame.discard && !a.appendPayload(packet.Payload) {
		a.markLoss(packet.Timestamp)
	}
	if !packet.Marker {
		return
	}
	if !frame.discard && (frame.fragmented || len(frame.data) == 0) {
		a.markLoss(packet.Timestamp)
	}
	if !frame.discard && (!a.needIDR || a.isKeyframe(frame.data)) {
		// A rejected AU also cleared its predecessors from the decoder queue.
		// Close the reference gate before drain can consume another buffered AU.
		a.needIDR = a.timedEmit != nil && !a.timedEmit(frame.data, frame.first)
		if a.timedEmit == nil && emit != nil {
			emit(frame.data)
		}
		if a.assembled != nil && !frame.first.IsZero() && !a.now.IsZero() {
			a.assembled(a.now.Sub(frame.first))
		}
	}
	*frame = videoFrame{}
}

func (a *videoAssembler) isKeyframe(data []byte) bool {
	if a.av1 {
		_, ok := hostio.AV1Format(data)
		return ok
	}
	return hostio.ContainsIDR(data)
}

// hasKeyframeHead checks that the assembled keyframe begins with its parameter
// set (H.264 SPS, H.265 VPS/SPS, or AV1 sequence header), proving the head
// packet is intact even when the preceding frame's last packet was lost.
func (a *videoAssembler) hasKeyframeHead(data []byte) bool {
	if a.av1 {
		_, ok := hostio.AV1Format(data)
		return ok
	}
	i := bytes.Index(data, []byte{0, 0, 1})
	if i < 0 || i+3 >= len(data) {
		return false
	}
	first := data[i+3]
	if a.hevc {
		nal := first >> 1 & 0x3F
		return nal == 32 || nal == 33
	}
	return first&31 == 7
}

func (a *videoAssembler) appendPayload(payload []byte) bool {
	f := &a.frame
	if !a.av1 {
		return f.append(payload, a.hevc)
	}
	f.wireBytes += len(payload)
	if f.wireBytes > hostio.MaxFrame || (payload[0]&0x80 != 0) != f.fragmented {
		return false
	}
	data, err := f.av1.Unmarshal(payload)
	if err != nil || len(f.data)+len(data) > hostio.MaxFrame-8 {
		return false
	}
	f.fragmented = f.av1.Y
	f.data = append(f.data, data...)
	return true
}

func (a *videoAssembler) partitionHead(payload []byte) bool {
	if a.av1 {
		var decoder codecs.AV1Depacketizer
		return decoder.IsPartitionHead(payload)
	}
	if a.hevc {
		var d codecs.H265Depacketizer
		return d.IsPartitionHead(payload)
	}
	var d codecs.H264Packet
	return d.IsPartitionHead(payload)
}

func (f *videoFrame) append(payload []byte, hevc bool) bool {
	f.wireBytes += len(payload)
	if f.wireBytes > hostio.MaxFrame {
		return false
	}
	// Fragmentation units: H.264 FU-A (type 28, FU header in byte 1) or
	// H.265 FU (type 49, FU header in byte 2).
	fu, header := payload[0]&31 == 28, 1
	if hevc {
		fu, header = len(payload) >= 2 && payload[0]>>1&0x3F == 49, 2
	}
	if fu {
		if len(payload) < header+2 {
			return false
		}
		start, end := payload[header]&0x80 != 0, payload[header]&0x40 != 0
		if start == f.fragmented || start && end {
			return false
		}
		f.fragmented = !end
	} else if f.fragmented {
		return false
	}
	var data []byte
	var err error
	if hevc {
		data, err = f.h265.Unmarshal(payload)
	} else {
		data, err = f.h264.Unmarshal(payload)
	}
	if err != nil || len(f.data)+len(data) > hostio.MaxFrame {
		return false
	}
	f.data = append(f.data, data...)
	return true
}

// hasPictureNAL reports whether an Annex B access unit contains a coded
// picture. Both three- and four-byte start codes are accepted. Multiple slices
// in the same access unit still represent one received frame.
func hasPictureNAL(data []byte) bool {
	for {
		start := bytes.Index(data, []byte{0, 0, 1})
		if start < 0 || start+3 >= len(data) {
			return false
		}
		data = data[start+3:]
		if typ := data[0] & 31; typ >= 1 && typ <= 5 {
			return true
		}
		// H.265 picture (VCL types 0-21, layer 0, temporal id 0: header
		// byte 1 is 01). Even header bytes are not H.264 slices; the H.264
		// even types that could alias (SEI 06, PPS 68) fail one of the tests.
		if len(data) > 1 && data[0]&0x81 == 0 && data[0]>>1 <= 21 && data[1] == 1 {
			return true
		}
	}
}

func receive(pc *webrtc.PeerConnection, track *webrtc.TrackRemote, output *routeMedia) {
	switch track.Codec().MimeType {
	case webrtc.MimeTypeH264, webrtc.MimeTypeH265:
		codec := hostio.CodecH264
		if track.Codec().MimeType == webrtc.MimeTypeH265 {
			codec = hostio.HEVCCodecFromFMTP(track.Codec().SDPFmtpLine)
			if codec == "" {
				return
			}
		}
		receiveVideoFrames(pc, track, func(data []byte, first time.Time) { output.videoForCodec(pc, codec, data, first) }, output.noteAssemble)
	case webrtc.MimeTypeAV1:
		var format [8]byte
		receiveVideoFrames(pc, track, func(data []byte, first time.Time) {
			if next, ok := hostio.AV1Format(data); ok {
				format = next
			}
			if format[4] != 0 {
				output.videoAV1(pc, format, data, first)
			}
		}, output.noteAssemble)
	case webrtc.MimeTypeOpus:
		receiveOpus(track, func(data []byte) { output.audio(pc, data) })
	}
}
