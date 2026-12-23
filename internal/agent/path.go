// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"sync/atomic"
	"time"

	"github.com/pepedd864/open-remote/internal/agent/gcc"
	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/interceptor"
	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

// Route selection affects only the optional TURN ceiling and evidence epoch.
func (s *hostSession) updatePath() {
	if !s.connected || s.recovery.Timeout != nil {
		return
	}
	pc := s.activePeer.Load()
	if pc == nil {
		return
	}
	if entry, ok := senderPacers.Load(pc); ok {
		p := entry.(*measuredPacer)
		selected := route(pc)
		if s.approved.RelayOnly {
			selected = "relay"
		}
		if selected == "unknown" {
			selected = s.pathName
		}
		reset := s.pathPeer != pc || s.pathName != selected && s.pathName != ""
		checkNIC := s.pathPeer != pc || s.pathName != selected
		s.pathPeer, s.pathName = pc, selected
		ceiling := min(s.qualityCeiling, s.supportedBitrate())
		p.setCeiling(ceiling, selected == "direct")
		p.setRelayBudget(s.relayBudgetForRoute(selected))
		now := time.Now()
		// strategy: T2
		if checkNIC {
			_, kind := selectedLocalNic(pc)
			p.bounded.wifi.Store(selected == "direct" && kind == "wifi")
		}
		if reset {
			s.pathStarted = now
			s.clearRejection()
			s.adaptation.resetEvidence(now)
			s.wireWindow = time.Time{}
			s.rttWin = rttWindow{}
			p.resetEvidence(now)
			setPeerLoss(pc, 0)
		}
		if p.refreshPath != nil {
			s.lastEstimate, s.estimateStale = p.refreshPath(now, reset)
			s.estimateReceived = true
		}
	}
}

func (s *hostSession) relayBudgetForRoute(selected string) int {
	if selected != "relay" {
		return 0
	}
	// This is the wire budget, not a payload target. Do not undo the
	// 15% headroom with bandwidthForVideo, even when GCC is optimistic.
	ceiling := min(s.qualityCeiling, s.supportedBitrate(), s.relayProfile.MaxBitrate)
	if ceiling <= 0 {
		return 0
	}
	return ceiling
}

func (p *measuredPacer) setRelayBudget(budget int) {
	previous := p.relayBudget.Swap(int64(budget))
	if previous == int64(budget) {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if previous == 0 && budget > 0 && p.capacityLimit() > 0 {
		p.gccRate = min(p.gccRate, gcc.PathStart)
	}
	p.bounded.relayLimited.Store(budget > 0)
	p.applyLocked()
}

type videoFeedback struct {
	frames, nack, pli, fir, keyRequests atomic.Uint64
	lost                                atomic.Uint32
	pacedBytes                          atomic.Uint64
	over50, over100                     atomic.Uint64
	lastFrameNs, maxGapNs               atomic.Int64
}

func (v *videoFeedback) noteFrameSent(nowNs int64) {
	prev := v.lastFrameNs.Swap(nowNs)
	if prev <= 0 || nowNs <= prev {
		return
	}
	gap := nowNs - prev
	if gap > int64(50*time.Millisecond) {
		v.over50.Add(1)
	}
	if gap > int64(100*time.Millisecond) {
		v.over100.Add(1)
	}
	for {
		cur := v.maxGapNs.Load()
		if gap <= cur || v.maxGapNs.CompareAndSwap(cur, gap) {
			return
		}
	}
}

func (v *videoFeedback) countWriter(ssrc uint32, next interceptor.RTPWriter) interceptor.RTPWriter {
	return interceptor.RTPWriterFunc(func(h *rtp.Header, data []byte, a interceptor.Attributes) (int, error) {
		n, err := next.Write(h, data, a)
		if err == nil && !h.Padding {
			v.pacedBytes.Add(uint64(h.MarshalSize() + len(data) + senderPacketExtra))
		}
		if err == nil && h.Marker && h.SSRC == ssrc && a.Get(senderOriginalKey{}) == true {
			v.frames.Add(1)
			v.noteFrameSent(time.Now().UnixNano())
		}
		return n, err
	})
}

type healthWindow struct {
	at                               time.Time
	encoded                          int
	written                          uint64
	pacedBytes                       uint64
	queueSkips, sendErrors, sequence uint64
	peer                             *webrtc.PeerConnection
	captureAt                        time.Time
	capture                          *float64
}

func (w *healthWindow) snapshot(now time.Time, pc *webrtc.PeerConnection, p *measuredPacer, sample *hostio.StreamHealth) {
	v := &p.feedback
	written := v.frames.Load()
	paced := v.pacedBytes.Load()
	if elapsed := now.Sub(w.at).Seconds(); !hostio.IsColorCodec(sample.Codec) && w.peer == pc && !w.at.IsZero() && elapsed > 0 && elapsed <= 2 && written >= w.written {
		encoded, sent := float64(w.encoded)/elapsed, float64(written-w.written)/elapsed
		sample.EncodeFPS, sample.SentFPS = &encoded, &sent
		if paced >= w.pacedBytes {
			rate := int(float64(paced-w.pacedBytes) * 8 / elapsed)
			sample.PacedVideoBps = &rate
		}
		if gapNs := v.maxGapNs.Swap(0); gapNs > 0 {
			ms := float64(gapNs) / float64(time.Millisecond)
			sample.LargestSendGapMs = &ms
		}
	} else {
		v.maxGapNs.Store(0)
	}
	w.at, w.peer, w.encoded, w.written, w.pacedBytes = now, pc, 0, written, paced
	if now.Sub(w.captureAt) <= 2*time.Second {
		sample.CaptureFPS = w.capture
	}
	sample.NACK, sample.PLI, sample.FIR, sample.KeyframeRequests = v.nack.Load(), v.pli.Load(), v.fir.Load(), v.keyRequests.Load()
	sample.PacketsLost = v.lost.Load()
	if status := p.gccStatus; status != nil {
		if usage, limited := status(); usage != "" {
			sample.GCCUsage, sample.ApplicationLimited = usage, &limited
		}
	}
}

// Do not queue more periodic reports behind reliable control messages.
// A later successful report carries the cumulative number suppressed here.
func (w *healthWindow) allowReport(buffered uint64) bool {
	w.sequence++
	if buffered > 8192 {
		w.queueSkips++
		return false
	}
	return true
}
