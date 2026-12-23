// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"container/list"
	"encoding/binary"
	"io"
	"maps"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/interceptor"
	"github.com/pion/rtp"
)

const (
	senderVideoDeadline       = 180 * time.Millisecond
	senderRecoveryDeadline    = 480 * time.Millisecond
	senderRecoveryMaxBytes    = 512 << 10
	senderHighRateRecoveryMax = 2 << 20
	senderHighRateThreshold   = 12_000_000
	senderMicroBurstMaxBytes  = 256 << 10
	senderMicroMaxSpan        = 25 * time.Millisecond
	senderMicroMinBurstBps    = 200_000_000
	senderContinuityRate      = 2_000_000
	senderRTXQueueLimit       = 35 * time.Millisecond
	senderPacerTick           = time.Millisecond
	senderProbeInterval       = 500 * time.Millisecond
	senderRTXShare            = 0.15
	senderPacketExtra         = 64 // allowance for SRTP, UDP/IP and RTP extensions added downstream
	senderHistorySlots        = 32768
)

// Mark media before it passes through the NACK responder. Pion's RTX writer
// enters the chain below this interceptor, even when RTX uses the media SSRC.
type senderOriginal struct{ interceptor.NoOp }
type senderOriginalKey struct{}
type senderDepartureKey struct{}

func (s senderOriginal) NewInterceptor(string) (interceptor.Interceptor, error) { return &s, nil }

func (senderOriginal) BindLocalStream(_ *interceptor.StreamInfo, next interceptor.RTPWriter) interceptor.RTPWriter {
	return interceptor.RTPWriterFunc(func(h *rtp.Header, p []byte, a interceptor.Attributes) (int, error) {
		if a == nil {
			a = make(interceptor.Attributes, 1)
		}
		a.Set(senderOriginalKey{}, true)
		return next.Write(h, p, a)
	})
}

type senderStamp struct {
	seq uint16
	at  time.Time
	key bool
}

type senderStream struct {
	video   bool
	history *[senderHistorySlots]senderStamp
	writer  interceptor.RTPWriter
	next    uint16
	started bool
}

type senderPacket struct {
	header     rtp.Header
	payload    []byte
	attrs      interceptor.Attributes
	deadline   time.Time
	queuedAt   time.Time
	stream     *senderStream
	rtx        bool
	key        bool
	longRepair bool
	slot       uint8
}

func (p senderPacket) size() int { return p.header.MarshalSize() + len(p.payload) }
func (p senderPacket) cost() int { return p.size() + senderPacketExtra }

type senderAU struct {
	keyFund  float64
	micro    bool
	firstOut time.Time
	span     time.Duration
	sentCost int
	slot     uint8
	at       time.Time
	packets  []senderPacket
	cost     int
	failed   bool
	idr      bool
	recovery bool
	started  bool
}

type senderQueueStats struct {
	MicroFrames                                        int
	Bytes, PeakBytes, PeakAgeMS, PeakRecoveryAgeMS     int64
	GOPCuts, RTXSent, RTXDropped                       int
	KeyRejected, KeySent, RTXUnknown, RTXLate, RTXFull int
	RecoveryBlocks                                     int
	Recovering                                         bool
	VideoBytes                                         int64
	InterCuts                                          int
	KeyExpired                                         int
	HeadKey                                            bool
}

// senderPacer keeps one paced transport writer. Audio and eligible RTX can
// cut in between packets of an AU; queued video is admitted and purged as AUs.
type senderPacer struct {
	mu                    sync.Mutex
	ready                 chan struct{} // a picture was queued; do not wait for the tick
	done                  chan struct{}
	closed                bool
	rate                  int
	rtt                   atomic.Int64
	media, aliases        map[uint32]*senderStream
	video, audio, repairs list.List
	stage                 *senderAU
	videoCost             int
	keyDone               time.Time // when the last key picture left the queue
	needIDR               [hostio.MaxVideoSlots + 1]bool
	lastTick              time.Time
	relayLimited          atomic.Bool
	relayPath             atomic.Bool
	quietProbe, spare     bool
	direct                bool
	demandBps, ackBps     int
	quarter               time.Duration
	fastWindows           bool
	wifi                  atomic.Bool

	firstMediaAck, lastMediaAck, cleanUntil, lastClean, unackedSince, lastPressure time.Time

	keyCredit                       float64 // idle surplus usable only by one key picture
	lastKeyRequest                  time.Time
	keyRequested                    bool
	relayRecovery                   bool
	queueRise, relayProof, trialAck time.Time
	repairShare                     float64
	lossPermille, lossBP            int
	fecBytes                        int64
	fecSkipped                      int64
	padding                         pathPadding
	credit, repairCredit            float64
	queued                          *atomic.Int64
	stats                           senderQueueStats
}

func newSenderPacer(rate int, queued *atomic.Int64) *senderPacer {
	return &senderPacer{
		fastWindows: runtime.GOOS == "windows",
		ready:       make(chan struct{}, 1), done: make(chan struct{}), rate: rate, queued: queued,
		media: make(map[uint32]*senderStream), aliases: make(map[uint32]*senderStream),
	}
}

func (p *senderPacer) register(info *interceptor.StreamInfo) {
	p.mu.Lock()
	defer p.mu.Unlock()
	stream := &senderStream{video: strings.HasPrefix(strings.ToLower(info.MimeType), "video/")}
	p.media[info.SSRC] = stream
	if info.SSRCRetransmission != 0 {
		p.aliases[info.SSRCRetransmission] = stream
	}
}

func (p *senderPacer) AddStream(ssrc uint32, writer interceptor.RTPWriter) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.media[ssrc] == nil {
		p.media[ssrc] = &senderStream{}
	}
	p.media[ssrc].writer = writer
}

func (p *senderPacer) Write(header *rtp.Header, payload []byte, attrs interceptor.Attributes) (int, error) {
	return p.writeAt(time.Now(), header, payload, attrs)
}

func (p *senderPacer) writeAt(now time.Time, header *rtp.Header, payload []byte, attrs interceptor.Attributes) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return 0, io.ErrClosedPipe
	}
	original, _ := attrs.Get(senderOriginalKey{}).(bool)
	stream, seq := p.media[header.SSRC], header.SequenceNumber
	if stream == nil && !original && len(payload) >= 2 {
		stream, seq = p.aliases[header.SSRC], binary.BigEndian.Uint16(payload[:2])
	}
	size := header.MarshalSize() + len(payload)
	if stream == nil || stream.writer == nil {
		return size, nil
	}
	packet := senderPacket{stream: stream, rtx: !original, queuedAt: now}
	var queue *list.List
	switch {
	case !original:
		// strategy: T12
		packet.deadline = p.repairDeadline(now, stream, seq)
		switch {
		case packet.deadline.IsZero():
			p.stats.RTXUnknown++
		case !now.Before(packet.deadline):
			p.stats.RTXLate++
		case p.repairQueued(stream, seq):
			return size, nil
		case p.repairs.Len() >= p.repairQueueLimit():
			p.stats.RTXFull++
		default:
			queue = &p.repairs
		}
		if queue == nil {
			p.stats.RTXDropped++
			return size, nil
		}
		queue = &p.repairs
	case stream.video:
		if !stream.started {
			stream.next, stream.started = seq, true
		}
		if p.padding.stream == nil || p.padding.stream == stream || p.padding.count == 0 {
			p.padding.stream = stream
			p.padding.header = rtp.Header{Version: 2, Padding: true, SSRC: header.SSRC, PayloadType: header.PayloadType, Timestamp: header.Timestamp}
		}
		if p.stage == nil || p.stage.failed {
			return size, nil
		}
		stage := p.stage
		stage.cost += size + senderPacketExtra
		capacity := p.frameCapacity(stage)
		if stage.recovery {
			capacity = max(capacity, p.recoveryCapacity())
		}
		if stage.cost > capacity {
			stage.failed = true
			return size, nil
		}
		packet.key, packet.slot = stage.idr, stage.slot
	default:
		if p.audio.Len() >= 32 {
			return size, nil
		}
		packet.deadline = now.Add(senderVideoDeadline)
		queue = &p.audio
	}
	// The responder can release its retained packet as soon as Write returns.
	packet.header, packet.payload, packet.attrs = header.Clone(), append([]byte(nil), payload...), maps.Clone(attrs)
	if queue == nil {
		p.stage.packets = append(p.stage.packets, packet)
	} else {
		queue.PushBack(packet)
		p.account(packet, 1)
	}
	return size, nil
}

func (p *senderPacer) repairQueued(stream *senderStream, seq uint16) bool {
	for e := p.repairs.Front(); e != nil; e = e.Next() {
		queued := e.Value.(senderPacket)
		if queued.stream != stream {
			continue
		}
		qseq := queued.header.SequenceNumber
		if len(queued.payload) >= 2 && p.aliases[queued.header.SSRC] == stream {
			qseq = binary.BigEndian.Uint16(queued.payload[:2])
		}
		if qseq == seq {
			return true
		}
	}
	return false
}

func (p *senderPacer) repairDeadline(now time.Time, stream *senderStream, seq uint16) time.Time {
	if stream.history == nil {
		return time.Time{}
	}
	stamp := stream.history[seq%senderHistorySlots]
	if stamp.seq != seq || stamp.at.IsZero() {
		return time.Time{}
	}
	// The viewer starts its missing-packet timer on arrival (stamp.at + rtt/2)
	// and waits RepairWait(rtt). A repair sent at t arrives at t + rtt/2, so
	// both one-way delays cancel: t <= stamp.at + wait.
	rtt := time.Duration(p.rtt.Load())
	wait := hostio.RepairWait(rtt)
	qLimit := senderRTXQueueLimit
	if stamp.key || (!p.relayPath.Load() && p.repairFraction() >= 0.20) {
		// Match the viewer's keyframeReorderWait (300 ms) and allow a second
		// NACK round on non-congested random-loss links where the viewer's gap
		// timer starts after packet N+1 arrives (past stamp.at + rtt/2).
		wait = max(wait+80*time.Millisecond, 280*time.Millisecond)
		qLimit = max(qLimit, 70*time.Millisecond)
	}
	return minTime(stamp.at.Add(wait), now.Add(qLimit))
}

func minTime(left, right time.Time) time.Time {
	if left.Before(right) {
		return left
	}
	return right
}

func (p *senderPacer) repairQueueLimit() int {
	window := senderRTXQueueLimit.Seconds()
	floor := 4
	if p.repairFraction() >= 0.20 {
		window = 0.080
		floor = 16
	}
	return max(floor, int(float64(p.rate)*p.repairFraction()*window/8/1200)+1)
}

// Only fresh, clean feedback permits direct service, even after probing stops.
// Retain clean permission across brief static-desktop idle gaps as long as no
// sent media has waited over 300 ms without feedback.
func (p *senderPacer) directService(now time.Time) bool {
	idleClean := !p.lastClean.IsZero() && now.Sub(p.lastClean) <= 10*time.Second &&
		(p.unackedSince.IsZero() || now.Sub(p.unackedSince) <= 300*time.Millisecond)
	return p.direct && p.demandBps > 0 && p.quarter > 0 && !p.relayLimited.Load() &&
		(now.Before(p.cleanUntil) || idleClean)
}

// Reserve the larger admission allowance for one picture on an empty queue.
func (p *senderPacer) canMicroPace(now time.Time) bool {
	return p.directService(now) && p.video.Len() == 0
}

func (p *senderPacer) frameCapacity(au *senderAU) int {
	if au.micro {
		return max(p.videoCapacity(), p.recoveryCapacity(), senderRecoveryMaxBytes)
	}
	return p.videoCapacity()
}

func (p *senderPacer) videoCapacity() int {
	return int(float64(p.rate) * senderVideoDeadline.Seconds() / 8)
}

func (p *senderPacer) recoveryLifetime() time.Duration {
	return senderRecoveryDeadline
}
func (p *senderPacer) recoveryCapacity() int {
	// Leave room for loss repair and audio during the recovery picture.
	// Slow links stay bounded at 512 KiB; high-bitrate/4K links (>12 Mbps)
	// allow up to 2 MiB as long as the IDR fits within 85% of recoveryLifetime.
	capBytes := senderRecoveryMaxBytes
	if p.rate > senderHighRateThreshold {
		capBytes = senderHighRateRecoveryMax
	}
	return min(capBytes, int(85*int64(p.rate)*p.recoveryLifetime().Milliseconds()/800_000))
}

// A screen awaiting a reference can borrow the bounded recovery allowance
// even if another screen still has regular pictures queued. A periodic IDR
// arriving behind a bounded delta queue can also use recoveryCapacity without
// preempting in-flight frames.
func (p *senderPacer) canRecover(slot uint8) bool {
	if p.video.Len() == 0 {
		return true
	}
	for e := p.video.Front(); e != nil; e = e.Next() {
		if e.Value.(*senderAU).recovery {
			return false
		}
	}
	return p.needIDR[slot] || p.videoCost <= p.videoCapacity()
}

func (p *senderPacer) beginVideo(now time.Time, slot uint8, idr bool) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.expireVideo(now)
	if p.closed {
		return false
	}
	if slot == 0 && idr {
		// An attempted IDR starts a new GOP even if admission fails.
		p.keyRequested = false
	}
	if p.needIDR[slot] {
		if !idr {
			return false
		}
		// This picture needs nothing before it. Pictures that have not
		// started would only hold it back.
		p.dropVideo(slot, true)
	}
	if p.spare && p.direct {
		p.accrue(now)
	}
	p.stage = &senderAU{at: now, slot: slot, idr: idr, recovery: idr && p.canRecover(slot), micro: p.canMicroPace(now)}
	return true
}

func (p *senderPacer) finishVideo(now time.Time, ok bool) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	au := p.stage
	p.stage = nil
	p.expireVideo(now)
	if p.closed || au == nil || p.needIDR[au.slot] && !au.idr {
		return false
	}
	au.micro = au.micro && p.canMicroPace(now)
	// strategy: T5
	capacity := p.frameCapacity(au)
	au.recovery = au.idr && au.cost > capacity && p.canRecover(au.slot)
	if au.recovery {
		capacity = p.recoveryCapacity()
		if !p.needIDR[au.slot] && p.videoCost+au.cost > capacity {
			// A fresh periodic IDR supersedes unstarted delta frames on the same slot.
			p.dropVideo(au.slot, true)
		}
	}
	// A key picture ahead takes its own time on the wire; asking for another
	// one because its successors wait behind it never ends on a slow path.
	waiting := p.videoCost - p.keyCost()
	if !ok || au.failed || au.cost > capacity || waiting+au.cost > 2*p.videoCapacity() && !au.recovery && !au.micro ||
		now.Sub(au.at) >= senderVideoDeadline {
		// A rejected incoming AU invalidates future references. Complete
		// older admitted pictures while the next random access point is prepared.
		if !p.needIDR[au.slot] || au.idr {
			p.stats.GOPCuts++
			if !au.idr {
				p.stats.InterCuts++
			}
		}
		if au.idr {
			p.stats.KeyRejected++
		}
		p.needIDR[au.slot] = true
		return false
	}
	if len(au.packets) == 0 {
		return false
	}
	for _, packet := range au.packets {
		p.account(packet, 1)
	}
	head := p.video.Front()
	switch {
	case !au.recovery || !p.needIDR[au.slot] || head == nil:
		p.video.PushBack(au)
	case head.Value.(*senderAU).started:
		p.video.InsertAfter(au, head)
	default:
		p.video.PushFront(au)
	}
	p.videoCost += au.cost
	p.needIDR[au.slot] = false
	select {
	case p.ready <- struct{}{}:
	default:
	}
	return true
}

func (p *senderPacer) account(packet senderPacket, direction int64) {
	bytes := p.queued.Add(direction * int64(len(packet.payload)))
	p.stats.PeakBytes = max(p.stats.PeakBytes, bytes)
}

func (p *senderPacer) cutGOP(slot uint8) {
	p.dropVideo(slot, false)
	p.needIDR[slot] = true
	p.stats.GOPCuts++
}

// Discard queued frames from a retired capture. Let a frame already on
// the wire finish, so it cannot leave an incomplete unit ahead of the new IDR.
func (p *senderPacer) resetVideo(slot uint8) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.dropVideo(slot, true)
	p.needIDR[slot] = true
}

func (p *senderPacer) dropVideo(slot uint8, keepStarted bool) {
	for e := p.video.Front(); e != nil; {
		next := e.Next()
		au := e.Value.(*senderAU)
		if au.slot == slot && (!keepStarted || !au.started) {
			for _, packet := range au.packets {
				p.account(packet, -1)
				p.videoCost -= packet.cost()
			}
			p.video.Remove(e)
		}
		e = next
	}
}

// keyCost is what is left of any queued key pictures in the pacer.
func (p *senderPacer) keyCost() (cost int) {
	for e := p.video.Front(); e != nil; e = e.Next() {
		au := e.Value.(*senderAU)
		if au.idr {
			for _, packet := range au.packets {
				cost += packet.cost()
			}
		}
	}
	return cost
}

func (p *senderPacer) recovering() bool {
	for e := p.video.Front(); e != nil; e = e.Next() {
		au := e.Value.(*senderAU)
		if au.recovery || (au.idr && p.rate > 0 && au.cost > p.videoCapacity()/2) {
			return true
		}
	}
	return false
}

// headAge does not charge a picture for the time a key picture ahead of it
// spent on the wire.
func (p *senderPacer) headAge(now time.Time, au *senderAU) time.Duration {
	if !au.idr && p.keyDone.After(au.at) {
		return now.Sub(p.keyDone)
	}
	return now.Sub(au.at)
}

func (p *senderPacer) expireVideo(now time.Time) {
	for head := p.video.Front(); head != nil; head = p.video.Front() {
		au := head.Value.(*senderAU)
		age := p.headAge(now, au)
		deadline := senderVideoDeadline
		if au.idr {
			deadline = p.recoveryLifetime()
			p.stats.PeakRecoveryAgeMS = max(p.stats.PeakRecoveryAgeMS, age.Milliseconds())
		} else {
			p.stats.PeakAgeMS = max(p.stats.PeakAgeMS, age.Milliseconds())
		}
		if age < deadline {
			return
		}
		if au.idr {
			p.stats.KeyExpired++
		} else {
			p.stats.InterCuts++
		}
		p.cutGOP(au.slot)
	}
}

func (p *senderPacer) state(now time.Time) (age time.Duration, needIDR bool, stats senderQueueStats) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.expireVideo(now)
	stats = p.stats
	if head := p.video.Front(); head != nil {
		au := head.Value.(*senderAU)
		age, stats.HeadKey = p.headAge(now, au), au.idr
	}
	stats.Bytes = p.queued.Load()
	stats.Recovering = p.recovering()
	return age, p.needIDR[0], stats
}

func (p *senderPacer) SetTargetBitrate(rate int) {
	p.setService(rate, false, true, false, 0, 0)
}

func (p *senderPacer) setService(rate int, spare, probe, direct bool, demand, fps int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.accrue(time.Now())
	p.rate, p.spare, p.quietProbe, p.direct = rate, spare, !probe, direct
	p.demandBps = demand
	p.quarter = 0
	if fps > 0 {
		p.quarter = time.Second / time.Duration(fps) / 4
	}
	if !spare {
		p.keyCredit = 0
	}
	if !probe && !p.relayRecovery {
		p.padding.count = 0
		p.padding.saved = 0
	}
	p.accrue(p.lastTick)
}

func (p *senderPacer) accrue(now time.Time) {
	if now.Before(p.lastTick) {
		now = p.lastTick
	}
	elapsed := now.Sub(p.lastTick).Seconds()
	p.lastTick = now
	bytesPerSecond := float64(p.rate) / 8
	maxCredit := max(1400, bytesPerSecond*0.005)
	available := p.credit + elapsed*bytesPerSecond
	if p.spare {
		p.keyCredit = min(float64(senderRecoveryMaxBytes), p.keyCredit+max(0, available-maxCredit))
	}
	p.credit = min(maxCredit, available)
	repairRate := bytesPerSecond * p.repairFraction()
	repairBurst := 0.040
	if p.repairFraction() >= 0.20 {
		repairBurst = 0.080
	}
	p.repairCredit = min(max(1400, repairRate*repairBurst), p.repairCredit+elapsed*repairRate)
}

func (p *senderPacer) removePacket(q *list.List, e *list.Element) senderPacket {
	packet := q.Remove(e).(senderPacket)
	p.account(packet, -1)
	return packet
}

func (p *senderPacer) take(now time.Time) (senderPacket, bool) {
	return p.takeAt(now, nil)
}

// The first packet leaves immediately. Schedule subsequent packets by
// cumulative wire bytes, without accumulating per-packet timer errors.
// Direct wireless pictures share the frame interval with capture jitter
// and the receiver. Keep the existing recovery schedule for key pictures.
func (au *senderAU) packetDelay(now time.Time, p *senderPacer) time.Duration {
	if !au.started {
		au.firstOut = now
		speed := max(4*int64(p.demandBps), 2*int64(p.ackBps))
		span := time.Duration(int64(au.cost) * 8 * int64(time.Second) / speed)
		// strategy: T1
		if p.direct && p.wifi.Load() && !au.idr && !au.recovery && p.demandBps > 0 {
			// Leave room for the final socket write and timer jitter. Recovery
			// pictures retain their old deadline and large-frame burst cap.
			// A full interval caused the next frame to queue behind the current
			// one. Spend up to half at twice demand, less time already queued.
			// Small streams need no extra delay below a 32 Mbps wire rate.
			age := time.Duration(0)
			if !au.at.IsZero() {
				age = max(age, now.Sub(au.at))
			}
			speed = max(2*int64(p.demandBps), 32_000_000)
			span = min(max(p.quarter/2, 2*p.quarter-age), time.Duration(int64(au.cost)*8*int64(time.Second)/speed))
		} else if au.cost <= senderMicroBurstMaxBytes {
			span = min(p.quarter, span)
			// The serial socket writes already pace ordinary LAN pictures.
			// Keep a size-dependent floor on the target rate, but do not
			// speed up recovery pictures or large bursts.
			// strategy: T3
			if p.fastWindows && !au.idr && !au.recovery {
				span = min(span, time.Duration(int64(au.cost)*8*int64(time.Second)/senderMicroMinBurstBps))
			}
		} else {
			burstCap := max(int64(p.rate)*25/10, senderMicroMinBurstBps)
			maxSpan := min(senderMicroMaxSpan, time.Duration(int64(au.cost)*8*int64(time.Second)/burstCap))
			span = min(max(p.quarter, maxSpan), span)
		}
		au.span = span
		return 0
	}
	return au.span*time.Duration(au.sentCost)/time.Duration(au.cost) - now.Sub(au.firstOut)
}

func (p *senderPacer) takeAt(now time.Time, retry *time.Duration) (senderPacket, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return senderPacket{}, false
	}
	p.accrue(now)
	p.expireVideo(now)
	for _, q := range []*list.List{&p.audio, &p.repairs} {
		for e := q.Front(); e != nil; {
			next := e.Next()
			if candidate := e.Value.(senderPacket); !now.Before(candidate.deadline) {
				p.removePacket(q, e)
				if candidate.rtx {
					p.stats.RTXDropped++
					p.stats.RTXLate++
				}
			}
			e = next
		}
		if head := q.Front(); head != nil {
			packet := head.Value.(senderPacket)
			cost := float64(packet.cost())
			if !packet.rtx || p.repairCredit >= cost {
				if p.credit < cost {
					return senderPacket{}, false
				}
				p.credit -= cost
				if packet.rtx {
					p.repairCredit -= cost
				}
				return p.removePacket(q, head), true
			}
		}
	}
	// Padding may only use slack. A not-yet-started trial yields to video and
	// repairs; once a short prepaid train is already mid-flight, finish it so
	// an arriving frame cannot split its spacing and trigger false probeCuts.
	if p.repairs.Len() == 0 && (p.video.Len() == 0 || p.padding.count > 0 && p.padding.sent > 0) {
		if pkt, ok := p.takePadding(now, retry); ok {
			return pkt, true
		}
		if p.video.Len() == 0 || p.padding.count > 0 && p.padding.sent > 0 {
			return senderPacket{}, false
		}
	}
	if head := p.video.Front(); head != nil {
		au := head.Value.(*senderAU)
		packet := au.packets[0]
		cost := packet.cost()
		charge := float64(cost)
		if au.idr && p.spare && !au.started {
			// Release at most a single IDR's accumulated surplus. Unused
			// credit never accelerates the following delta pictures.
			au.keyFund = min(p.keyCredit, max(0, float64(au.cost)-p.credit))
			p.keyCredit = 0
		}
		if !p.spare {
			au.keyFund = 0
		}
		// A short capture burst must not pin every following picture to
		// token pacing until the queue empties. Recheck service at the
		// head, keeping the admission limits and FIFO order unchanged.
		// Once started, a frame can lose permission but never regain it.
		// strategy: T4
		au.micro = (!au.started || au.micro) && p.directService(now)
		if au.micro {
			if delay := au.packetDelay(now, p); delay > 0 {
				if retry != nil {
					*retry = delay
				}
				return senderPacket{}, false
			}
			au.sentCost += cost
		}
		if au.micro || p.credit+au.keyFund >= charge {
			funded := min(au.keyFund, charge)
			au.keyFund -= funded
			p.credit -= charge - funded
			if au.micro {
				// Consume any available tokens without borrowing from later
				// frames or carrying debt into a constrained path.
				p.credit = max(0, p.credit)
				if len(au.packets) == 1 {
					p.stats.MicroFrames++
				}
			}
			p.videoCost -= cost
			// Only assign media sequence numbers to packets that leave the
			// pacer. Pion's sender history is downstream and uses these IDs.
			stream := packet.stream
			packet.longRepair = au.recovery || au.idr
			if !stream.started {
				stream.next, stream.started = packet.header.SequenceNumber, true
			}
			packet.header.SequenceNumber = stream.next
			stream.next++
			p.account(packet, -1)
			au.packets[0] = senderPacket{}
			au.packets, au.started = au.packets[1:], true
			if len(au.packets) == 0 {
				if au.idr {
					p.keyDone = now
				}
				p.video.Remove(head)
			}
			return packet, true
		}
	}
	return senderPacket{}, false
}

func (p *senderPacer) sent(packet senderPacket, at time.Time, err error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	if packet.header.Padding {
		if err != nil {
			packet.stream.next = packet.header.SequenceNumber
		} else {
			stream, seq := packet.stream, packet.header.SequenceNumber
			if stream.history == nil {
				stream.history = new([senderHistorySlots]senderStamp)
			}
			stream.history[seq%senderHistorySlots] = senderStamp{seq: seq, at: at}
		}
		return
	}
	if packet.rtx {
		if err == nil {
			p.stats.RTXSent++
		}
		return
	}
	if err != nil {
		if packet.stream.video {
			// The single drain worker has not dispatched the next packet.
			packet.stream.next = packet.header.SequenceNumber
			p.cutGOP(packet.slot)
		}
		return
	}
	stream, seq := packet.stream, packet.header.SequenceNumber
	if stream.history == nil {
		stream.history = new([senderHistorySlots]senderStamp)
	}
	stream.history[seq%senderHistorySlots] = senderStamp{seq: seq, at: at, key: packet.longRepair}
	if stream.video {
		if p.unackedSince.IsZero() {
			p.unackedSince = at
		}
		p.stats.VideoBytes += int64(len(packet.payload))
		if packet.key && packet.header.Marker {
			p.stats.KeySent++
		}
	}
}

func (p *senderPacer) run() {
	if p.fastWindows {
		// One existing pacer owns the send sequence and socket writes.
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
	}
	tick := time.NewTicker(senderPacerTick)
	defer tick.Stop()
	// Keep the coarse service tick for bandwidth-limited traffic. A
	// reusable timer wakes only for the next packet of a clean direct AU.
	var timer *time.Timer
	var wake <-chan time.Time
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	for {
		select {
		case <-p.done:
			return
		case <-p.ready:
		case <-tick.C:
		case <-wake:
		}
		wake = nil
		for {
			now := time.Now()
			var retry time.Duration
			packet, ok := p.takeAt(now, &retry)
			if !ok {
				if retry > 0 {
					if timer == nil {
						timer = time.NewTimer(retry)
					} else {
						timer.Reset(retry)
					}
					wake = timer.C
				}
				break
			}
			if packet.attrs == nil {
				packet.attrs = make(interceptor.Attributes, 1)
			}
			packet.attrs.Set(senderDepartureKey{}, true)
			_, err := packet.stream.writer.Write(&packet.header, packet.payload, packet.attrs)
			p.sent(packet, now, err)
		}
	}
}

func (p *senderPacer) Close() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		p.closed = true
		close(p.done)
		p.video.Init()
		p.audio.Init()
		p.repairs.Init()
		p.stage = nil
		p.queued.Store(0)
	}
	return nil
}
