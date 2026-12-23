// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

// clampMs keeps a display-only timing sane.
func clampMs(ms float64) float64 { return max(0, min(ms, 10_000)) }

func (s *hostSession) sendQuality(message hostio.QualityMessage) {
	if s.quality.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	if data, err := json.Marshal(message); err == nil {
		if err := s.quality.SendText(string(data)); err != nil {
			s.health.sendErrors++
		}
	}
}

func (s *hostSession) announce() {
	if s.qualityOpen && s.qualityReady {
		capability := s.videoState
		capability.Kind, capability.Version, capability.VideoFormat = "capabilities", 1, s.videoFormatReady
		capability.ExtendedSizes = s.videoFormatReady
		capability.MaxBitrate = s.supportedBitrate()
		capability.HostEnv = enrichHostEnv(s.videoState.HostEnv, s.activePeer.Load())
		s.sendQuality(capability)
		if s.videoFormatReady && len(s.codecOptions) > 0 {
			s.sendCodecState("codec-options", "", "")
		}
	}
	if s.qualityOpen && s.awdlRisk != nil {
		s.sendQuality(hostio.QualityMessage{Kind: hostio.AWDLRisk, AWDLRisk: s.awdlRisk})
	}
	if s.qualityOpen && s.sessionState != nil {
		s.sendQuality(*s.sessionState)
	}
}

func (s *hostSession) sendVideoFatal(id, message string) {
	s.sendQuality(hostio.QualityMessage{Kind: "video-error", ID: id, Error: message, Fatal: true})
	timer := time.NewTimer(2 * time.Second)
	defer timer.Stop()
	for {
		select {
		case receipt := <-s.notice.qualityRequests:
			if receipt.peer == s.pc && receipt.message.Kind == "video-fatal-received" && receipt.message.ID == id {
				return
			}
		case <-timer.C:
			return
		case <-s.ctx.Done():
			return
		}
	}
}

func (s *hostSession) supportedBitrate() int {
	worker := s.workerMaxBitrate
	if worker == 0 {
		worker = hostio.DefaultVideoBitrate
	}
	return min(s.profile.MaxBitrate, worker)
}

func (s *hostSession) streamLimit() (int, int) {
	if s.videoState.LimitWidth > 0 && s.videoState.LimitHeight > 0 {
		return s.videoState.LimitWidth, s.videoState.LimitHeight
	}
	if s.profile.Width > 0 && s.profile.Height > 0 {
		return s.profile.Width, s.profile.Height
	}
	return 7680, 4320
}

func (s *hostSession) streamFPS() int {
	fps := s.activeFPS
	if fps <= 0 {
		fps = s.profile.FPS
	}
	if fps <= 0 {
		fps = 60
	}
	return min(max(fps, 15), 240)
}

// auxiliaryCodec derives the H.265/H.264 codec for multi-screen and window
// lanes from the session's active video codec so every stream stays aligned.
func (s *hostSession) auxiliaryCodec(supportsH265 bool) string {
	if !supportsH265 {
		return hostio.CodecH264
	}
	switch s.videoCodec {
	case hostio.CodecH264:
		return hostio.CodecH264
	case hostio.CodecH265, hostio.CodecAV1:
		return hostio.CodecH265
	default:
		return hostio.CodecH265
	}
}

func (s *hostSession) pathBitrate(requested int) (ceiling, initial int) {
	ceiling, initial = min(requested, s.supportedBitrate()), s.profile.InitialBitrate
	if s.approved.RelayOnly || (s.pc != nil && route(s.pc) == "relay") {
		ceiling = min(ceiling, s.relayProfile.MaxBitrate)
		initial = s.relayProfile.InitialBitrate
	}
	return ceiling, initial
}

func (s *hostSession) clearRejection() {
	s.rateAfterRejection = 0
	s.rejectedTarget = 0
	s.rejectionRetryAfter = time.Time{}
	s.rejectionBackoff = 0
}

func (s *hostSession) applyBitrate() {
	if s.recovery.Timeout != nil || s.multiScreen.layout.Epoch != 0 || s.windowRemote.mainPaused || !s.estimateReceived || !s.connected || s.pending != nil || s.pendingVideo != nil || s.displayPending != nil {
		return
	}
	ceiling, _ := s.pathBitrate(s.qualityCeiling)
	now := time.Now()
	if s.rateAfterRejection > 0 {
		if s.rateConfirmed && !s.rejectionRetryAfter.IsZero() && !now.Before(s.rejectionRetryAfter) {
			// A lower target was confirmed and backoff expired: lift the cap
			// so a transient rejection cannot permanently pin the session.
			s.rateAfterRejection = 0
			s.rejectionRetryAfter = time.Time{}
		} else {
			ceiling = min(ceiling, s.rateAfterRejection)
		}
	}
	if now.Before(s.automaticRetry) {
		return
	}
	if elapsed := now.Sub(s.sentWindow); elapsed >= time.Second && s.videoSent {
		s.sentBytes, s.sentWindow = 0, now
	}
	if pacer := boundedSender(s.activePeer.Load()); pacer != nil {
		_, _, stats := pacer.state(now)
		elapsed := now.Sub(s.wireWindow)
		if s.wireWindow.IsZero() || stats.VideoBytes < s.lastWireBytes {
			s.lastWireBytes, s.wireWindow = stats.VideoBytes, now
			s.sentRate = -1
		} else if elapsed >= time.Second {
			s.sentRate = int(float64((stats.VideoBytes-s.lastWireBytes)*8) / elapsed.Seconds())
			s.lastWireBytes, s.wireWindow = stats.VideoBytes, now
		}
	}
	loss := peerLoss(s.activePeer.Load())
	var queued int64
	var curRTT, peakRTT time.Duration
	if entry, ok := senderPacers.Load(s.activePeer.Load()); ok {
		p := entry.(*measuredPacer)
		queued = p.queued.Load()
		curRTT, peakRTT = p.takeRTT(now)
	}
	// The pacer is already updated synchronously on TWCC. A delayed
	// estimator mailbox must never raise the encoder above that budget.
	target := videoBitrate(min(ceiling, s.lastEstimate), ceiling)
	if entry, ok := senderPacers.Load(s.activePeer.Load()); ok {
		p := entry.(*measuredPacer)
		s.updateProtection(now, p, loss, curRTT, peakRTT)
		budget := p.senderPathVideoBudget()
		if budget == ceiling && loss == 0 && !s.estimateStale {
			target = ceiling
		}
		target = max(hostio.MinVideoBitrate, min(target, budget))
	}
	// Keep adapted-down relay rungs (e.g. 720p15) from handing hardware
	// encoders 4-6x demand, which bloats periodic IDRs and starves probe slack.
	if s.pathName == "relay" && s.adaptation.index > 0 && s.adaptation.index < len(s.adaptation.levels) {
		rungCap := max(hostio.MinVideoBitrate, s.adaptation.demand(s.adaptation.index, s.videoCodec)*2)
		target = min(target, rungCap)
	}
	// Do not turn dispersion noise into a costly hardware retarget.
	// The wire budget still changes immediately on every report.
	// strategy: T9
	falling := target < s.rateBaseline && (target*100 < s.rateBaseline*97 || loss >= 20 || s.rateBaseline > ceiling || queued*8000 > int64(target)*100)
	change := falling || (target > s.rateBaseline*105/100 || target == ceiling && target > s.rateBaseline) && now.Sub(s.lastChange) >= 250*time.Millisecond
	if s.qualityReady && !s.rateConfirmed {
		change = true
	}
	if hostTrace.enabled() {
		hostTrace.rateUpdate(now, &s.rttWin, s.lastEstimate, s.rateBaseline, target, s.sentRate, loss, queued, curRTT, peakRTT, change)
	}
	s.applyTarget(now, target, change)
}

func (s *hostSession) applyTarget(now time.Time, target int, change bool) {
	if change {
		s.lastChange = now
		if hostio.IsColorCodec(s.videoCodec) {
			s.setColorBitrate(target, now)
			s.events.send(Event{Kind: "bitrate-applied", Bitrate: target})
			return
		}
		if !s.qualityReady {
			// Preserve dynamic adaptation for older workers, but do not
			// represent this target as encoder-confirmed.
			s.rateBaseline, s.rateConfirmed = target, false
			s.events.send(Event{Kind: "bitrate", Bitrate: target})
			if !s.legacyBitrateWarned {
				s.legacyBitrateWarned = true
				s.events.send(Event{Kind: "bitrate-unconfirmed", Bitrate: target, Error: "采集器未提供自动码率确认"})
			}
			return
		}
		s.automaticSequence++
		id := fmt.Sprintf("a%x_%x", s.automaticNonce, s.automaticSequence)
		s.pending = &hostio.QualityMessage{ID: id, Target: target}
		s.pendingAutomatic, s.automaticStarted, s.automaticWarned = true, now, false
		s.events.send(Event{Kind: "quality-set", ID: id, Bitrate: target})
	}
}

func (s *hostSession) handleQualityCommand(data []byte) error {
	var reply hostio.QualityMessage
	if json.Unmarshal(data, &reply) != nil {
		return nil
	}
	if reply.Capture != "" {
		s.diag.log.Capture(time.Now(), reply.Capture)
	}
	switch reply.Kind {
	case hostio.SecondDisplayViewOnly:
		if s.approved.Mode == sigproto.ModeDisplay && reply.ViewOnly != nil {
			s.events.setSecondDisplayViewOnly(&s.inputState, *reply.ViewOnly)
			s.announceSecondDisplayViewOnly()
		}
	case "native-input-diagnostics":
		if s.inputState.observe.Load() && reply.NativeInput != nil {
			s.nativeInput = reply.NativeInput
		}
	case "frame-stats":
		s.adaptation.attempts += reply.VTAttempts
		s.adaptation.drops += reply.VTDrops
		// The native host's capture/encode figures, plus our part.
		sendMs := 0.0
		var senderInterval *float64
		if s.sendCount > 0 {
			sendMs = s.sendTotal.Seconds() * 1000 / float64(s.sendCount)
		}
		if entry, ok := senderPacers.Load(s.activePeer.Load()); ok {
			if p := entry.(*measuredPacer); p.rate.Load() > 0 {
				sendMs += float64(p.queued.Load()*8) * 1000 / float64(p.rate.Load())
				if s.sendCount > 0 && reply.EncodeMs > 0 && reply.EncodeMs < 10000 && sendMs >= 0 && sendMs < 10000 {
					value := reply.EncodeMs + sendMs
					if value < 10000 {
						senderInterval = &value
					}
				}
			}
		}
		s.sendTotal, s.sendCount = 0, 0
		capture := hostio.ValidCaptureMs(reply.CaptureMs)
		present := hostio.ValidPresentFPS(reply.PresentFPS)
		s.health.capture, s.health.captureAt = present, time.Now()
		if present != nil {
			s.adaptation.capture = *present
		} else {
			s.adaptation.capture = 0
		}
		encoder := reply.Encoder
		if encoder == "" {
			encoder = s.videoState.Encoder
		}
		backend := hostio.ValidEncoderBackend(reply.EncoderBackend)
		if backend == "" {
			backend = s.videoState.EncoderBackend
		}
		fallback := reply.EncoderFallback || s.videoState.EncoderFallback
		fallbackReason := hostio.SanitizeTelemetryText(reply.EncoderFallbackReason, 120)
		if fallbackReason == "" {
			fallbackReason = s.videoState.EncoderFallbackReason
		}
		gpuName := hostio.SanitizeTelemetryText(reply.GPUName, 128)
		if gpuName == "" {
			gpuName = s.videoState.GPUName
		}
		gpuDriver := hostio.SanitizeTelemetryText(reply.GPUDriverVersion, 64)
		if gpuDriver == "" {
			gpuDriver = s.videoState.GPUDriverVersion
		}
		s.sendQuality(hostio.QualityMessage{
			Kind:                  "frame-stats",
			CaptureMs:             capture,
			CaptureSource:         hostio.ValidCaptureSource(reply.CaptureSource, capture),
			EncodeMs:              clampMs(reply.EncodeMs),
			SendMs:                clampMs(sendMs),
			PresentFPS:            present,
			SenderIntervalMs:      senderInterval,
			SenderIntervalVersion: 1,
			Encoder:               hostio.SanitizeTelemetryText(encoder, 96),
			EncoderBackend:        backend,
			EncoderFallback:       fallback,
			EncoderFallbackReason: fallbackReason,
			GPUName:               gpuName,
			GPUDriverVersion:      gpuDriver,
		})
	case "quality-ready":
		if s.startup.CaptureReady == nil && !s.startupAt.IsZero() && s.connected {
			elapsed := time.Since(s.startupAt).Milliseconds()
			s.startup.CaptureReady = &elapsed
			s.reportStartup()
		}
		s.qualityReady = true
		s.workerMaxBitrate = 0
		if reply.MaxBitrate >= hostio.MinVideoBitrate && reply.MaxBitrate <= hostio.MaxVideoBitrate {
			s.workerMaxBitrate = reply.MaxBitrate
		}
		// A newly ready or replaced encoder must confirm its own rate.
		s.rateConfirmed = false
		s.clearRejection()
		s.videoFormatReady = reply.VideoFormat && hostio.ValidVideoState(reply)
		s.liveCaptureFormats = s.videoFormatReady && reply.LiveCadence
		if s.videoFormatReady {
			s.videoState = reply
			s.activeFPS = reply.FPS
		}
		s.videoState.Encoder, s.videoState.Capture = reply.Encoder, reply.Capture
		s.videoState.EncoderBackend = hostio.ValidEncoderBackend(reply.EncoderBackend)
		s.videoState.EncoderFallback = reply.EncoderFallback
		s.videoState.EncoderFallbackReason = hostio.SanitizeTelemetryText(reply.EncoderFallbackReason, 120)
		s.videoState.GPUName = hostio.SanitizeTelemetryText(reply.GPUName, 128)
		s.videoState.GPUDriverVersion = hostio.SanitizeTelemetryText(reply.GPUDriverVersion, 64)
		s.videoState.CaptureFlow = reply.CaptureFlow
		if env := hostio.SanitizeHostEnv(reply.HostEnv); env != nil {
			s.videoState.HostEnv = env
			if s.videoState.GPUName == "" {
				s.videoState.GPUName = env.GPUName
			}
			if s.videoState.GPUDriverVersion == "" {
				s.videoState.GPUDriverVersion = env.GPUDriverVersion
			}
		}
		s.announce()
	case "capture-state":
		changed := false
		if reply.Encoder != "" && reply.Encoder != s.videoState.Encoder {
			s.videoState.Encoder = reply.Encoder
			changed = true
		}
		if reply.Capture != "" && reply.Capture != s.videoState.Capture {
			s.videoState.Capture = reply.Capture
			changed = true
		}
		if backend := hostio.ValidEncoderBackend(reply.EncoderBackend); backend != "" && backend != s.videoState.EncoderBackend {
			s.videoState.EncoderBackend = backend
			changed = true
		}
		if reply.EncoderFallback != s.videoState.EncoderFallback {
			s.videoState.EncoderFallback = reply.EncoderFallback
			changed = true
		}
		if reason := hostio.SanitizeTelemetryText(reply.EncoderFallbackReason, 120); reason != "" && reason != s.videoState.EncoderFallbackReason {
			s.videoState.EncoderFallbackReason = reason
			changed = true
		}
		if gpu := hostio.SanitizeTelemetryText(reply.GPUName, 128); gpu != "" && gpu != s.videoState.GPUName {
			s.videoState.GPUName = gpu
			changed = true
		}
		if drv := hostio.SanitizeTelemetryText(reply.GPUDriverVersion, 64); drv != "" && drv != s.videoState.GPUDriverVersion {
			s.videoState.GPUDriverVersion = drv
			changed = true
		}
		if changed && s.qualityOpen && s.qualityReady {
			s.sendQuality(hostio.QualityMessage{
				Kind:                  "capture-state",
				Encoder:               s.videoState.Encoder,
				Capture:               s.videoState.Capture,
				EncoderBackend:        s.videoState.EncoderBackend,
				EncoderFallback:       s.videoState.EncoderFallback,
				EncoderFallbackReason: s.videoState.EncoderFallbackReason,
				GPUName:               s.videoState.GPUName,
				GPUDriverVersion:      s.videoState.GPUDriverVersion,
			})
		}
	case hostio.AWDLRisk:
		if reply.AWDLRisk != nil && s.approved.Mode != sigproto.ModeDisplay {
			s.awdlRisk = reply.AWDLRisk
			if s.qualityOpen {
				s.sendQuality(hostio.QualityMessage{Kind: hostio.AWDLRisk, AWDLRisk: s.awdlRisk})
			}
		}
	case "session-state":
		if hostio.ValidSessionState(reply) {
			state := reply
			state.ID = ""
			s.sessionState = &state
			s.sendQuality(reply)
		}
	case "mode-applied", "mode-error":
		if s.modePending != "" && reply.ID == s.modePending {
			s.modePending = ""
			s.resetCaptureVideo()
		}
		if reply.Kind == "mode-applied" {
			s.videoState.Width, s.videoState.Height = reply.Width, reply.Height
			s.videoState.Modes, s.videoState.Mode = reply.Modes, reply.Mode
			s.rateConfirmed = false
			s.clearRejection()
			if s.adaptation.index == 0 {
				s.adaptation.reset(s.videoState, time.Now())
			}
			if reply.Encoder != "" {
				s.videoState.Encoder = reply.Encoder
			}
			if reply.Capture != "" {
				s.videoState.Capture = reply.Capture
			}
		}
		s.sendQuality(reply)
	case "video-format-applied":
		if s.pendingVideo == nil || reply.ID != s.pendingVideo.ID {
			return nil
		}
		if s.videoTimer != nil {
			s.videoTimer.Stop()
			s.videoTimer = nil
		}
		s.videoTimeout = nil
		if reply.Fatal {
			s.sendVideoFatal(reply.ID, reply.Error)
			return fmt.Errorf("视频格式切换失败，采集已停止")
		}
		if !hostio.ValidVideoState(reply) || (reply.Error == "" && (reply.LimitWidth != s.pendingVideo.LimitWidth || reply.LimitHeight != s.pendingVideo.LimitHeight || reply.FPS != s.pendingVideo.FPS)) || (reply.Error != "" && (reply.LimitWidth != s.videoState.LimitWidth || reply.LimitHeight != s.videoState.LimitHeight || reply.FPS != s.videoState.FPS || reply.Width != s.videoState.Width || reply.Height != s.videoState.Height)) {
			s.sendVideoFatal(reply.ID, "采集器未确认有效视频格式")
			return fmt.Errorf("采集器返回的视频格式无效")
		}
		encoder, capture, hostEnv := s.videoState.Encoder, s.videoState.Capture, s.videoState.HostEnv
		previous := s.videoState
		s.videoState = reply
		// The policy belongs to the sender. Capture workers only acknowledge format.
		s.videoState.FixedSize = previous.FixedSize
		if reply.Error == "" && !s.pendingAutoVideo {
			s.videoState.FixedSize = s.pendingVideo.FixedSize
		}
		if reply.Error == "" {
			s.clearRejection()
		}
		if reply.Encoder == "" {
			s.videoState.Encoder = encoder
		}
		if reply.Capture == "" {
			s.videoState.Capture = capture
		}
		if s.videoState.HostEnv == nil {
			s.videoState.HostEnv = hostEnv
		}
		s.activeFPS = reply.FPS
		s.videoState.Modes, s.videoState.Mode = previous.Modes, previous.Mode
		result := reply
		result.Kind = "video-applied"
		if reply.Error != "" {
			result.Kind = "video-error"
		}
		notify := false
		if s.pendingAutoVideo {
			now := time.Now()
			notify = s.adaptation.applied(now, reply.Error == "")
			if reply.Error == "" && s.pathName == "relay" {
				if q := boundedSender(s.activePeer.Load()); q != nil {
					q.mu.Lock()
					q.padding.count, q.padding.saved = 0, 0
					q.padding.last = now
					q.relayProof, q.trialAck = time.Time{}, time.Time{}
					q.mu.Unlock()
				}
			}
		} else if reply.Error == "" {
			// A fresh manual format has not sent a picture yet. Do not
			// immediately fence input again using the prior format's
			// samples. Allow the new track its own startup interval.
			now := time.Now()
			s.adaptation.reset(s.videoState, now)
			s.adaptation.retry = now.Add(senderStartup)
		}
		if !s.pendingAutoVideo {
			s.sendQuality(result)
		} else {
			if reply.Error == "" {
				// A format update is not a new capabilities handshake.
				state := s.videoState
				state.Kind, state.ID = "video-adapted", ""
				state.AdaptationNotice = notify
				s.sendQuality(state)
			}
			if s.liveCaptureFormats && hostTrace.enabled() {
				hostTrace.senderAction("format-result", "fps%d size%dx%d applied%t live%t", reply.FPS, reply.Width, reply.Height, reply.Error == "", reply.LiveCadence)
			}
		}
		s.pendingAutoVideo = false
		s.pendingVideo = nil
		keepReferences := reply.LiveCadence
		if s.liveCaptureFormats {
			sameSize := reply.Width == previous.Width && reply.Height == previous.Height
			keepReferences = sameSize && (reply.Error == "" && reply.LiveCadence || reply.Error != "" && reply.FormatUnchanged)
		}
		if !keepReferences {
			s.invalidateCaptureVideo(!s.liveCaptureFormats || !reply.FreshFormatKeyframe)
		}
		if reply.Error == "" {
			s.syncWindowFormat()
			s.syncMultiScreenFormat()
		}
		s.inputState.generation.Add(1)
	case "quality-applied":
		if s.pending == nil || reply.ID != s.pending.ID {
			return nil
		}
		if s.pendingAutomatic {
			if reply.Error == "" && reply.Bitrate == s.pending.Target {
				s.rateBaseline, s.rateConfirmed = s.pending.Target, true
				if s.rejectedTarget > 0 && s.pending.Target >= s.rejectedTarget ||
					s.rateAfterRejection > 0 && s.pending.Target > s.rateAfterRejection {
					s.clearRejection()
				}
				s.lastChange = time.Now()
				s.events.send(Event{Kind: "bitrate-applied", Bitrate: s.rateBaseline})
			} else {
				captureChanging := reply.Transient ||
					s.displayPending != nil || s.pendingVideo != nil || s.modePending != "" || s.codecChange != nil ||
					reply.Error == "Capture changed" || reply.Error == "Video bitrate is unavailable"
				if captureChanging {
					// A concurrent display/mode/format swap replaced capture;
					// do not treat it as the encoder rejecting this bitrate.
					s.rateConfirmed = false
					s.automaticRetry = time.Now().Add(250 * time.Millisecond)
				} else {
					if reply.Error != "" && s.pending.Target > s.rateBaseline {
						// Confirm a lower target before asking the same encoder to go higher.
						s.rateAfterRejection = max(hostio.MinVideoBitrate, s.rateBaseline+(s.pending.Target-s.rateBaseline)/2)
						s.rejectedTarget = s.pending.Target
						if s.rejectionBackoff == 0 {
							s.rejectionBackoff = 5 * time.Second
						} else {
							s.rejectionBackoff = min(60*time.Second, s.rejectionBackoff*2)
						}
						s.rejectionRetryAfter = time.Now().Add(s.rejectionBackoff)
					}
					// Some APIs can set a value but fail to read it back: the
					// actual setting is unknown even on an error response.
					s.rateConfirmed = false
					s.automaticRetry = time.Now().Add(2 * time.Second)
				}
				s.events.send(Event{Kind: "bitrate-error", Bitrate: s.pending.Target, Error: "采集器未确认自动码率"})
			}
			s.pending, s.pendingAutomatic = nil, false
			return nil
		}
		if reply.Error != "" {
			s.rateConfirmed = false
			s.sendQuality(hostio.QualityMessage{Kind: "error", ID: s.pending.ID, Error: reply.Error})
		} else if reply.Bitrate == s.pending.Target {
			s.confirmManualBitrate(*s.pending)
		} else {
			s.rateConfirmed = false
			s.sendQuality(hostio.QualityMessage{Kind: "error", ID: s.pending.ID, Error: "采集器未确认目标码率"})
		}
		s.pending = nil
	}
	return nil
}

func (s *hostSession) handleMediaFrame(frame hostio.Frame) error {
	if frame.Kind == hostio.VideoMultiScreen {
		s.sendMultiScreenFrame(frame)
		return nil
	}
	if frame.Kind == hostio.VideoWindow {
		s.sendWindowFrame(frame)
		return nil
	}
	if frame.Kind == hostio.VideoColor {
		return s.handleColorFrame(frame)
	}
	var err error
	if frame.Kind == hostio.Video || frame.Kind == hostio.VideoAV1 {
		if s.windowRemote.mainPaused && s.codecChange == nil {
			return nil
		}
		s.health.encoded++
		if s.codecChange != nil && !(s.codecChange.received && hostio.IsHEVCColor(s.videoCodec)) {
			s.observeCodecFrame(frame)
			return nil
		}
		if hostio.IsColorCodec(s.videoCodec) {
			return nil
		}
		if (frame.Kind == hostio.VideoAV1) != (s.videoCodec == hostio.CodecAV1) {
			return nil
		}
		// Choose a sustainable starting format before admitting the first
		// picture, including after a new manual selection.
		if len(s.adaptation.levels) == 0 || s.adaptation.initial {
			s.updateSender(time.Now())
		}
		if s.pendingAutoVideo && s.adaptation.next > s.adaptation.index &&
			s.pendingVideo != nil && s.pendingVideo.LimitWidth != s.videoState.LimitWidth {
			return nil
		}
		rebuilding := !s.liveCaptureFormats && s.codecChange == nil && s.pendingVideo != nil && (!s.pendingAutoVideo ||
			s.pendingVideo.LimitWidth != s.videoState.LimitWidth || s.pendingVideo.LimitHeight != s.videoState.LimitHeight)
		if rebuilding || s.modePending != "" || (s.displayPending != nil && !s.displayApplied) {
			return nil
		}
		if s.videoNeedsKeyframe || !s.videoStarted && (s.config.PrepareVideo || s.videoCodec == hostio.CodecAV1) {
			if !matchingVideoKeyframe(s.videoCodec, frame) {
				return nil
			}
		} else if frame.Kind == hostio.VideoAV1 && !hostio.AV1Picture(frame.Data) {
			return nil
		}
		s.videoStarted = true
		key := matchingVideoKeyframe(s.videoCodec, frame)
		s.adaptation.bytes += len(frame.Data)
		s.adaptation.frames++
		marked := false
		if s.displayPending != nil && s.displayApplied {
			if s.videoCodec == hostio.CodecAV1 {
				if _, keyframe := hostio.AV1Format(frame.Data); keyframe {
					original := len(frame.Data)
					frame.Data = hostio.MarkAV1DisplayFrame(frame.Data, s.displayPending.ID)
					marked = len(frame.Data) > original
				}
			} else if hostio.ContainsIDR(frame.Data) {
				frame.Data = hostio.MarkDisplayFrame(frame.Data, s.displayPending.ID)
				marked = true
			}
		}
		var admitted bool
		admitted, err = s.writeVideoSample(frame, key)
		if admitted {
			s.videoNeedsKeyframe = false
			s.displayMarked = s.displayMarked || marked
			if s.connected && s.startup.FirstSampleWritten == nil && !s.startupAt.IsZero() {
				encoded := max(s.startup.PeerConnected, frame.At.Sub(s.startupAt).Milliseconds())
				written := time.Since(s.startupAt).Milliseconds()
				s.startup.FirstEncoded = &encoded
				s.startup.FirstSampleWritten = &written
				s.reportStartup()
			}
			s.sentBytes += int64(len(frame.Data))
			s.multiScreen.last[0] = frame.At
			if s.multiScreen.started {
				s.multiScreen.sent[0].bytes += len(frame.Data)
				s.multiScreen.sent[0].frames++
			}
			s.videoSent = true
			s.sendTotal += time.Since(frame.At)
			s.sendCount++
		}
		if hostTrace.enabled() {
			var queued int64
			if entry, ok := senderPacers.Load(s.activePeer.Load()); ok {
				queued = entry.(*measuredPacer).queued.Load()
			}
			hostTrace.add(time.Since(frame.At), len(frame.Data), queued, s.rateBaseline, s.lastEstimate, peerLoss(s.activePeer.Load()))
		}
		s.updateCaptureFlow()
	} else if frame.Kind == hostio.Audio && s.audio != nil {
		err = s.audio.WriteSample(media.Sample{Data: frame.Data, Duration: 20 * time.Millisecond})
	} else if frame.Kind == hostio.Clipboard && s.clipboard != nil && s.clipboard.ReadyState() == webrtc.DataChannelStateOpen {
		if _, valid := hostio.ParseClipboard(frame.Data, true); valid {
			_ = s.clipboard.SendText(string(frame.Data))
		}
		return nil
	} else {
		return nil
	}
	if err != nil {
		return fmt.Errorf("无法发送媒体帧：%w", err)
	}
	return nil
}

func (s *hostSession) handleQualityOpened(openedPeer *webrtc.PeerConnection) {
	if openedPeer != s.pc {
		return
	}
	s.qualityOpen = true
	s.announce()
	if s.approved.Mode == sigproto.ModeDisplay {
		s.announceSecondDisplayViewOnly()
	}
	s.reportStartup()
}

func (s *hostSession) announceSecondDisplayViewOnly() {
	enabled := s.inputState.viewOnly.Load()
	s.sendQuality(hostio.QualityMessage{Kind: hostio.SecondDisplayViewOnly, ViewOnly: &enabled})
	s.events.send(Event{Kind: hostio.SecondDisplayViewOnly, ViewOnly: &enabled})
}

func (s *hostSession) reportStartup() {
	if !s.startupRequested || !s.connected || !s.qualityOpen || s.quality.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	milestones := uint8(1)
	if s.startup.CaptureReady != nil {
		milestones |= 2
	}
	if s.startup.FirstSampleWritten != nil {
		milestones |= 4
	}
	if s.startupReported == milestones {
		return
	}
	data, err := json.Marshal(hostio.QualityMessage{Kind: "host-startup", Startup: &s.startup})
	if err == nil && s.quality.SendText(string(data)) == nil {
		s.startupReported = milestones
	}
}

func (s *hostSession) observeInput() {
	gate := &s.inputState
	if !gate.observe.Load() || !s.connected || !s.qualityOpen {
		return
	}
	s.events.send(Event{Kind: "observe-input"})
	s.sendQuality(hostio.QualityMessage{Kind: "host-input-diagnostics", InputDiagnostics: &hostio.HostInputDiagnostics{
		Received: gate.received.Load(), Forwarded: gate.forwarded.Load(), Rejected: gate.rejected.Load(),
		Fenced: gate.fenced.Load(), PipeError: gate.pipeError.Load(), Switching: gate.generation.Load()&1 != 0,
		Native: s.nativeInput,
	}})
}

func (s *hostSession) reportStreamHealth() {
	if !s.streamHealthRequested || !s.connected || !s.qualityOpen ||
		s.quality.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	buffered := s.quality.BufferedAmount()
	if !s.health.allowReport(buffered) {
		return
	}
	ceiling, _ := s.pathBitrate(s.qualityCeiling)
	if s.rateAfterRejection > 0 {
		ceiling = min(ceiling, s.rateAfterRejection)
	}
	sample := hostio.StreamHealth{
		HealthSequence: s.health.sequence, QualityBufferedBytes: buffered,
		HealthQueueSkips: s.health.queueSkips, QualitySendErrors: s.health.sendErrors,
		Width: s.videoState.Width, Height: s.videoState.Height, Codec: s.videoCodec,
		EncoderTargetBps: s.rateBaseline, TargetConfirmed: s.rateConfirmed, CeilingBps: ceiling,
		LossPermille: peerLoss(s.activePeer.Load()), EstimateStale: s.estimateStale,
		CapturePaused: s.captureFlow.paused,
		ChangingVideo: s.displayPending != nil || s.pendingVideo != nil ||
			s.codecChange != nil || s.pending != nil && !s.pendingAutomatic,
	}
	if s.estimateReceived {
		value := s.lastEstimate
		sample.EstimateBps = &value
	}
	if s.sentRate >= 0 && time.Since(s.sentWindow) <= 2*time.Second {
		value := s.sentRate
		sample.SentVideoBps = &value
	}
	if s.pending != nil {
		sample.PendingTargetBps = s.pending.Target
	}
	if p, ok := senderPacers.Load(s.activePeer.Load()); ok {
		pacer := p.(*measuredPacer)
		s.health.snapshot(time.Now(), s.activePeer.Load(), pacer, &sample)
		sample.PacerBps, sample.PacerQueueBytes = pacer.rate.Load(), max(0, pacer.queued.Load())
		if pacer.pathStats != nil {
			sample.PathStats = pacer.pathStats()
			sample.PathStats["nack"] = int(sample.NACK)
			sample.PathStats["pli"] = int(sample.PLI)
			sample.PathStats["fir"] = int(sample.FIR)
			sample.PathStats["keyframeRequests"] = int(sample.KeyframeRequests)
			if q := pacer.bounded; q != nil {
				q.mu.Lock()
				sample.PathStats["microFrames"] = q.stats.MicroFrames
				sample.PathStats["rtx"] = q.stats.RTXSent
				sample.PathStats["rtxDropped"] = q.stats.RTXDropped
				sample.PathStats["keySent"] = q.stats.KeySent
				sample.PathStats["gopCuts"] = q.stats.GOPCuts
				q.mu.Unlock()
			}
			pacer.mu.Lock()
			sample.PathStats["demandBps"] = pacer.demand
			sample.PathStats["goalBps"] = int(pacer.probeUntil.Load())
			pacer.mu.Unlock()
			if s.sentRate >= 0 && time.Since(s.wireWindow) <= 2*time.Second {
				sample.PathStats["videoBps"] = s.sentRate
			}
		}
	}
	s.sendQuality(hostio.QualityMessage{Kind: hostio.StreamHealthSample, StreamHealth: &sample})
}

func (s *hostSession) handleVideoTimeout() error {
	if change := s.codecChange; change != nil {
		return s.failCodecChange("编码器切换超时")
	}
	if s.pendingVideo != nil {
		s.sendVideoFatal(s.pendingVideo.ID, "采集器未确认视频切换，会话已停止")
		return fmt.Errorf("视频格式切换超时")
	}
	return nil
}

func (s *hostSession) handleQualityRequest(incoming peerQuality) {
	if incoming.peer != s.pc {
		return
	}
	request := incoming.message
	if request.Kind == hostio.AWDLRisk {
		if request.AWDLRisk != nil && s.approved.Mode != sigproto.ModeDisplay {
			s.events.send(Event{Kind: hostio.AWDLRisk, AWDLRisk: request.AWDLRisk})
		}
		return
	}
	if request.Kind == "observe-startup" {
		s.startupRequested = true
		s.reportStartup()
		return
	}
	if request.Kind == hostio.ObserveStreamHealth {
		s.streamHealthRequested = true
		return
	}
	if request.Kind == "observe-input" && s.approved.Mode == "control" {
		if !s.inputState.observe.Swap(true) {
			s.observeInput()
		}
		return
	}
	if request.Kind == "color-unavailable" {
		if s.videoCodec == request.Codec && hostio.IsAdvancedColor(request.Codec) {
			if change := s.codecChange; change != nil {
				// The presentation deadline will restore the previous mode.
				s.videoTimer.Reset(time.Millisecond)
			} else {
				s.restoreRegularColor("主控端无法继续显示此色彩模式")
			}
		}
		return
	}
	if hostio.ValidCodecRequest(request) {
		s.handleCodecRequest(request)
		return
	}
	if request.Kind == "video-fatal-received" {
		return
	}
	if request.Kind == "set-session" {
		if !s.connected {
			return
		}
		s.events.send(Event{Kind: "session-set", ID: request.ID, Session: request.Session})
		return
	}
	if request.Kind == "set-mode" {
		if !s.connected || s.modePending != "" || s.pendingVideo != nil || s.displayPending != nil || (s.pending != nil && !s.pendingAutomatic) || hostio.IsColorCodec(s.videoCodec) {
			s.sendQuality(hostio.QualityMessage{Kind: "mode-error", ID: request.ID, Error: "另一项切换正在进行"})
			return
		}
		s.modePending = request.ID
		s.updateCaptureFlow()
		if s.multiScreen.layout.Epoch != 0 {
			s.stopMultiScreen("")
		}
		s.events.send(Event{Kind: "display-mode-set", ID: request.ID, Mode: request.Mode})
		return
	}
	if request.Kind == "set-video" {
		if !s.connected || !s.videoFormatReady || s.modePending != "" || s.pending != nil || s.pendingVideo != nil || s.displayPending != nil {
			s.sendQuality(hostio.QualityMessage{Kind: "video-error", ID: request.ID, Error: "视频设置不可用或另一项切换正在进行", ErrorCode: hostio.ErrQualityBusy})
			return
		}
		request.FPS = capSenderFPS(request.FPS, s.senderSourceFPS())
		s.startVideoFormat(request, false)
		return
	}
	if !s.connected || !s.qualityReady {
		s.sendQuality(hostio.QualityMessage{Kind: "error", ID: request.ID, Error: "被控端暂不支持调整"})
		return
	}
	if s.pending != nil || s.pendingVideo != nil || s.displayPending != nil {
		reason, code := "上一项调整尚未完成", hostio.ErrQualityBusy
		if s.pendingAutomatic && s.automaticWarned {
			reason, code = "采集器尚未确认自动码率，请断开后重新连接", ""
		}
		s.sendQuality(hostio.QualityMessage{Kind: "error", ID: request.ID, Error: reason, ErrorCode: code})
		return
	}
	request.Bitrate = min(request.Bitrate, s.supportedBitrate())
	ceiling, initial := s.pathBitrate(request.Bitrate)
	encoded := s.rateBaseline
	if s.multiScreen.layout.Epoch != 0 {
		// A manual ceiling covers the entire session, not just the main encoder.
		for _, rate := range s.multiScreen.rates[1:] {
			encoded += rate
		}
		// During startup there is no confirmed split to preserve. Keep
		// the previous single-encoder fallback for this transitional state.
		if !s.multiScreen.started {
			s.stopMultiScreen("")
		}
	}
	request.Target = qualityTarget(ceiling, encoded, initial, s.estimateReceived)
	if entry, ok := senderPacers.Load(s.activePeer.Load()); ok {
		// The new ceiling is a wire limit too. Apply the same reserve
		// as the automatic controller on this very first request, so
		// the next tick need not start another encoder transaction.
		wireTarget := videoBitrate(ceiling, ceiling)
		budget := entry.(*measuredPacer).senderPathVideoBudget()
		request.Target = max(hostio.MinVideoBitrate, min(request.Target, wireTarget, budget))
	}
	if m := &s.multiScreen; m.layout.Epoch != 0 {
		// Lower auxiliary rates before changing the main encoder. The normal
		// allocator may release increases only after the manual request settles.
		now := time.Now()
		shares := m.shares(request.Target, now)
		request.Target = shares[0]
		s.limitMultiScreenAux(shares, now)
	}
	if s.rateConfirmed && request.Target == s.rateBaseline {
		s.confirmManualBitrate(request)
		return
	}
	if hostio.IsColorCodec(s.videoCodec) {
		s.setColorBitrate(request.Target, time.Now())
		s.confirmManualBitrate(request)
		return
	}
	s.pending = &request
	s.events.send(Event{Kind: "quality-set", ID: request.ID, Bitrate: request.Target})
}

func (s *hostSession) confirmManualBitrate(request hostio.QualityMessage) {
	s.qualityCeiling, s.rateBaseline, s.rateConfirmed = request.Bitrate, request.Target, true
	s.clearRejection()
	s.updatePath()
	now := time.Now()
	s.lastChange = now
	pc := s.activePeer.Load()
	if entry, ok := senderPacers.Load(pc); ok {
		ceiling, _ := s.pathBitrate(s.qualityCeiling)
		entry.(*measuredPacer).setCeiling(ceiling, s.pathName == "direct")
	}
	s.sendQuality(hostio.QualityMessage{Kind: "applied", ID: request.ID, Bitrate: s.qualityCeiling, Target: s.rateBaseline})
	if s.windowRemote.hasActive() {
		s.rebalanceWindowRates(now, true)
	}
	if s.multiScreen.layout.Epoch != 0 {
		s.multiScreen.lastRate = time.Time{}
		s.tickMultiScreen(now)
	}
}

// A rebuilt capture starts a new reference chain on the same RTP track.
func (s *hostSession) resetCaptureVideo() {
	s.invalidateCaptureVideo(true)
}

func (s *hostSession) invalidateCaptureVideo(requestKeyframe bool) {
	if hostio.IsColorCodec(s.videoCodec) {
		return
	}
	if pacer := boundedSender(s.activePeer.Load()); pacer != nil {
		pacer.resetVideo(0)
	}
	s.videoNeedsKeyframe = true
	if requestKeyframe {
		s.events.send(Event{Kind: "keyframe"})
	}
}

func (s *hostSession) startVideoFormat(request hostio.QualityMessage, automatic bool) {
	s.inputState.generation.Add(1)
	s.pendingVideo, s.pendingAutoVideo = &request, automatic
	s.videoTimer = time.NewTimer(30 * time.Second)
	s.videoTimeout = s.videoTimer.C
	s.updateCaptureFlow()
	if s.liveCaptureFormats && hostTrace.enabled() {
		hostTrace.senderAction("format-request", "fps%d limit%dx%d auto%t", request.FPS, request.LimitWidth, request.LimitHeight, automatic)
	}
	s.events.send(Event{Kind: "video-format-set", ID: request.ID, LimitWidth: request.LimitWidth,
		LimitHeight: request.LimitHeight, FPS: request.FPS, AutomaticFormat: automatic})
}

func isMFTEncoder(label string) bool {
	// The host adds "(GPU)" when pictures reach the encoder as textures.
	label = strings.TrimSuffix(strings.ToLower(label), " (gpu)")
	return strings.HasSuffix(label, " · amd") || strings.Contains(label, "mft") || strings.Contains(label, "media foundation")
}

func (s *hostSession) handleBitrateReport(bitrate int) {
	s.lastEstimate = bitrate
	s.estimateReceived = true
	s.applyBitrate()
}

func (s *hostSession) handleBitrateTick() {
	s.updatePath()
	if s.pendingAutomatic && !s.automaticWarned && time.Since(s.automaticStarted) >= 8*time.Second {
		// Retrying without a reply is unsafe: this protocol has no
		// cancellation or idempotency barrier, so the first request
		// could otherwise overwrite a later quality or route change.
		s.automaticWarned = true
		s.events.send(Event{Kind: "bitrate-waiting", Bitrate: s.pending.Target, Error: "采集器尚未确认自动码率"})
	}
	s.updateSender(time.Now())
	s.applyBitrate()
}
