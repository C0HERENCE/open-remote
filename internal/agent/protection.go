// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"github.com/pepedd864/open-remote/internal/hostio"
	"time"
)

// The media clock funds both kinds of repair. The second bucket prevents
// repeated NACKs and parity from starving fresh pictures on a damaged path.
func (p *senderPacer) repairFraction() float64 {
	if p.repairShare > 0 {
		return p.repairShare
	}
	return senderRTXShare
}

func (p *senderPacer) reserveFEC(now time.Time, bytes int) bool {
	// strategy: T13
	p.mu.Lock()
	defer p.mu.Unlock()
	p.accrue(now)
	cost := float64(bytes + 96) // SCTP DATA, DTLS and UDP/IP allowance
	if p.closed || p.audio.Len() > 0 || p.repairCredit < cost {
		p.fecSkipped++
		return false
	}
	p.credit = max(-cost, p.credit-cost)
	p.repairCredit -= cost
	p.fecBytes += int64(cost)
	return true
}

// Use one clock for local reference loss and remote PLI/FIR requests.
func (p *senderPacer) allowKey(now time.Time) bool {
	// strategy: T14
	p.mu.Lock()
	defer p.mu.Unlock()
	// Expire a stranded keyRequested flag if the encoder dropped a ForceKeyFrame.
	if p.keyRequested && now.Sub(p.lastKeyRequest) >= 2*time.Second {
		p.keyRequested = false
	}
	// Do not reset the encoder for duplicate FIR/PLI, an already queued
	// random-access picture or an outstanding retransmission.
	if p.keyRequested || p.keyCost() > 0 || !p.needIDR[0] && p.repairs.Len() > 0 {
		return false
	}
	// Keep the cooldown below the viewer's 500 ms PLI retry cadence so 1 ms
	// jitter or a transient Wi-Fi RTT spike does not drop every second PLI.
	interval := max(350*time.Millisecond, min(600*time.Millisecond, 3*time.Duration(p.rtt.Load())/2))
	if p.recovering() || now.Sub(p.lastKeyRequest) < interval {
		return false
	}
	p.lastKeyRequest = now
	p.keyRequested = true
	return true
}

func (p *measuredPacer) resetEvidence(now time.Time) {
	p.rttMu.Lock()
	p.srtt, p.peakRTT, p.lastRTTAt = 0, 0, time.Time{}
	p.rttMu.Unlock()
	if q := p.bounded; q != nil {
		q.mu.Lock()
		q.rtt.Store(0)
		q.firstMediaAck, q.lastMediaAck, q.cleanUntil, q.lastClean, q.unackedSince = time.Time{}, time.Time{}, time.Time{}, time.Time{}, time.Time{}
		q.lastPressure = time.Time{}
		q.queueRise, q.relayProof, q.trialAck = time.Time{}, time.Time{}, time.Time{}
		q.relayRecovery, q.keyRequested = false, false
		q.ackBps = 0
		q.padding.count = 0
		q.padding.last = time.Time{}
		q.lastKeyRequest = time.Time{}
		q.credit, q.repairCredit, q.repairShare, q.keyCredit = 0, 0, 0, 0
		q.lossPermille, q.lossBP = 0, 0
		q.lastTick = now
		for e := q.repairs.Front(); e != nil; e = q.repairs.Front() {
			q.removePacket(&q.repairs, e)
			q.stats.RTXDropped++
		}
		q.mu.Unlock()
	}
}

func (s *hostSession) updateProtection(now time.Time, p *measuredPacer, loss int, cur, peak time.Duration) {
	q := p.bounded
	s.rttWin.observe(now, cur)
	ready := s.rttWin.baselineReady(now)
	age, _, _ := q.state(now)
	q.mu.Lock()
	pressure := !q.lastPressure.IsZero() && now.Sub(q.lastPressure) <= 500*time.Millisecond
	lossBP := q.lossBP
	q.mu.Unlock()
	// Combine 1 s RTCP RR loss with fast (~100 ms) TWCC media loss so RTX
	// share and FEC react immediately to Wi-Fi loss bursts.
	effectiveLoss := max(loss, lossBP/10)
	// Heavily application-limited direct LAN links with an empty pacer queue
	// see transient Wi-Fi loss bursts without bottleneck tail-drop; do not
	// slash RTX share to 5% or suppress FEC for 2 s in that state.
	appLimitedDirect := p.direct && age == 0 && s.sentRate > 0 && int64(s.sentRate) < p.rate.Load()/4
	congested := age >= 100*time.Millisecond || (pressure && !appLimitedDirect)
	p.congested.Store(congested)
	share := 0.10
	switch {
	case congested:
		share = 0.05
	case effectiveLoss >= 60:
		share = 0.35
	case effectiveLoss >= 25:
		share = 0.25
	case effectiveLoss >= 15 || cur >= fecHighRTTThreshold:
		share = senderRTXShare
	}
	q.mu.Lock()
	q.repairShare = share
	q.lossPermille = effectiveLoss
	q.mu.Unlock()
	if entry, ok := senderFECs.Load(s.activePeer.Load()); ok {
		f := entry.(*fecSender)
		f.updateMetrics(now, effectiveLoss, cur, s.sentRate, congested, ready)
		// Do not let the normal hold period outlive a congestion transition.
		if congested || p.rate.Load() < int64(hostio.MinVideoBitrate*2) {
			f.holdUntilNs.Store(0)
			f.active.Store(false)
		}
	}
}
