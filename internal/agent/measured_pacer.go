// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"sync"
	"sync/atomic"
	"time"

	pathgcc "github.com/pepedd864/open-remote/internal/agent/gcc"
	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/interceptor"
	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

// measuredPacer owns the per-peer wire rate and outstanding RTP bytes.
type measuredPacer struct {
	demand, nextDemand, fps int          // current format, payload bits/s and frames/s, under mu
	probeUntil              atomic.Int64 // wire rate needed for this or the next higher rung
	relayBudget             atomic.Int64 // Optional administrator ceiling on a selected TURN pair.
	pathCeiling             atomic.Int64
	refreshPath             func(time.Time, bool) (int, bool)
	pathStats               func() map[string]int
	feedback                videoFeedback
	gccStatus               func() (string, bool)
	bounded                 *senderPacer
	queued                  atomic.Int64
	rate                    atomic.Int64
	mu                      sync.Mutex
	peer                    *webrtc.PeerConnection
	closed                  bool
	gccRate                 int
	ceiling                 int
	direct                  bool

	// Smoothed TWCC RTT and per-tick peak (for queue/congestion detection).
	rttMu     sync.Mutex
	srtt      time.Duration
	peakRTT   time.Duration
	lastRTTAt time.Time
	// True while real bottleneck queuing/congestion is active so NACK/FEC
	// stay conservative instead of amplifying tail-drop bursts.
	congested atomic.Bool
}

var senderPacers sync.Map // map[*webrtc.PeerConnection]*measuredPacer

func newMeasuredPacer(rate int) *measuredPacer {
	p := &measuredPacer{gccRate: rate}
	p.bounded = newSenderPacer(rate, &p.queued)
	go p.bounded.run()
	p.rate.Store(int64(rate))
	return p
}

func (p *measuredPacer) bind(peer *webrtc.PeerConnection) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		p.peer = peer
		senderPacers.Store(peer, p)
	}
}

func (p *measuredPacer) AddStream(ssrc uint32, writer interceptor.RTPWriter) {
	p.bounded.AddStream(ssrc, writer)
}

func (p *measuredPacer) Write(header *rtp.Header, payload []byte, attrs interceptor.Attributes) (int, error) {
	return p.bounded.Write(header, payload, attrs)
}

func (p *measuredPacer) SetTargetBitrate(rate int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.gccRate = rate
	p.applyLocked()
}

func (p *measuredPacer) setCeiling(video int, direct bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.ceiling != video || p.direct != direct {
		p.ceiling, p.direct = video, direct
		p.pathCeiling.Store(int64(video))
		p.updateProbeUntilLocked()
		p.applyLocked()
	}
}

func (p *measuredPacer) updateProbeUntilLocked() {
	// strategy: T7
	goal := bandwidthForVideo(max(p.demand, p.nextDemand))
	if p.direct && p.ceiling >= hostio.DefaultVideoBitrate && goal > 0 {
		goal = max(goal, min(p.ceiling, p.ceiling*2/3))
	}
	p.probeUntil.Store(int64(goal))
}

// The direct path can give the encoder its configured ceiling once clean
// media has proved the current format and at least two thirds of the cap.
// Keep the wire reserve for slow paths, low user limits, and all relays.
func (p *measuredPacer) senderPathVideoBudget() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	// strategy: T8
	rate := p.senderPathRateLocked()
	q := p.bounded
	q.mu.Lock()
	clean := q.directService(time.Now())
	share := q.repairFraction()
	loss, lossBP := q.lossPermille, q.lossBP
	q.mu.Unlock()
	if p.direct && p.ceiling >= hostio.DefaultVideoBitrate && rate >= min(p.ceiling, max(bandwidthForVideo(p.demand), p.ceiling*2/3)) && clean {
		return p.ceiling
	}
	videoPct := videoBandwidthPercent
	if share > senderRTXShare {
		videoPct = min(videoPct, 100-int(share*100))
	}
	budget := int(int64(rate) * int64(videoPct) / 100)
	// Under sustained heavy random loss (>=5% TWCC EWMA, or >=7% RR with active
	// TWCC loss), keep frames compact enough for 1-RTT FEC+RTX recovery while
	// holding wire pacing at the measured path rate for instant post-loss recovery.
	if p.direct && !p.congested.Load() && (lossBP >= 500 || loss >= 70 && lossBP >= 200) {
		budget = min(budget, max(hostio.MinVideoBitrate, min(8_000_000, rate*40/100)))
	}
	return budget
}

func (p *measuredPacer) capacityLimit() int {
	limit := int(p.pathCeiling.Load())
	if cap := int(p.relayBudget.Load()); cap > 0 && (limit == 0 || cap < limit) {
		limit = cap
	}
	return limit
}

// Update the service rate, not the encoder's share. At an application
// limit the scheduler can drain an IDR from unused capacity. A constrained
// path keeps the verified wire rate even if the chosen format needs more.
func (p *measuredPacer) setDemand(current, next, fps int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.demand == current && p.nextDemand == next && p.fps == fps && p.probeUntil.Load() > 0 {
		return
	}
	p.demand, p.nextDemand, p.fps = current, next, fps
	p.updateProbeUntilLocked()
	p.applyLocked()
}

// FeedbackSilent reports whether sent media has gone without any TWCC
// report for longer than limit (distinct from an idle static desktop).
func (p *measuredPacer) FeedbackSilent(now time.Time, limit time.Duration) bool {
	q := p.bounded
	q.mu.Lock()
	since := q.unackedSince
	q.mu.Unlock()
	return !since.IsZero() && now.Sub(since) > limit
}

// OnPathReport receives actual TWCC acknowledgements. The initial
// 900 kbps estimate exists even when the source has not sent a frame.
func (p *measuredPacer) OnPathReport(now time.Time, report pathgcc.PathReport) {
	q := p.bounded
	q.mu.Lock()
	defer q.mu.Unlock()
	q.unackedSince = time.Time{}
	q.ackBps = report.AckBps
	q.lossBP = report.LossBP
	if report.Pressure {
		q.lastPressure = now
	}
	if report.Rising {
		q.queueRise = now
	}
	if !report.Clean {
		q.cleanUntil, q.lastClean, q.trialAck, q.relayProof = time.Time{}, time.Time{}, time.Time{}, time.Time{}
	} else if q.relayRecovery {
		if report.ProbeConfirmed && !q.padding.start.IsZero() && !q.padding.start.Before(q.padding.last) {
			q.trialAck = now
		} else if report.Media && !q.trialAck.IsZero() {
			// One subsequent media report must confirm that the train drained.
			if now.Sub(q.trialAck) <= 600*time.Millisecond {
				q.relayProof = now
			}
			q.trialAck = time.Time{}
		}
	}
	if !report.Media {
		return
	}
	if q.firstMediaAck.IsZero() || now.Sub(q.lastMediaAck) > 1500*time.Millisecond {
		q.firstMediaAck = now
	}
	q.lastMediaAck = now
	if report.Clean {
		q.cleanUntil = now.Add(750 * time.Millisecond)
		q.lastClean = now
	}
}

// A TURN path is already shaped by its wire budget. Keep its probe
// estimate independent of the traffic offered by that shaper.
func (p *measuredPacer) RelayLimited() bool { return p.relayBudget.Load() > 0 }
func (p *measuredPacer) RelayPath() bool    { return p.bounded.relayPath.Load() }

func (p *measuredPacer) RecoveryProbing() bool {
	q := p.bounded
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.relayRecovery
}

func (p *measuredPacer) NeedsProbe() bool {
	goal := int(p.probeUntil.Load())
	if goal == 0 {
		return true
	}
	if cap := p.capacityLimit(); cap > 0 {
		goal = min(goal, cap)
	}
	return int(p.rate.Load()) < goal
}

func (p *measuredPacer) senderPathRateLocked() int {
	if limit := p.capacityLimit(); limit > 0 {
		return min(limit, p.gccRate)
	}
	return max(p.gccRate, senderContinuityRate)
}

func (p *measuredPacer) applyLocked() {
	rate := p.senderPathRateLocked()
	if p.ceiling > 0 {
		rate = min(rate, bandwidthForVideo(p.ceiling))
	}
	if cap := int(p.relayBudget.Load()); cap > 0 {
		rate = min(rate, cap)
	}
	spare := p.demand > 0 && rate >= 2*p.demand
	p.rate.Store(int64(rate))
	p.bounded.setService(rate, spare, p.NeedsProbe(), p.direct, p.demand, p.fps)
}

func (p *measuredPacer) noteRTT(sample time.Duration) {
	if sample <= 0 || sample >= 10*time.Second {
		return
	}
	now := time.Now()
	p.rttMu.Lock()
	if p.srtt == 0 {
		p.srtt = sample
	} else {
		// Alpha = 0.25 at ~10-20 Hz TWCC rate: rejects single-packet Wi-Fi jitter
		// while tracking real bottleneck queue build-up within ~200 ms.
		p.srtt = (p.srtt*3 + sample) / 4
	}
	if p.srtt > p.peakRTT {
		p.peakRTT = p.srtt
	}
	p.lastRTTAt = now
	p.bounded.rtt.Store(int64(p.srtt))
	p.rttMu.Unlock()
}

func (p *measuredPacer) takeRTT(now time.Time) (cur, peak time.Duration) {
	p.rttMu.Lock()
	defer p.rttMu.Unlock()
	if p.lastRTTAt.IsZero() || now.Sub(p.lastRTTAt) > 3*time.Second {
		return 0, 0
	}
	cur, peak = p.srtt, p.peakRTT
	p.peakRTT = p.srtt
	return cur, peak
}

func (p *measuredPacer) Close() error {
	p.mu.Lock()
	if !p.closed {
		p.closed = true
		if p.peer != nil {
			senderPacers.Delete(p.peer)
			peerLosses.Delete(p.peer)
		}
	}
	p.mu.Unlock()
	return p.bounded.Close()
}
