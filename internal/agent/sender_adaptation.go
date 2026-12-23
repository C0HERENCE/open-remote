// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
)

const senderStartup = 2500 * time.Millisecond

// Keep the original request (including "original" and FixedSize) separate
// from the actual pixels. Every resize is an aspect-fit box for the worker.
type adaptation struct {
	base                              hostio.QualityMessage
	levels                            []senderFormat
	index, next                       int
	bad, good                         int
	window, retry, upAt, recoverAfter time.Time
	cooldown                          time.Duration
	bytes, frames, cuts               int
	relayInterCuts, relayKeyCuts      int
	capture                           float64
	drops, attempts                   int
	initial, notified                 bool
	lastAge                           time.Duration
}

type pressureSample struct {
	budget, target, encoded, loss    int
	age                              time.Duration
	slow, cuts, congested, atCeiling bool
	userCapped                       bool
}

// Compare the wire estimate and the video allocation in their own units.
// Unlike atCeiling (used for recovery), this must work during a pressure spike.
func (s *hostSession) atUserVideoCap(ceiling, budget int) bool {
	return s.pathName == "direct" && ceiling > 0 && ceiling < hostio.DefaultVideoBitrate && ceiling == s.qualityCeiling &&
		s.estimateReceived && !s.estimateStale && s.lastEstimate >= ceiling &&
		budget >= videoBitrate(ceiling, ceiling)
}

func (a *adaptation) reset(base hostio.QualityMessage, now time.Time) {
	*a = adaptation{base: base, window: now, initial: true, cooldown: 4 * time.Second}
	f := senderFormat{base.LimitWidth, base.LimitHeight, base.FPS}
	a.levels = []senderFormat{f}
	for _, fps := range []int{60, 30} {
		if f.fps > fps {
			f.fps = fps
			a.levels = append(a.levels, f)
		}
	}
	// strategy: T10b
	for _, box := range [][2]int{{2560, 1440}, {1920, 1080}, {1280, 720}} {
		// Only the automatic setting may trade pixels. A size the user picked
		// stays put, and a poor path costs frame rate and bitrate instead.
		if base.FixedSize {
			break
		}
		w, h := box[0], box[1]
		if base.Height > base.Width {
			w, h = h, w
		}
		if w > f.width || h > f.height || (base.Width <= w && base.Height <= h) {
			continue
		}
		f.width, f.height = w, h
		a.levels = append(a.levels, f)
	}
	if f.fps > 15 {
		f.fps = 15
		a.levels = append(a.levels, f)
	}
}

func (a *adaptation) resetEvidence(now time.Time) {
	a.window, a.upAt, a.retry = now, time.Time{}, time.Time{}
	a.frames, a.bytes, a.attempts, a.drops, a.bad, a.good, a.cuts = 0, 0, 0, 0, 0, 0, 0
	a.relayInterCuts, a.relayKeyCuts = 0, 0
	a.initial = true
	a.lastAge = 0
	a.recoverAfter = now.Add(4 * time.Second)
}
func (a *adaptation) demand(i int, codec string) int {
	f := a.levels[i]
	scale := min(1.0, float64(f.width)/float64(a.base.Width), float64(f.height)/float64(a.base.Height))
	// Allow roughly 16% headroom above 0.03874 bits/pixel at saturation.
	bpp := 0.045
	if codec == hostio.CodecH264 {
		bpp *= 1.4
	}
	return int(float64(a.base.Width*a.base.Height) * scale * scale * float64(f.fps) * bpp)
}

func (a *adaptation) decide(now time.Time, codec string, x pressureSample) (senderFormat, bool) {
	// strategy: T10a
	if len(a.levels) == 0 || x.budget <= 0 || now.Before(a.retry) {
		return senderFormat{}, false
	}
	current := a.index
	need := a.demand(current, codec)
	// A codec missing callbacks or briefly overshooting its own target
	// doesn't prove the path is short of capacity. Require a persistent
	// deficit in the current format budget or in service of the queue.
	backlog := x.age >= 120*time.Millisecond
	unserviceable := x.encoded > x.budget*12/10 && (x.cuts || backlog)
	// When the encoder drops frames heavily to stay inside a severely undersized
	// budget, the pacer stays empty and the network looks uncongested. Step down
	// resolution/fps to preserve smooth frame rate instead of starving to ~3-5 fps.
	starved := x.slow && !x.atCeiling && x.budget < need/2 && (x.encoded == 0 || x.encoded >= x.budget/3)
	bad := starved || (x.congested || backlog) && (x.budget < need || backlog || unserviceable)
	// A shallow, delay-only deficit needs a longer window. This also
	// prevents one jitter episode straddling two samples from cutting.
	windows := 6
	// A low user ceiling alone can put 1080p60 below a third of demand.
	// Keep the full delay-only window when the encoder meets its target
	// and the queue drains, even if two RTT samples span a Wi-Fi stall.
	servingCap := x.userCapped && !x.slow && x.encoded > 0 && x.encoded <= x.budget*12/10
	if backlog || x.cuts || x.loss >= 30 || (x.budget < need/3 && !servingCap) {
		windows = 2
	}
	if bad {
		a.bad++
		a.good = 0
	} else {
		a.bad = 0
		// Some requested cadences cost more than even the maximum video
		// allocation. Once clean direct delivery has reached that ceiling,
		// allow the next cadence at the same bitrate, one rung at a time.
		if current > 0 && !x.congested && !x.cuts && !x.slow && x.loss <= 5 && x.age < 100*time.Millisecond &&
			(x.budget >= a.demand(current-1, codec)*13/10 || x.atCeiling && x.budget >= need) {
			a.good++
		} else {
			a.good = 0
		}
	}
	emergency := x.age >= 2*time.Second || x.budget < need*3/4
	a.initial = false
	rollback := bad && !a.upAt.IsZero() && now.Sub(a.upAt) <= 4*time.Second
	next := current
	switch {
	case a.bad >= windows && emergency:
		budget := x.budget
		if x.age >= 2*time.Second {
			// Reserve drainage room before admitting the next key picture.
			budget = budget * 10 / 13
		}
		for next+1 < len(a.levels) && a.demand(next, codec) > budget {
			next++
		}
		if next == current && x.age >= 2*time.Second {
			next++
		}
	case a.bad >= windows:
		next++
	case a.good >= 4 && current > 0 && !now.Before(a.recoverAfter):
		next--
	}
	if next == current || next >= len(a.levels) {
		return senderFormat{}, false
	}
	if rollback {
		a.cooldown = min(60*time.Second, max(12*time.Second, 2*a.cooldown))
	}
	a.next = next
	return a.levels[next], true
}

func (a *adaptation) applied(now time.Time, ok bool) bool {
	a.bad, a.good, a.bytes, a.frames = 0, 0, 0, 0
	a.window = now
	a.lastAge = 0
	if !ok {
		a.retry = now.Add(5 * time.Second)
		return false
	}
	down := a.next > a.index
	a.index = a.next
	if down {
		a.upAt = time.Time{}
		a.recoverAfter = now.Add(a.cooldown)
	} else {
		a.upAt = now
	}
	notify := down && !a.notified
	if down {
		a.notified = true
	} else if a.index == 0 {
		a.notified = false
		a.cooldown = 4 * time.Second
	}
	return notify
}

// minRelayStepRate guards relay step-ups against prematurely entering higher
// resolutions before the path can carry their IDR without GOP cuts, and keeps
// 2.4 Mbps capped relays at 720p30 until the cap releases.
func minRelayStepRate(f senderFormat) int {
	switch {
	case f.width >= 3840:
		return 2_700_000
	case f.width >= 2560:
		return 2_600_000
	case f.width >= 1920:
		return 2_500_000
	case f.fps >= 30:
		return 1_200_000
	default:
		return 0
	}
}

func (s *hostSession) adaptSender(now time.Time, target, ceiling int, age time.Duration, stats senderQueueStats, measured *measuredPacer) {
	a := &s.adaptation
	if len(a.levels) == 0 {
		base := s.videoState
		base.FPS = capSenderFPS(base.FPS, s.senderSourceFPS())
		a.reset(base, now)
	}
	// Reaching the top ends probing. While reduced, prove the 30%
	// headroom required by the next rung, never the full display ladder.
	next := 0
	if a.index > 0 {
		next = a.demand(a.index-1, s.videoCodec) * 13 / 10
	}
	measured.setDemand(a.demand(a.index, s.videoCodec), next, a.levels[a.index].fps)
	q := measured.bounded
	relay := s.pathName == "relay"
	q.relayPath.Store(relay)
	q.mu.Lock()
	if recovering := relay && a.index > 0; recovering != q.relayRecovery {
		q.relayRecovery = recovering
		q.padding.count, q.padding.saved = 0, 0
		q.padding.last = now
		q.relayProof, q.trialAck = time.Time{}, time.Time{}
	}
	first, last, rise, proof := q.firstMediaAck, q.lastMediaAck, q.queueRise, q.relayProof
	pressure, clean := q.lastPressure.After(a.window), now.Before(q.cleanUntil)
	q.mu.Unlock()
	fresh := !first.IsZero() && now.Sub(last) <= 1500*time.Millisecond && !s.estimateStale
	// strategy: T10c
	if relay && fresh && !now.Before(a.retry) {
		// This runs on the 250 ms sender tick, including during startup.
		// An IDR emitted after a format switch drains at the paced rate; do not
		// mistake its bounded drain for a growing delta backlog.
		headDelta := !stats.HeadKey || age >= 250*time.Millisecond
		var growing, budgetDown bool
		if a.upAt.IsZero() {
			// Initial top rung or active downgrade: react quickly to delta backlog,
			// and step down toward 720p30 if the relay video budget cannot meet the
			// current format's demand even when the encoder stalls below full rate.
			growing = headDelta && (age >= 50*time.Millisecond && age > a.lastAge+20*time.Millisecond || age >= 90*time.Millisecond)
			if a.index+1 < len(a.levels) && a.levels[a.index+1].fps >= 30 && target < a.demand(a.index, s.videoCodec) {
				a.bad++
				budgetDown = a.bad >= 4
			} else {
				a.bad = 0
			}
		} else if now.Sub(a.upAt) < 2*time.Second {
			// Post-upgrade settle grace while the format-switch IDR drains.
			growing = headDelta && age >= 180*time.Millisecond && age > a.lastAge+20*time.Millisecond
			a.bad = 0
		} else {
			// After stepping up on verified probe headroom, a single normal 4K frame
			// at 3-4 Mbps can briefly take 50-90 ms on the wire. Require sustained
			// delta backlog across two ticks or >=160 ms before rolling back.
			if headDelta && age >= 110*time.Millisecond {
				a.bad++
			} else {
				a.bad = 0
			}
			growing = headDelta && (age >= 160*time.Millisecond || a.bad >= 2)
		}
		if headDelta {
			a.lastAge = age
		} else {
			a.lastAge = 0
		}
		keyCuts := stats.KeyRejected + stats.KeyExpired
		cutDown := keyCuts > a.relayKeyCuts || stats.InterCuts-a.relayInterCuts >= 2
		anyCut := keyCuts > a.relayKeyCuts || stats.InterCuts > a.relayInterCuts
		next := a.index
		if (growing || budgetDown || cutDown || rise.After(a.window)) && next+1 < len(a.levels) {
			next++
		} else if next > 0 && clean && !anyCut && proof.After(a.window) && !pressure && age < 120*time.Millisecond && now.Sub(proof) <= time.Second &&
			int(measured.rate.Load()) >= minRelayStepRate(a.levels[next-1]) {
			next--
		}
		if next != a.index {
			a.initial = false
			a.next = next
			a.relayInterCuts, a.relayKeyCuts = stats.InterCuts, keyCuts
			s.requestSenderFormat(a.levels[next])
			return
		}
	}
	// No feedback means no format decision. Only a measured relay queue
	// can override the ordinary startup grace period.
	if relay {
		// Relay decisions consume gradients and trial receipts, never
		// the one-second direct path window or its emergency multi-step cut.
		if now.Sub(a.window) >= time.Second {
			a.window, a.frames, a.bytes, a.cuts, a.drops, a.attempts = now, 0, 0, 0, 0, 0
			a.relayInterCuts, a.relayKeyCuts = stats.InterCuts, stats.KeyRejected+stats.KeyExpired
		}
		return
	}
	if measured.refreshPath != nil && (!fresh || now.Sub(first) < senderStartup) {
		a.bad, a.good = 0, 0
		return
	}
	if limit := int(measured.relayBudget.Load()); limit > 0 {
		target = min(target, videoBitrate(limit, ceiling))
	}
	if s.estimateReceived && s.lastEstimate > 0 && !s.estimateStale {
		target = min(target, videoBitrate(s.lastEstimate, ceiling))
	}
	if rate := measured.rate.Load(); rate > 0 {
		age = max(age, time.Duration(float64(measured.queued.Load())*8/float64(rate)*1e9))
	}
	elapsed := now.Sub(a.window)
	if elapsed < time.Second {
		return
	}
	// Consume fresh transport observations once per decision window.
	// The viewer's loss percentage may outlive the burst that caused it.
	cuts := stats.InterCuts + stats.KeyRejected + stats.KeyExpired
	slow := a.attempts >= 8 && a.drops <= a.attempts && a.drops*4 >= a.attempts && a.capture >= 8
	if now.Sub(s.health.captureAt) < 2*time.Second && a.capture >= 8 {
		slow = slow || float64(a.frames)/elapsed.Seconds() < min(a.capture, float64(s.videoState.FPS))*.65
	}
	x := pressureSample{congested: pressure, budget: target, target: s.rateBaseline, age: age, loss: peerLoss(s.activePeer.Load()), slow: slow, cuts: cuts > a.cuts}
	x.userCapped = s.atUserVideoCap(ceiling, target)
	x.atCeiling = clean && s.pathName == "direct" && s.estimateReceived && !s.estimateStale &&
		ceiling >= hostio.DefaultVideoBitrate && s.lastEstimate >= ceiling && target >= videoBitrate(ceiling, ceiling)
	x.encoded = int(float64(a.bytes) * 8 / elapsed.Seconds())
	// A quiet desktop can cost far less than the motion floor. Do not
	// mistake a startup GCC estimate for a hard cap while it ramps up.
	if !a.initial && !x.slow && x.encoded > 0 && x.encoded < x.budget/4 && x.loss == 0 && age < 100*time.Millisecond && !x.cuts {
		x.budget = max(x.budget, min(ceiling, a.demand(a.index, s.videoCodec)))
	}
	a.window, a.frames, a.bytes, a.cuts, a.drops, a.attempts = now, 0, 0, cuts, 0, 0
	if f, change := a.decide(now, s.videoCodec, x); change {
		s.requestSenderFormat(f)
	}
}
