// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"slices"
	"sync/atomic"
	"time"

	"github.com/pepedd864/open-remote/internal/agent/gcc"
	"github.com/pepedd864/open-remote/internal/filetransfer"
	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pepedd864/open-remote/internal/rtc"
	sigclient "github.com/pepedd864/open-remote/internal/signal/client"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
)

type Config struct {
	Resident        bool
	Origin          string
	HostKey         string
	Account         bool
	IncludeLoopback bool
	// DisplayWait is injectable for isolated tests; zero uses the normal interval.
	DisplayWait time.Duration
	// LoopbackOnly restricts ICE to the loopback interface.
	LoopbackOnly bool
	// Codecs the native host can encode.
	// Empty means H.264 only.
	Codecs []string
	// PrepareVideo lets an updated native worker open capture before the RTP track binds.
	PrepareVideo bool
	MultiScreen  bool
	WindowRemote bool
	HardwareH264 bool
}

type Registration struct {
	Token          string          `json:"token"`
	Device         sigproto.Device `json:"device"`
	DisplayTarget  string          `json:"displayTarget,omitempty"`
	DisplayProfile string          `json:"displayProfile,omitempty"`
}

type Event struct {
	AWDLRisk *bool `json:"awdlRisk,omitempty"`
	// Slot identifies the native auxiliary capture stream.
	ScreenSlot uint8  `json:"slot,omitempty"`
	WindowID   uint64 `json:"windowId,omitempty"`

	ID              string                   `json:"id,omitempty"`
	FileName        string                   `json:"fileName,omitempty"`
	Profile         string                   `json:"profile,omitempty"`
	Clipboard       bool                     `json:"clipboard,omitempty"`
	Clip            *hostio.ClipboardMessage `json:"clip,omitempty"`
	RichClip        *hostio.RichClipboard    `json:"richClip,omitempty"`
	Width           int                      `json:"width,omitempty"`
	Height          int                      `json:"height,omitempty"`
	AutomaticFormat bool                     `json:"automaticFormat,omitempty"`
	FPS             int                      `json:"fps,omitempty"`
	Bitrate         int                      `json:"bitrate,omitempty"`
	LimitWidth      int                      `json:"limitWidth,omitempty"`
	LimitHeight     int                      `json:"limitHeight,omitempty"`
	Kind            string                   `json:"kind"`
	Code            string                   `json:"code,omitempty"`
	Account         bool                     `json:"account,omitempty"`
	Assist          bool                     `json:"assist,omitempty"`
	Verified        bool                     `json:"verified,omitempty"`
	Requester       *sigproto.DeviceLabel    `json:"requester,omitempty"`
	RequesterUser   string                   `json:"requesterUser,omitempty"`
	Expires         int64                    `json:"expires,omitempty"`
	Mode            string                   `json:"mode,omitempty"`
	ViewOnly        *bool                    `json:"viewOnly,omitempty"`
	Audio           bool                     `json:"audio,omitempty"`
	Epoch           uint32                   `json:"epoch,omitempty"`
	InstallDriver   bool                     `json:"installDriver,omitempty"`
	Packet          []byte                   `json:"packet,omitempty"`
	Route           string                   `json:"route,omitempty"`
	Input           *hostio.Input            `json:"input,omitempty"`
	Error           string                   `json:"error,omitempty"`
	Display         string                   `json:"display,omitempty"`
	SystemScale     int                      `json:"systemScale,omitempty"`
	Scale           int                      `json:"scale,omitempty"`
	Codec           string                   `json:"codec,omitempty"`
	AppID           string                   `json:"appId,omitempty"`
	KnownIcons      []string                 `json:"knownIcons,omitempty"`

	// The requested virtual display refresh rate, independent of video FPS.
	RefreshMilliHz int `json:"refreshMilliHz,omitempty"`

	// session-set: the viewer's privacy, lock and sound choices.
	Session *hostio.SessionSettings `json:"session,omitempty"`

	UnlockRequest *hostio.UnlockRequest `json:"unlock,omitempty"`
}

type hostSession struct {
	diag       hostDiagnostics
	heartbeat  <-chan time.Time
	recovery   rtc.Recovery
	ctx        context.Context
	config     Config
	events     *eventWriter
	frames     <-chan hostio.Frame
	localFail  <-chan error
	messages   <-chan sigproto.Message
	signalFail <-chan error

	multiScreen     multiScreenHost
	multiScreenOpen chan struct{}
	windowRemote    windowHost

	approved         sigproto.Message
	profile          sigproto.Profile
	relayProfile     sigproto.Profile
	videoCodec       string
	videoStarted     bool
	preparedPicture  *hostio.Frame
	codecPreference  string
	codecOptions     []hostio.VideoCodecOption
	videoTracks      map[string]*webrtc.TrackLocalStaticSample
	codecChange      *videoCodecChange
	color            *colorSender
	colorWake        <-chan time.Time
	colorClosed      chan struct{}
	startupAt        time.Time
	startup          hostio.StartupTiming
	startupReported  uint8
	startupRequested bool
	nativeInput      *hostio.NativeInputDiagnostics

	pc             *webrtc.PeerConnection
	activePeer     atomic.Pointer[webrtc.PeerConnection]
	video          *webrtc.TrackLocalStaticSample
	audio          *webrtc.TrackLocalStaticSample
	micAllowed     bool
	microphone     *hostMicrophone
	files          *sessionFiles
	inputState     inputGate
	notice         *controlEvents
	controls       *hostControls
	quality        *webrtc.DataChannel
	display        *webrtc.DataChannel
	launch         *webrtc.DataChannel
	unlock         unlockSession
	clipboard      *webrtc.DataChannel
	richClipboard  *hostio.ClipboardSender
	clipboardV2    bool
	bitrateReports chan int
	states         chan peerState
	connectTimeout *time.Timer
	connected      bool

	// The initial setting is passed to a newly constructed encoder. On legacy
	// workers, later values are only requested targets, not confirmations.
	rateBaseline     int
	rateConfirmed    bool
	lastEstimate     int
	estimateReceived bool
	health           healthWindow
	rttWin           rttWindow
	estimateStale    bool
	sentBytes        int64
	sentRate         int
	sentWindow       time.Time
	// Pipe-to-WebRTC time of the frames since the last frame-stats.
	sendTotal           time.Duration
	sendCount           int
	videoSent           bool
	qualityCeiling      int
	workerMaxBitrate    int
	rateAfterRejection  int
	rejectedTarget      int
	rejectionRetryAfter time.Time
	rejectionBackoff    time.Duration
	qualityOpen         bool
	qualityReady        bool
	videoFormatReady    bool
	videoState          hostio.QualityMessage
	activeFPS           int
	pendingVideo        *hostio.QualityMessage
	wireWindow          time.Time
	lastWireBytes       int64
	pathPeer            *webrtc.PeerConnection
	pathName            string
	pathStarted         time.Time
	adaptation          adaptation
	liveCaptureFormats  bool
	pendingAutoVideo    bool
	videoNeedsKeyframe  bool
	modePending         string
	videoTimeout        <-chan time.Time
	videoTimer          *time.Timer
	captureFlow         captureFlow
	flowWake            <-chan time.Time

	streamHealthRequested bool

	displayList             hostio.DisplayMessage
	displayPending          *hostio.DisplayMessage
	lastDisplayConfirmation hostio.DisplayMessage
	displayMarked           bool
	displayApplied          bool
	displayTimeout          <-chan time.Time
	displayTimer            *time.Timer
	displayWait             time.Duration

	pending             *hostio.QualityMessage
	pendingAutomatic    bool
	automaticStarted    time.Time
	automaticRetry      time.Time
	automaticWarned     bool
	legacyBitrateWarned bool
	// The worker sees both viewer and automatic request IDs. Use an
	// unguessable session namespace so a late automatic reply cannot satisfy
	// a later viewer request with the same ID.
	automaticNonce    [16]byte
	automaticSequence uint64
	// The host's latest session-state, repeated to a viewer that opens the
	// quality channel late.
	sessionState *hostio.QualityMessage
	awdlRisk     *bool
	lastChange   time.Time

	diagnosticsTick *time.Ticker
	bitrateTick     *time.Ticker
}

func (s *hostSession) close() {
	s.activePeer.Store(nil)
	if s.files != nil {
		s.files.mu.Lock()
		s.files.active, s.files.owner = nil, nil
		s.files.receiver.Cancel()
		s.files.mu.Unlock()
	}
	if s.microphone != nil {
		s.microphone.stop()
	}
	if s.bitrateTick != nil {
		s.bitrateTick.Stop()
	}
	if s.diagnosticsTick != nil {
		s.diagnosticsTick.Stop()
	}
	if s.displayTimer != nil {
		s.displayTimer.Stop()
	}
	if s.videoTimer != nil {
		s.videoTimer.Stop()
	}
	if s.connectTimeout != nil {
		s.connectTimeout.Stop()
	}
	if s.pc != nil {
		// A remote DTLS shutdown can already be closing the peer. Close
		// alone returns early in that case, before pacer/FEC unregister.
		// This runs on the session loop, outside Pion callbacks.
		if s.config.Resident {
			_ = s.pc.GracefulClose()
		} else {
			_ = s.pc.Close()
		}
		peerLosses.Delete(s.pc)
	}
}

func Run(ctx context.Context, config Config, source io.ReadCloser, out io.Writer) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	defer source.Close()
	encoder := json.NewEncoder(out)
	frames := make(chan hostio.Frame, 2)
	localFailure := make(chan error, 1)
	stopOnEOF := config.Resident
	go func() {
		for {
			frame, err := hostio.Read(source)
			frame.At = time.Now()
			if err != nil {
				localFailure <- err
				if stopOnEOF {
					cancel()
				}
				return
			}
			select {
			case frames <- frame:
			case <-ctx.Done():
				return
			}
		}
	}()

	role, token := "host", config.HostKey
	var registration Registration
	if config.Account {
		select {
		case frame := <-frames:
			if frame.Kind != hostio.Command || json.Unmarshal(frame.Data, &registration) != nil || registration.Token == "" {
				return fmt.Errorf("设备登记信息无效")
			}
		case <-localFailure:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(5 * time.Second):
			return fmt.Errorf("缺少设备登记信息")
		}
		role, token = "account/host", registration.Token
		if registration.DisplayTarget != "" {
			role = "account/display"
		}
	}

	config.Resident = config.Resident && config.Account && registration.DisplayTarget == "" && registration.Device.Accepts
	worker := hostWorker{config: config, registration: registration, frames: frames, localFailure: localFailure, encoder: encoder}
	if config.Resident {
		tick := time.NewTicker(5 * time.Second)
		defer tick.Stop()
		worker.heartbeat = tick.C
	}
	backoff := 100 * time.Millisecond
	for {
		err := worker.serve(ctx, role, token, &backoff)
		if !config.Resident || ctx.Err() != nil {
			return err
		}
		// A legacy server closes its socket after a pair. Network failures
		// likewise replace only the socket, never the process or its stdin.
		_ = encoder.Encode(Event{Kind: "offline"})
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(backoff):
		}
		backoff = min(10*time.Second, 2*backoff)
	}
}

type hostWorker struct {
	config       Config
	registration Registration
	frames       <-chan hostio.Frame
	localFailure <-chan error
	encoder      *json.Encoder
	heartbeat    <-chan time.Time
}

func (w *hostWorker) serve(parent context.Context, role, token string, backoff *time.Duration) error {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	config, registration, localFailure, heartbeat := w.config, w.registration, w.localFailure, w.heartbeat
	events := &eventWriter{out: w.encoder}
	dial, stopDial := context.WithTimeout(ctx, 8*time.Second)
	ws, err := sigclient.DialAuthorized(dial, config.Origin, role, token)
	stopDial()
	if err != nil {
		return fmt.Errorf("无法连接信令服务器：%w", err)
	}
	defer ws.CloseNow()
	messages := make(chan sigproto.Message, 1)
	signalFailure := make(chan error, 1)
	go func() {
		for {
			msg, err := sigclient.Read(ctx, ws)
			if err != nil {
				signalFailure <- err
				close(signalFailure)
				return
			}
			select {
			case messages <- msg:
			case <-ctx.Done():
				return
			}
		}
	}()

	nextSignal := func(kind string, timeout time.Duration) (sigproto.Message, error) {
		var deadline <-chan time.Time
		if timeout > 0 {
			timer := time.NewTimer(timeout)
			defer timer.Stop()
			deadline = timer.C
		}
		for {
			select {
			case <-heartbeat:
				events.send(Event{Kind: "heartbeat"})
				continue
			case msg := <-messages:
				if msg.Kind == "error" {
					return sigproto.Message{}, errors.New(msg.Error)
				}
				if msg.Kind == kind {
					return msg, nil
				}
			case <-signalFailure:
			case <-localFailure:
				return sigproto.Message{}, context.Canceled
			case <-ctx.Done():
				return sigproto.Message{}, ctx.Err()
			case <-deadline:
			}
			return sigproto.Message{}, fmt.Errorf("信令连接关闭或超时")
		}
	}
	writeSignal := func(msg sigproto.Message) error {
		deadline, stop := context.WithTimeout(ctx, 5*time.Second)
		defer stop()
		return sigclient.Write(deadline, ws, msg)
	}
	if config.Account {
		if err := writeSignal(sigproto.Message{Kind: "register", Resident: config.Resident, Device: &registration.Device, Target: registration.DisplayTarget, Profile: registration.DisplayProfile}); err != nil {
			return err
		}
	}
	ready, err := nextSignal("ready", 8*time.Second)
	if err != nil {
		return err
	}
	local := sigclient.LocalCapability(config.Origin, token)
	if ready.LAN != local || ready.Account != (config.Account && !local) {
		return fmt.Errorf("连接类型与设备登记不一致")
	}
	*backoff = 100 * time.Millisecond
	for {
		events.send(Event{Kind: "ready", Code: ready.Code, Expires: ready.Expires, Account: ready.Account})
		waitForRequest := 5*time.Minute + 8*time.Second
		if config.Account {
			waitForRequest = 0
			if registration.DisplayTarget != "" {
				waitForRequest = time.Minute
			}
		}
		request, err := nextSignal("request", waitForRequest)
		if err != nil {
			return err
		}

		err = w.runRequest(ctx, request, events, messages, signalFailure, writeSignal, nextSignal)
		end := endMessage(err)
		if local := hostEnd(""); errors.As(err, &local) && local == "" {
			err = nil
		}
		if !config.Resident {
			if end.ErrorCode != "" {
				_ = writeSignal(end)
			}
			return err
		}
		// Retire every old callback under the same gate as input and clipboard.
		events.mu.Lock()
		events.out = json.NewEncoder(io.Discard)
		events.mu.Unlock()
		events = &eventWriter{out: w.encoder}
		if err != nil {
			events.send(Event{Kind: "error", Error: err.Error()})
		}
		// DTLS can close before the broker notices viewer EOF. Wait for
		// its release barrier before publishing session-ended locally.
		// A legacy broker never echoes Resident and re-registers instead.
		reuse := ready.Resident && writeSignal(end) == nil &&
			waitHostReset(ctx, messages, signalFailure)
		events.send(Event{Kind: "session-ended"})
		if err = w.awaitCleanup(ctx); err != nil {
			return err
		}
		if !reuse {
			return nil
		}
		if err = writeSignal(sigproto.Message{Kind: "host-idle"}); err != nil {
			return err
		}
	}
}

func waitHostReset(ctx context.Context, messages <-chan sigproto.Message, failed <-chan error) bool {
	deadline := time.NewTimer(3 * time.Second)
	defer deadline.Stop()
	for {
		select {
		case msg := <-messages:
			if msg.Kind == "reset-host" {
				return true
			}
		case <-ctx.Done():
			return false
		case <-failed:
			return false
		case <-deadline.C:
			return false
		}
	}
}

// Only the replacement native writer can acknowledge cleanup, ordered behind
// the final queued frames. No media or approval crosses this fence.
func (w *hostWorker) awaitCleanup(ctx context.Context) error {
	for {
		select {
		case frame := <-w.frames:
			if frame.Kind == hostio.Command && isHostCommand(frame.Data, "host-clean") {
				return nil
			}
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

// hostEnd is an end requested by the native host: empty when the person at the
// computer closed the session, otherwise what failed there.
type hostEnd string

func (e hostEnd) Error() string {
	if e == "" {
		return "本机已结束会话"
	}
	return string(e)
}

func parseHostEnd(data []byte) hostEnd {
	var command struct {
		Error string `json:"error"`
	}
	_ = json.Unmarshal(data, &command)
	return hostEnd(command.Error)
}

// endMessage tells the viewer why the session is over. A plain "end" means the
// viewer left by itself.
func endMessage(err error) sigproto.Message {
	end := sigproto.Message{Kind: "end"}
	var local hostEnd
	ok := errors.As(err, &local)
	switch {
	case err == nil:
	case errors.Is(err, rtc.ErrRecovery):
		// Nobody hung up. A phone frozen in the background may rejoin.
		end.ErrorCode = sigproto.ErrRecoveryFailed
	case ok && local == "":
		end.ErrorCode = sigproto.ErrHostClosed
	default:
		end.ErrorCode, end.Error = sigproto.ErrHostFailed, err.Error()
	}
	return end
}

func isHostCommand(data []byte, kind string) bool {
	var command struct {
		Kind string `json:"kind"`
	}
	return json.Unmarshal(data, &command) == nil && command.Kind == kind
}

func (w *hostWorker) runRequest(parent context.Context, request sigproto.Message, events *eventWriter, messages <-chan sigproto.Message, signalFailure <-chan error, writeSignal func(sigproto.Message) error, nextSignal func(string, time.Duration) (sigproto.Message, error)) (result error) {
	ctx := parent
	var err error
	config, registration, frames, localFailure := w.config, w.registration, w.frames, w.localFailure
	startupAt := time.Now()
	if config.Account {
		lan := sigclient.LocalCapability(config.Origin, registration.Token)
		if lan != request.LAN || (lan && (request.Account || request.Assist)) || (!request.Account && !request.Assist && !lan) || !registration.Device.Accepts {
			return fmt.Errorf("本机未允许该类型的连接")
		}
	} else if request.Account || request.Assist {
		return fmt.Errorf("本机未允许该类型的连接")
	}
	display := registration.DisplayTarget != ""
	if display != (request.Mode == sigproto.ModeDisplay) || display && (!request.Account || request.Assist ||
		request.Source != registration.DisplayTarget || request.Profile != registration.DisplayProfile) {
		return fmt.Errorf("无线副屏连接与设备邀请不一致")
	}
	profile, valid := sigproto.VideoProfile(request.Profile)
	if !valid {
		return fmt.Errorf("无法协商画质档位")
	}
	events.send(Event{
		Kind:          "request",
		Mode:          request.Mode,
		Profile:       request.Profile,
		Account:       request.Account,
		Assist:        request.Assist,
		Verified:      request.Verified,
		Requester:     request.Requester,
		RequesterUser: request.RequesterUser,
	})

	var approval hostio.Approval
	select {
	case frame := <-frames:
		if frame.Kind != hostio.Command || json.Unmarshal(frame.Data, &approval) != nil {
			return fmt.Errorf("无法读取本机确认")
		}
	case <-localFailure:
		return nil
	case <-messages:
		return fmt.Errorf("连接请求已离开")
	case <-signalFailure:
		return fmt.Errorf("连接请求已离开")
	case <-ctx.Done():
		return nil
	case <-time.After(45 * time.Second):
		return fmt.Errorf("本机确认超时")
	}
	if display && approval.Mode != "deny" {
		approval = hostio.Approval{Mode: sigproto.ModeDisplay}
	}
	if approval.MultiScreen != nil {
		config.MultiScreen = config.MultiScreen && *approval.MultiScreen
	}
	var receiver *filetransfer.Receiver
	if (approval.Mode == sigproto.ModeControl || approval.Mode == sigproto.ModeView) && approval.FileDirectory != "" {
		receiver, err = filetransfer.Open(approval.FileDirectory)
		if err != nil {
			return fmt.Errorf("无法打开收件目录")
		}
		defer receiver.Close()
	}
	if err = writeSignal(sigproto.Message{Kind: "approval", Trickle: request.Account && !request.Assist && !display, Handoff: request.Account && !request.Assist && !display, ICERestart: !config.LoopbackOnly, Mode: approval.Mode, Audio: approval.Audio, Clipboard: approval.Clipboard, Files: receiver != nil}); err != nil {
		return err
	}
	approvalSent := time.Since(startupAt).Milliseconds()
	if approval.Mode == "deny" {
		return nil
	}
	approved, err := nextSignal("accepted", 8*time.Second)
	if err != nil {
		return err
	}
	if approved.Mode != approval.Mode || approved.Audio != approval.Audio || approved.Profile != request.Profile || approved.Clipboard != approval.Clipboard || approved.Files != (receiver != nil) {
		return fmt.Errorf("服务器返回的权限与本机确认不一致")
	}
	// This permission comes from the original same-account request.
	approved.Account = !display && request.Account && !request.Assist && hostio.SecureUnlockOrigin(config.Origin)

	acceptedAt := time.Since(startupAt).Milliseconds()
	relayProfile := profile
	if approved.RelayVideoBitrate >= 400_000 {
		relayProfile.MaxBitrate = min(profile.MaxBitrate, approved.RelayVideoBitrate)
		relayProfile.InitialBitrate = min(profile.InitialBitrate, relayProfile.MaxBitrate, 900_000)
	}
	profile.InitialBitrate = min(profile.InitialBitrate, videoBitrate(gcc.PathStart, profile.MaxBitrate))
	relayProfile.InitialBitrate = min(relayProfile.InitialBitrate, profile.InitialBitrate)
	initialBitrate := profile.InitialBitrate
	if approved.RelayOnly {
		initialBitrate = relayProfile.InitialBitrate
	}
	displayWait := config.DisplayWait
	if displayWait <= 0 {
		displayWait = 12 * time.Second
	}
	ctx, cancel := context.WithCancel(ctx)
	// strategy: T6
	s := &hostSession{
		heartbeat:      w.heartbeat,
		ctx:            ctx,
		config:         config,
		events:         events,
		frames:         frames,
		localFail:      localFailure,
		messages:       messages,
		signalFail:     signalFailure,
		approved:       approved,
		startupAt:      startupAt,
		startup:        hostio.StartupTiming{ApprovalSent: approvalSent, Accepted: acceptedAt},
		clipboardV2:    approval.ClipboardV2 && approved.Clipboard,
		micAllowed:     approval.Microphone && approved.Mode == sigproto.ModeControl,
		profile:        profile,
		relayProfile:   relayProfile,
		rateBaseline:   initialBitrate,
		lastEstimate:   bandwidthForVideo(initialBitrate),
		sentRate:       -1,
		sentWindow:     time.Now(),
		qualityCeiling: min(profile.MaxBitrate, hostio.DefaultVideoBitrate),
		activeFPS:      profile.FPS,
		displayWait:    displayWait,
	}
	defer s.close()
	s.diag.begin()
	defer func() { s.endDiagnostics(result) }()
	defer cancel()
	if _, err := rand.Read(s.automaticNonce[:]); err != nil {
		return fmt.Errorf("无法创建码率请求标识: %w", err)
	}
	// Recovery must own the signal writer before setupPeer: trickle ICE can
	// emit host candidates while the codec is still being prepared.
	s.recovery.Mobile = approved.Handoff
	s.recovery.Init(ctx, approved.ICERestart && !config.LoopbackOnly && !display, writeSignal)
	defer rtc.BeginWirelessMedia()()
	if err := s.setupPeer(receiver, writeSignal, nextSignal); err != nil {
		return err
	}
	defer rtc.ReportPath(ctx, approved, s.activePeer.Load, writeSignal)()
	return s.loop()
}

func (s *hostSession) setupPeer(receiver *filetransfer.Receiver, writeSignal func(sigproto.Message) error, nextSignal func(string, time.Duration) (sigproto.Message, error)) error {
	bitrateReports := make(chan int, 1)
	senderProfile := s.profile
	if s.approved.RelayOnly {
		senderProfile = s.relayProfile
	}
	pc, err := newSender(s.config.IncludeLoopback, s.config.LoopbackOnly, s.approved, senderProfile, bitrateReports)
	if err != nil {
		return err
	}
	s.pc = pc
	s.bitrateReports = bitrateReports
	s.activePeer.Store(pc)
	video, videoSender, err := addTrack(pc, videoCapability(hostio.CodecH264), "desktop")
	if err != nil {
		return err
	}
	s.video = video
	go readVideoFeedback(s.ctx, videoSender, s.events, pc, &s.activePeer)
	if s.config.PrepareVideo {
		s.videoTracks = map[string]*webrtc.TrackLocalStaticSample{hostio.CodecH264: video}
		for _, codec := range []string{hostio.CodecH265, hostio.CodecAV1, hostio.CodecHEVC444, hostio.CodecHEVCHDR} {
			if !slices.Contains(s.config.Codecs, codec) {
				continue
			}
			if s.approved.Mode == sigproto.ModeDisplay && hostio.IsHEVCColor(codec) {
				continue
			}
			track, sender, e := addTrack(pc, videoCapability(codec), "desktop-"+codec)
			if e != nil {
				return e
			}
			s.videoTracks[codec] = track
			go readVideoFeedback(s.ctx, sender, s.events, pc, &s.activePeer)
		}
	}
	if err := s.prepareMultiScreen(); err != nil {
		return err
	}
	if err := s.prepareWindowRemote(); err != nil {
		return err
	}
	if s.approved.Audio {
		var sender *webrtc.RTPSender
		s.audio, sender, err = addTrack(pc, webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2}, "sound")
		if err != nil {
			return err
		}
		go func() {
			for {
				if _, _, e := sender.ReadRTCP(); e != nil {
					return
				}
			}
		}()
	}
	if receiver != nil {
		s.files = &sessionFiles{receiver: receiver, active: pc}
	}
	s.inputState.required.Store("")
	s.notice = newControlEvents()
	controls, err := createHostControls(pc, s.approved, s.events, &s.inputState, &s.activePeer, s.files, s.notice)
	if err != nil {
		return err
	}
	s.controls = controls
	if s.clipboardV2 {
		s.richClipboard, err = s.bindClipboard(pc)
		if err != nil {
			return err
		}
	}
	if s.micAllowed {
		s.microphone, err = bindMicrophone(pc, s.events)
		if err != nil {
			return err
		}
	}
	s.quality, s.display, s.launch, s.clipboard = controls.quality, controls.display, controls.launch, controls.clipboard
	if err := s.addColorChannel(); err != nil {
		return err
	}
	s.states = make(chan peerState, 8)
	watchPeer(s.ctx, pc, s.states)
	offer, err := pc.CreateOffer(nil)
	if err != nil {
		return err
	}
	gatherStart := time.Now()
	var firstRelay atomic.Int64
	firstRelay.Store(-1)
	observe := func(c *webrtc.ICECandidate) {
		if c != nil && c.Typ == webrtc.ICECandidateTypeRelay {
			firstRelay.CompareAndSwap(-1, time.Since(gatherStart).Milliseconds())
		}
	}
	if s.approved.Trickle {
		s.recovery.Initial.Arm(pc, observe)
	} else {
		pc.OnICECandidate(observe)
	}
	if err = s.recovery.Initial.Local(s.ctx, pc, offer); err != nil {
		return err
	}
	gatherMs := time.Since(gatherStart).Milliseconds()
	offerSDP := pc.LocalDescription().SDP
	if s.config.MultiScreen && s.multiScreen.tracks[0] != nil {
		offerSDP = hostio.AdvertiseMultiScreen(offerSDP)
	}
	if s.config.WindowRemote && s.windowRemote.tracks[0] != nil {
		offerSDP = hostio.AdvertiseWindowRemote(offerSDP)
	}
	offerMessage := sigproto.Message{Kind: "offer", SDP: offerSDP, GatherMs: &gatherMs}
	if ms := firstRelay.Load(); ms >= 0 {
		offerMessage.RelayMs = &ms
	}
	if err = writeSignal(offerMessage); err != nil {
		return err
	}
	s.startup.OfferSent = time.Since(s.startupAt).Milliseconds()
	answer, err := nextSignal("answer", 25*time.Second)
	if err != nil {
		return err
	}
	s.startup.AnswerReceived = time.Since(s.startupAt).Milliseconds()
	if s.config.LoopbackOnly && !hostio.LoopbackRouteSDP(answer.SDP) {
		return fmt.Errorf("本地连接仅允许回环候选")
	}
	remote := webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: answer.SDP}
	// Legacy single-sender fallback must replace its track before applying the
	// answer. Dedicated senders can start ICE during codec preparation.
	if s.videoCodec, err = s.selectVideoCodec(&remote); err != nil {
		return err
	}
	if s.videoTracks != nil {
		s.video = s.videoTracks[s.videoCodec]
	} else if s.videoCodec != hostio.CodecH264 {
		track, e := webrtc.NewTrackLocalStaticSample(videoCapability(s.videoCodec), "desktop", "open-remote")
		if e != nil {
			return e
		}
		if e = videoSender.ReplaceTrack(track); e != nil {
			return e
		}
		s.video = track
	}
	if err = s.selectMultiScreenCodec(answer.SDP); err != nil {
		return err
	}
	if err = s.selectWindowCodec(answer.SDP); err != nil {
		return err
	}
	if pc.RemoteDescription() == nil {
		if err = pc.SetRemoteDescription(remote); err != nil {
			return err
		}
	}
	if err = s.connectMultiScreen(answer.SDP); err != nil {
		return err
	}
	if err = s.connectWindowRemote(answer.SDP); err != nil {
		return err
	}
	if hostio.AdvertisedFEC(answer.SDP) == hostio.FECXOR1 {
		if entry, ok := senderFECs.Load(pc); ok {
			ordered, retries := false, uint16(0)
			if dc, e := pc.CreateDataChannel(hostio.FECChannel, &webrtc.DataChannelInit{Ordered: &ordered, MaxRetransmits: &retries}); e == nil {
				entry.(*fecSender).setChannel(dc)
			}
		}
	}
	s.connectTimeout = time.NewTimer(22 * time.Second)
	s.diagnosticsTick = time.NewTicker(time.Second)
	// A bandwidth callback only occurs when the estimate changes. Revisit the
	// latest estimate after throttling even if GCC is
	// stable and therefore emits no further callback.
	s.bitrateTick = time.NewTicker(250 * time.Millisecond)
	return nil
}

func (s *hostSession) handlePeerState(state peerState) (bool, error) {
	if state.peer != s.pc {
		return false, nil
	}
	switch state.state {
	case webrtc.PeerConnectionStateConnected:
		if s.recovery.Timeout != nil && s.pc.ConnectionState() == webrtc.PeerConnectionStateConnected {
			s.recovery.Connected()
			s.diag.change = "ice_restart"
			if pacer := boundedSender(s.pc); pacer != nil {
				pacer.pausePadding(false)
			}
			s.pathPeer = nil // ICE may keep both the PeerConnection and route kind.
			s.updatePath()
			s.sampleDiagnostics(false)
			s.events.recoveryFence(&s.inputState, false)
			s.events.send(Event{Kind: "recovered", Route: route(s.pc)})
			if !s.windowRemote.mainPaused {
				s.events.send(Event{Kind: "keyframe"})
			}
			s.requestAllWindowKeyframes()
		}
		if !s.connected {
			s.connected = true
			s.sampleDiagnostics(false)
			s.startup.PeerConnected = time.Since(s.startupAt).Milliseconds()
			s.reportStartup()
			s.connectTimeout.Stop()
			s.updatePath()
			selectedRoute := route(s.pc)
			if selectedRoute == "relay" {
				s.rateBaseline = s.relayProfile.InitialBitrate
			}
			s.lastEstimate, s.estimateReceived = min(gcc.PathStart, s.qualityCeiling), true
			s.lastChange = time.Now()
			event := s.videoEvent("connected", s.videoCodec)
			event.Route = selectedRoute
			s.events.send(event)
			if s.config.PrepareVideo {
				s.events.send(Event{Kind: "keyframe"})
			}
			if picture := s.takePreparedPicture(time.Now()); picture != nil {
				if err := s.handleMediaFrame(*picture); err != nil {
					return true, err
				}
				// Intervening predicted frames may have been discarded before
				// connection. Resume only on the fresh keyframe requested above.
				s.videoNeedsKeyframe = true
			}
		}
	case webrtc.PeerConnectionStateDisconnected:
		s.pathPeer = nil // the next selected pair starts a fresh evidence window
		if s.approved.Mode == sigproto.ModeDisplay {
			return true, fmt.Errorf("无线副屏网络连接中断")
		}
		err := s.recoverPath()
		return err != nil, err
	case webrtc.PeerConnectionStateClosed:
		return true, nil
	case webrtc.PeerConnectionStateFailed:
		if s.approved.Mode == sigproto.ModeDisplay {
			return true, fmt.Errorf("无线副屏网络连接中断")
		}
		err := s.recoverPath()
		return err != nil, err
	}
	return false, nil
}

func (s *hostSession) recoverPath() error {
	if !s.connected || s.recovery.Timeout != nil {
		return nil
	}
	if s.approved.Handoff {
		s.fenceHandoff()
		return s.recovery.Request()
	}
	if !s.recovery.Begin() {
		return nil
	}
	s.fenceHandoff()
	return s.recovery.Offer(s.ctx, s.pc)
}

func (s *hostSession) fenceHandoff() {
	if pacer := boundedSender(s.pc); pacer != nil {
		pacer.pausePadding(true)
	}
	s.events.recoveryFence(&s.inputState, true)
	s.events.send(Event{Kind: "recovering"})
	if s.microphone != nil {
		s.microphone.stop()
	}
}

func (s *hostSession) loop() error {
	for {
		select {
		case <-s.heartbeat:
			s.events.send(Event{Kind: "heartbeat"})
		case state := <-s.states:
			if done, err := s.handlePeerState(state); done {
				return err
			}
		case frame := <-s.frames:
			if s.config.Resident && frame.Kind == hostio.Command && isHostCommand(frame.Data, "end-session") {
				end := parseHostEnd(frame.Data)
				if end == "" {
					s.diag.reason = "local_close"
				}
				return end
			}
			if !s.connected {
				continue
			}
			if frame.Kind == hostio.ClipboardRich {
				if clip, ok := hostio.ParseRichClipboard(frame.Data, true); ok {
					s.richClipboard.Submit(s.ctx, clip, nil)
				}
				continue
			}
			if frame.Kind == hostio.WindowControl {
				s.handleWindowWorkerCommand(frame.Data)
				continue
			}
			if frame.Kind == hostio.Command {
				if err := s.dispatchWorkerCommand(frame.Data); err != nil {
					return err
				}
				continue
			}
			if err := s.handleMediaFrame(frame); err != nil {
				return err
			}
		case openedPeer := <-s.notice.qualityOpened:
			s.handleQualityOpened(openedPeer)
		case openedPeer := <-s.notice.displayOpened:
			s.handleDisplayOpened(openedPeer)
		case incoming := <-s.notice.displayRequests:
			s.handleDisplayRequest(incoming)
		case <-s.displayTimeout:
			s.handleDisplayTimeout()
		case <-s.colorWake:
			if err := s.tickColor(); err != nil {
				return err
			}
		case <-s.colorClosed:
			if err := s.tickColor(); err != nil {
				return err
			}
		case <-s.videoTimeout:
			if err := s.handleVideoTimeout(); err != nil {
				return err
			}
		case incoming := <-s.notice.qualityRequests:
			s.handleQualityRequest(incoming)
		case incoming := <-s.notice.unlockRequests:
			s.handleUnlockRequest(incoming)
		case incoming := <-s.notice.launchRequests:
			s.handleLaunchRequest(incoming)
		case bitrate := <-s.bitrateReports:
			s.handleBitrateReport(bitrate)
		case <-s.bitrateTick.C:
			s.handleBitrateTick()
			s.tickMultiScreen(time.Now())
			s.tickWindowRemote(time.Now())
		case <-s.multiScreenOpen:
			s.publishMultiScreen("")
		case enabled := <-s.multiScreen.requests:
			s.setMultiScreen(enabled)
		case <-s.multiScreen.closed:
			s.stopMultiScreen("")
		case <-s.windowRemote.open:
			s.publishWindowState("")
		case req := <-s.windowRemote.requests:
			s.handleWindowRequest(req)
		case <-s.windowRemote.closed:
			s.stopAllWindows("")
		case <-s.flowWake:
			s.flowWake = nil
			s.updateCaptureFlow()
		case <-s.diagnosticsTick.C:
			s.sampleDiagnostics(true)
			s.reportStartup()
			s.observeInput()
			s.reportStreamHealth()
		case <-s.recovery.Timeout:
			s.diag.reason = "timeout"
			return rtc.ErrRecovery
		case <-s.recovery.Network:
			if err := s.recoverPath(); err != nil {
				return err
			}
		case <-s.recovery.Retry:
			if err := s.recovery.Offer(s.ctx, s.pc); err != nil {
				return err
			}
		case candidate := <-s.recovery.Initial.Out():
			if err := s.recovery.SendCandidate(candidate); err != nil {
				return err
			}
		case msg := <-s.messages:
			if msg.Kind == "candidate" && s.approved.Trickle {
				if err := s.recovery.AddCandidate(s.pc, msg); err != nil {
					return err
				}
				continue
			}
			if s.recovery.Enabled {
				if s.approved.Handoff && msg.Kind == "restart-offer" {
					if s.recovery.Timeout == nil {
						s.fenceHandoff()
					}
					if err := s.recovery.Answer(s.ctx, s.pc, msg); err != nil {
						return err
					}
					continue
				}
				switch msg.Kind {
				case "restart-request":
					if err := s.recoverPath(); err != nil {
						return err
					}
					continue
				case "restart-answer":
					if err := s.recovery.ApplyAnswer(s.pc, msg); err != nil {
						return err
					}
					continue
				}
			}
			return nil
		case <-s.signalFail:
			s.diag.reason = "signal_lost"
			return nil
		case <-s.localFail:
			s.diag.reason = "worker_exit"
			return nil
		case <-s.ctx.Done():
			s.diag.reason = "cancelled"
			return nil
		case <-s.connectTimeout.C:
			s.diag.reason = "timeout"
			return fmt.Errorf("未找到可用的直连或中继路径")
		}
	}
}

// dispatchWorkerCommand peeks the JSON "kind" once and routes each native
// worker command directly to its handler instead of trial-unmarshaling through
// every subsystem on every frame-stats / cursor message.
func (s *hostSession) dispatchWorkerCommand(data []byte) error {
	var envelope struct {
		Kind string `json:"kind"`
	}
	if json.Unmarshal(data, &envelope) != nil {
		return nil
	}
	switch envelope.Kind {
	case "cursor-state":
		s.controls.forwardCursor(data)
		return nil
	case "microphone-ready", "microphone-setup", "microphone-error":
		if s.microphone != nil {
			s.microphone.result(data)
		}
		return nil
	case "color-lost", "codec-prepared", "codec-prepare-failed":
		_, err := s.handleCodecCommand(data)
		return err
	case "launch-result":
		s.handleLaunchCommand(data)
		return nil
	case "unlock-result":
		if s.controls.unlock != nil {
			s.handleUnlockReply(data)
		}
		return nil
	case "multiscreen-worker":
		s.handleMultiScreenWorker(data)
		return nil
	case "window-list", "window-icons", "window-worker":
		s.handleWindowWorkerCommand(data)
		return nil
	case "display-list", "display-applied", "display-rejected":
		return s.handleDisplayCommand(data)
	case hostio.AWDLRisk, hostio.SecondDisplayViewOnly, "native-input-diagnostics", "frame-stats", "quality-ready",
		"capture-state", "session-state", "mode-applied", "mode-error",
		"video-format-applied", "quality-applied":
		return s.handleQualityCommand(data)
	default:
		return nil
	}
}
