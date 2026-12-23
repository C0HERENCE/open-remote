// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Incoming remote host session for Windows: spawns `open-remote agent -account`,
// handles user approval, screen capture (local or SYSTEM desk helper), virtual
// displays, system audio, privacy/lock controls, input replay, and clipboard.
#ifndef OPENREMOTE_NATIVE_REMOTE_HOST_SESSION_H_
#define OPENREMOTE_NATIVE_REMOTE_HOST_SESSION_H_

#include <atomic>
#include <chrono>
#include <cstdint>
#include <functional>
#include <future>
#include <memory>
#include <map>
#include <optional>
#include <string>
#include <utility>

#include "remote_channel_internal.h"
#include "remote_media.h"

namespace openremote_native {

class DeskLink;
class MultiScreenCapture;
class WindowCaptureManager;
class HostCapture;
class HostSessionControls;
class InputLane;
class RemoteAudioPlayer;
class SystemAudioCapture;

// One native session per request. Only the agent and ordered pipe survive
// a successful drain. Platform thread except for readers and capture.
class HostSession : public std::enable_shared_from_this<HostSession> {
 public:
  // [privacy], [lock_on_end]: this PC's defaults for each session.
  HostSession(channel_internal::EventSink sink, bool privacy, bool lock_on_end);
  ~HostSession();

  bool Start(const std::string& server, const std::string& token, const std::string& device, const std::string& name, const flutter::EncodableMap* second_display = nullptr);
  // The user's answer to the pending request: "control", "view" or "deny".
  std::string Answer(const flutter::EncodableMap& args);
  bool SetSecondDisplayViewOnly(bool enabled);
  void Stop(bool exiting = false);
  void EndSession(const std::string& request_id);
  std::function<void(std::shared_ptr<HostSession>)> replace;

 private:
  void StartReader();
  void CheckAgent(bool gpu_high);
  const std::string request_id_ = channel_internal::NewId();
  bool recycling_ = false;
  bool terminating_ = false;
  bool output_parked_ = false;
  unsigned high_samples_ = 0;
  std::chrono::steady_clock::time_point last_progress_ = std::chrono::steady_clock::now();
  static void ReadLoop(std::weak_ptr<HostSession> weak, HANDLE output, std::shared_ptr<InputLane> lane,
                       std::shared_ptr<WindowCaptureManager> window_capture);

  void Receive(const flutter::EncodableMap& event);
  void SendApproval(const std::string& mode);
  void ReceiveMicrophone(const std::string& kind, const flutter::EncodableMap& event);
  void StartMicrophone(uint32_t epoch, bool install_driver);
  void ReportMicrophone(uint32_t epoch, const char* error);
  void StopMicrophone();
  void PrepareCapture(const flutter::EncodableMap& event);
  void StartPreparedCapture();
  void CreateExtension();
  void PrepareCodec(const flutter::EncodableMap& event);
  void StartCodecChange();
  void ActivateCapture(const flutter::EncodableMap& event);
  void StartControls();
  void StartCursorStream();
  void StopCursorStream();
  void SendCursorState();
  void Capture(std::function<void(int, int)> started, std::function<void(std::string)> failed);
  void StopCapture(int delay_ms, std::function<void()> next);
  flutter::EncodableMap FormatState(const char* kind, int width, int height) const;
  flutter::EncodableMap ModeState() const;
  void CompleteDisplayChange(const std::string& id, const std::wstring& added, const std::string& problem,
                             int width, int height, bool switch_keyframe, const std::function<void(bool)>& done);
  void SwitchVirtualDisplay(bool on, std::function<void(bool)> done);
  void AnnounceDisplays();
  bool RestorePrimary(const std::wstring& excluded = {});
  void ChangeDisplay(const std::string& operation, const flutter::EncodableMap& event,
                     std::function<void(bool)> done = {});
  void ChangeFormat(const flutter::EncodableMap& event, bool allow_cadence = true);
  void ChangeMode(const flutter::EncodableMap& event);
  void Clipboard(const flutter::EncodableMap& message);
  void Emit(flutter::EncodableMap event);
  void Finish(const std::string& error);

  channel_internal::EventSink sink_;
  bool privacy_default_ = false;
  bool lock_default_ = false;
  std::unique_ptr<HostSessionControls> controls_;
  std::unique_ptr<SystemAudioCapture> audio_;
  std::unique_ptr<RemoteAudioPlayer> microphone_;
  uint32_t microphone_epoch_ = 0;
  bool microphone_allowed_ = false;
  std::shared_ptr<DeskLink> desk_;
  std::unique_ptr<MultiScreenCapture> multiscreen_;
  std::shared_ptr<WindowCaptureManager> window_capture_;
  bool desk_checked_ = false;
  bool multiscreen_enabled_ = false;
  bool virtual_on_ = false;
  bool show_managed_screens_ = false;
  bool cleaning_displays_ = false;
  bool managed_displays_ = false;
  bool changing_display_ = false;
  std::string reported_displays_;
  bool desk_tried_ = false;
  bool opening_desk_ = false;
  bool stopping_for_codec_ = false;
  flutter::EncodableMap prepare_event_;
  flutter::EncodableMap codec_change_event_;
  channel_internal::Process process_;
  std::shared_ptr<channel_internal::PipeWriter> writer_;
  std::shared_ptr<HostCapture> streamer_;
  std::shared_future<void> capture_stop_;
  std::shared_ptr<InputLane> lane_;
  CaptureFormat format_;
  flutter::EncodableMap second_display_;
  // Protected by virtual_topology, including while provisioning off-thread.
  std::wstring second_display_device_;
  bool second_display_provisioned_ = false;
  int bitrate_ = 2000000;
  bool video_paused_ = false;
  std::pair<int, int> size_{0, 0};
  bool control_granted_ = false;
  std::string mode_ = "view";
  std::atomic<bool> launch_authorized_{false};
  bool remote_cursor_ = true;
  bool cursor_overlay_active_ = false;
  UINT_PTR cursor_timer_ = 0;
  HCURSOR cursor_shape_ = nullptr;
  std::string cursor_png_;
  POINT cursor_hotspot_{};
  SIZE cursor_size_{};
  std::string last_cursor_state_;
  std::chrono::steady_clock::time_point last_cursor_sent_{};
  bool clipboard_allowed_ = false;
  bool awaiting_ = false;
  std::optional<std::wstring> original_primary_;
  std::atomic<bool> closed_{false};
  bool ended_ = false;
  bool reader_done_ = false;
  int generation_ = 0;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_HOST_SESSION_H_
