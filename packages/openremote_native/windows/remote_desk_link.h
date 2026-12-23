// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Host capture abstractions for Windows: local in-process ScreenStreamer
// (LocalCapture) or the SYSTEM desktop helper over a named pipe (DeskLink /
// DeskCapture).
#ifndef OPENREMOTE_NATIVE_REMOTE_DESK_LINK_H_
#define OPENREMOTE_NATIVE_REMOTE_DESK_LINK_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <flutter/encodable_value.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "remote_media.h"

namespace openremote_native {

// What captures and encodes the screen for a host session: this process
// (LocalCapture) or the SYSTEM desktop helper (DeskCapture).
class HostCapture {
 public:
  virtual ~HostCapture() = default;
  using Switched = std::function<void(bool, int, int)>;
  virtual bool SwitchDisplay(const std::wstring&, Switched) { return false; }
  virtual void ResumeVideo() {}
  virtual void Stop() = 0;
  virtual void RequestKeyframe() = 0;
  virtual void SetVideoPaused(bool paused) = 0;
  virtual bool SupportsCaptureFlow() const { return true; }
  using BitrateApplied = ScreenStreamer::BitrateApplied;
  virtual bool SupportsVideoCadence() const { return false; }
  virtual void SetVideoCadence(int, BitrateApplied complete) { complete(false); }
  virtual void SetBitrate(int bitrate, BitrateApplied complete = {}) = 0;
  virtual int MaxBitrate() const { return kMaxVideoBitrate; }
  virtual void SetShowsCursor(bool show) = 0;
  virtual std::string encoder_name() const = 0;
  virtual std::string capture_name() const = 0;
  virtual EncoderTelemetry encoder_telemetry() const { return {}; }
};

class LocalCapture : public HostCapture {
 public:
  explicit LocalCapture(std::shared_ptr<ScreenStreamer> streamer) : streamer_(std::move(streamer)) {}
  void Stop() override { streamer_->Stop(); }
  void RequestKeyframe() override { streamer_->RequestKeyframe(); }
  void SetVideoPaused(bool paused) override { streamer_->SetVideoPaused(paused); }
  bool SupportsVideoCadence() const override { return streamer_->SupportsVideoCadence(); }
  void SetVideoCadence(int fps, BitrateApplied complete) override { complete(streamer_->SetVideoCadence(fps)); }
  void SetBitrate(int bitrate, BitrateApplied complete) override {
    streamer_->SetBitrate(bitrate, std::move(complete));
  }
  void SetShowsCursor(bool show) override { streamer_->SetShowsCursor(show); }
  std::string encoder_name() const override { return streamer_->encoder_name(); }
  std::string capture_name() const override { return streamer_->capture_name(); }
  EncoderTelemetry encoder_telemetry() const override { return streamer_->encoder_telemetry(); }
  ScreenStreamer& streamer() { return *streamer_; }

 private:
  std::shared_ptr<ScreenStreamer> streamer_;
};

// The pipe to the desktop helper, which the OpenRemote service starts as SYSTEM in
// this console session (see openremote_desk.cpp, internal/winsvc). Null from
// Open when the service is not installed or refuses.
class DeskLink {
 public:
  using Handler = std::function<void(const flutter::EncodableMap&)>;
  using Video = std::function<bool(uint8_t, const uint8_t*, size_t)>;

  static std::shared_ptr<DeskLink> Open(Video video, bool control, std::chrono::milliseconds hello_wait);
  bool Control() const { return control_; }
  ~DeskLink();

  bool Send(const flutter::EncodableMap& command);
  void SetHandler(Handler handler);
  void SetDesktopHandler(std::function<void(const std::string&)> handler);
  bool Unlock(const flutter::EncodableMap& request, Handler reply);
  bool SupportsDisplayTarget() const { return supports_display_target_; }
  bool SupportsDisplaySwitch() const { return supports_display_switch_; }
  bool SupportsColor() const { return supports_color_; }
  bool SupportsMultiScreen() const { return supports_multiscreen_; }
  bool SupportsWindowTarget() const { return supports_window_target_; }
  bool IsOpen() const { return !closed_; }
  bool SupportsCaptureDrain() const { return supports_capture_drain_; }
  bool DrainCaptures();
  bool SupportsAv1() const { return supports_av1_; }
  bool SupportsBitrateConfirmation() const { return supports_bitrate_confirmation_; }
  void SetVideoEnabled(bool enabled);
  void HoldSwitchKeyframe();
  // The helper exits when the pipe closes.
  void Close();

 private:
  DeskLink(HANDLE pipe, Video video, DWORD helper, bool control)
      : pipe_(pipe), video_(std::move(video)), helper_(helper), control_(control) {}
  static void Read(std::weak_ptr<DeskLink> weak, HANDLE pipe);

  HANDLE pipe_;
  Video video_;
  const DWORD helper_;
  const bool control_;
  std::mutex write_;
  std::atomic<bool> closed_{false};
  std::atomic<bool> supports_color_{false};
  std::atomic<bool> supports_capture_drain_{false};
  std::mutex drain_mutex_;
  std::condition_variable drain_ready_;
  int drain_request_ = 0;
  int drain_reply_ = 0;
  std::atomic<bool> supports_multiscreen_{false};
  std::atomic<bool> supports_window_target_{false};
  std::atomic<bool> supports_av1_{false};
  std::atomic<bool> supports_bitrate_confirmation_{false};
  std::atomic<bool> supports_display_target_{false};
  std::atomic<bool> supports_display_switch_{false};
  std::mutex video_mutex_;
  bool video_enabled_ = false;
  bool hold_switch_keyframe_ = false;
  uint8_t switch_video_kind_ = 0;
  std::vector<uint8_t> switch_keyframe_;
  std::mutex handshake_mutex_;
  std::condition_variable handshake_;
  bool hello_received_ = false;
  std::atomic<bool> supports_unlock_{false};
  std::mutex handler_mutex_;
  Handler handler_;
  std::function<void(const std::string&)> desktop_handler_;
  Handler unlock_reply_;
  std::thread reader_;
};

class DeskCapture : public HostCapture {
 public:
  // [started], [failed], [stats] and [pipeline_changed] run on the link's reader thread.
  DeskCapture(std::shared_ptr<DeskLink> link, const CaptureFormat& format, bool cursor, int capture_id,
              std::function<void(int, int)> started, std::function<void(std::string)> failed,
              std::function<void(std::optional<double>, double, const char*, std::optional<double>)> stats,
              std::function<void(std::string, std::string)> pipeline_changed = {});
  bool SwitchDisplay(const std::wstring& display, Switched complete) override;
  void ResumeVideo() override { link_->SetVideoEnabled(true); }
  void Stop() override;
  void RequestKeyframe() override;
  void SetVideoPaused(bool paused) override;
  bool SupportsCaptureFlow() const override;
  bool SupportsVideoCadence() const override;
  void SetVideoCadence(int fps, BitrateApplied complete) override;
  void SetBitrate(int bitrate, BitrateApplied complete) override;
  int MaxBitrate() const override;
  void SetShowsCursor(bool show) override;
  std::string encoder_name() const override;
  std::string capture_name() const override;
  EncoderTelemetry encoder_telemetry() const override;

 private:
  struct Names {
    std::mutex mutex;
    std::string encoder, capture;
    EncoderTelemetry telemetry;
    bool video_cadence = false;
    bool capture_flow = false;
    std::string switch_target;
    Switched switch_complete;
    int bitrate_request = 0;
    BitrateApplied bitrate_complete;
    BitrateApplied cadence_complete;
    int cadence_request = 0;
  };
  std::shared_ptr<DeskLink> link_;
  std::shared_ptr<Names> names_;
  const int capture_id_;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_DESK_LINK_H_
