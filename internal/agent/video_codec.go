// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"encoding/json"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
)

// Use both the native decoder's advertisement and the accepted RTP codecs.
// Pion advertises codecs independently of the native decoder.
func videoCandidates(answer *webrtc.SessionDescription, config Config) ([]string, error) {
	return candidatesForVideoLine(answer, config, "")
}

func candidatesForVideoLine(answer *webrtc.SessionDescription, config Config, mid string) ([]string, error) {
	sdp, err := answer.Unmarshal()
	if err != nil {
		return nil, err
	}
	accepted := make(map[string]bool)
	for _, media := range sdp.MediaDescriptions {
		if media.MediaName.Media != "video" {
			continue
		}
		if mid != "" {
			mediaID, _ := media.Attribute("mid")
			if mediaID != mid {
				continue
			}
		}
		if media.MediaName.Port.Value == 0 {
			break
		}
		fmtp := make(map[string]string)
		for _, attr := range media.Attributes {
			if pt, params, ok := strings.Cut(attr.Value, " "); attr.Key == "fmtp" && ok {
				fmtp[pt] = params
			}
		}
		for _, mapping := range media.Attributes {
			if mapping.Key != "rtpmap" {
				continue
			}
			fields := strings.Fields(mapping.Value)
			if len(fields) != 2 || !slices.Contains(media.MediaName.Formats, fields[0]) {
				continue
			}
			name, clock, _ := strings.Cut(fields[1], "/")
			codec := strings.ToLower(name)
			if clock != "90000" {
				continue
			}
			if codec == hostio.CodecH265 {
				codec = hostio.HEVCCodecFromFMTP(fmtp[fields[0]])
			}
			if codec != "" && (hostio.IsHEVCColor(codec) || supportsVideoProfile(codec, fmtp[fields[0]])) {
				accepted[codec] = true
			}
		}
		break
	}

	candidates := hostio.CompatibleVideoCodecs(config.Codecs, hostio.AdvertisedCodecs(answer.SDP))
	return slices.DeleteFunc(candidates, func(codec string) bool {
		return !accepted[codec]
	}), nil
}

// These native encoders publish the Main profiles. Omitted profiles use
// the respective RTP defaults (AV1 Main = 0, H.265 Main = 1).
func supportsVideoProfile(codec, fmtp string) bool {
	var key, want string
	switch codec {
	case hostio.CodecAV1:
		key, want = "profile", "0"
	case hostio.CodecH265:
		key, want = "profile-id", "1"
	default:
		return true
	}
	for _, part := range strings.Split(fmtp, ";") {
		name, value, ok := strings.Cut(part, "=")
		if ok && strings.EqualFold(strings.TrimSpace(name), key) && strings.TrimSpace(value) != want {
			return false
		}
	}
	return true
}

func (s *hostSession) selectVideoCodec(answer *webrtc.SessionDescription) (string, error) {
	candidates, err := videoCandidates(answer, s.config)
	if err != nil {
		return "", err
	}
	s.codecPreference = hostio.CodecAuto
	if s.videoTracks != nil {
		for _, codec := range candidates {
			if hostio.IsHEVCColor(codec) {
				continue
			}
			if s.codecTrackAccepted(answer, codec) {
				s.codecOptions = append(s.codecOptions, hostio.VideoCodecOption{
					Codec: codec, Hardware: codec != hostio.CodecH264 || s.config.HardwareH264,
				})
			} else if codec != hostio.CodecAV1 {
				// Older peers may only accept the original video line. Keep
				// startup on that sender if either automatic candidate needs it.
				s.videoTracks, s.codecOptions = nil, nil
				break
			}
		}
	}
	if s.videoTracks != nil && s.approved.Mode != "display" {
		for _, codec := range []string{hostio.CodecHEVC444, hostio.CodecHEVCHDR} {
			if s.codecTrackAccepted(answer, codec) {
				s.codecOptions = append(s.codecOptions, hostio.VideoCodecOption{Codec: codec, Hardware: true})
			}
		}
	}
	if s.videoTracks != nil && s.color != nil {
		advertised := hostio.AdvertisedCodecs(answer.SDP)
		for _, codec := range []string{hostio.CodecRGB, hostio.CodecHDR} {
			if slices.Contains(s.config.Codecs, codec) && slices.Contains(advertised, codec) {
				s.codecOptions = append(s.codecOptions, hostio.VideoCodecOption{Codec: codec})
			}
		}
	}
	// AV1 is available through manual selection. Automatic mode prefers
	// hardware H.265 and uses H.264 for the compatibility fallback.
	candidates = slices.DeleteFunc(candidates, func(codec string) bool { return codec == hostio.CodecAV1 || hostio.IsHEVCColor(codec) })
	if len(candidates) == 0 {
		return "", fmt.Errorf("双方没有兼容的视频编码")
	}
	if !s.config.PrepareVideo {
		return candidates[0], nil
	}

	// Dedicated negotiated senders allow codec fallback without ReplaceTrack.
	// Start ICE while the native encoder opens and supplies its first IDR.
	// The main session loop still waits for successful video preparation.
	if s.videoTracks != nil && s.config.Account && s.approved.Mode != "display" {
		if err := s.pc.SetRemoteDescription(*answer); err != nil {
			return "", err
		}
	}
	var lastError string
	for i, codec := range candidates {
		event := s.videoEvent("prepare-video", codec)
		event.ID = strconv.Itoa(i + 1)
		s.preparedPicture = nil
		s.events.send(event)
		if lastError, err = s.waitVideoPrepared(event.ID, codec); err != nil {
			return "", err
		}
		if lastError == "" {
			return codec, nil
		}
	}
	return "", fmt.Errorf("无法启动兼容的视频编码器：%s", lastError)
}

func (s *hostSession) codecTrackAccepted(answer *webrtc.SessionDescription, codec string) bool {
	track := s.videoTracks[codec]
	if track == nil {
		return false
	}
	for _, line := range s.pc.GetTransceivers() {
		if sender := line.Sender(); sender != nil && sender.Track() == track && line.Mid() != "" {
			candidates, err := candidatesForVideoLine(answer, s.config, line.Mid())
			return err == nil && slices.Contains(candidates, codec)
		}
	}
	return false
}

func (s *hostSession) videoEvent(kind, codec string) Event {
	return Event{Kind: kind, Codec: codec, Mode: s.approved.Mode, Account: s.approved.Account, Audio: s.approved.Audio, Clipboard: s.approved.Clipboard,
		Profile: s.approved.Profile, Width: s.profile.Width, Height: s.profile.Height, FPS: s.profile.FPS, Bitrate: s.rateBaseline}
}

func (s *hostSession) waitVideoPrepared(id, codec string) (failure string, err error) {
	timer := time.NewTimer(7 * time.Second)
	defer timer.Stop()
	ready, havePicture := false, codec == hostio.CodecH264
	for !ready || !havePicture {
		// Leave signaling queued for the main loop until the answer is
		// applied, so early viewer candidates are not consumed and lost.
		var signals <-chan sigproto.Message
		if s.approved.Trickle && s.pc != nil && s.pc.RemoteDescription() != nil {
			signals = s.messages
		}
		select {
		case frame := <-s.frames:
			switch frame.Kind {
			case hostio.Command:
				var reply Event
				if json.Unmarshal(frame.Data, &reply) != nil {
					continue
				}
				if s.config.Resident && reply.Kind == "end-session" {
					return "", parseHostEnd(frame.Data)
				}
				if reply.ID != id || reply.Codec != codec {
					continue
				}
				switch reply.Kind {
				case "video-prepared":
					ready = true
				case "video-prepare-failed":
					if reply.Error == "" {
						reply.Error = codec
					}
					return reply.Error, nil
				}
			case hostio.Video, hostio.VideoAV1:
				if matchingVideoKeyframe(codec, frame) {
					havePicture = true
					// The very first encoder attempt belongs to this approved
					// session. Never reuse pictures from a failed codec attempt.
					if id == "1" && codec == hostio.CodecH265 && s.config.Account &&
						s.approved.Mode != "display" && s.videoTracks != nil {
						s.preparedPicture = &frame
					}
				}
			}
		case candidate := <-s.recovery.Initial.Out():
			if err := s.recovery.SendCandidate(candidate); err != nil {
				return "", err
			}
		case msg, ok := <-signals:
			if !ok {
				return "", fmt.Errorf("连接请求已离开")
			}
			if msg.Kind == "candidate" {
				if err := s.recovery.AddCandidate(s.pc, msg); err != nil {
					return "", err
				}
				continue
			}
			if msg.Kind == "end" {
				return "", fmt.Errorf("连接请求已离开")
			}
		case <-timer.C:
			return codec + " 启动超时", nil
		case err := <-s.localFail:
			return "", err
		case <-s.signalFail:
			return "", fmt.Errorf("连接请求已离开")
		case <-s.ctx.Done():
			return "", s.ctx.Err()
		}
	}
	return "", nil
}

// Start RTP on a matching random access point. A previous capture attempt
// can have frames queued in an older desktop helper's pipe.
func matchingVideoKeyframe(codec string, frame hostio.Frame) bool {
	if hostio.IsHEVCColor(codec) {
		return frame.Kind == hostio.Video && hostio.IsHEVC(frame.Data) &&
			hostio.ContainsIDR(frame.Data) && hostio.MatchesHEVCColor(frame.Data, codec)
	}
	if hostio.IsColorCodec(codec) {
		if frame.Kind != hostio.VideoColor {
			return false
		}
		format, _, ok := hostio.ParseColorPixels(frame.Data)
		return ok && format.Codec == codec
	}
	if codec == hostio.CodecAV1 {
		_, sequence := hostio.AV1Format(frame.Data)
		return frame.Kind == hostio.VideoAV1 && sequence && hostio.AV1Picture(frame.Data)
	}
	return frame.Kind == hostio.Video && (codec == hostio.CodecH265) == hostio.IsHEVC(frame.Data) &&
		hostio.ContainsIDR(frame.Data)
}

// Consume the approved session's first independently decodable picture once.
// For a slow connection, wait for a new keyframe instead of showing stale video.
func (s *hostSession) takePreparedPicture(now time.Time) *hostio.Frame {
	// strategy: H1
	frame := s.preparedPicture
	s.preparedPicture = nil
	if frame == nil || !s.connected || s.videoStarted || s.videoCodec != hostio.CodecH265 ||
		now.Before(frame.At) || now.Sub(frame.At) > 200*time.Millisecond {
		return nil
	}
	return frame
}
