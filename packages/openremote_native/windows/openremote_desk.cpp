// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// OpenRemoteDesktopHelper.exe captures the screen and replays input for a remote
// session as SYSTEM in the console session, so the lock screen, the sign-in
// screen and UAC prompts (all on the Winlogon desktop) can be seen and
// controlled. Started by the OpenRemote service (`open-remote service`) for the
// app's host session, which it serves over a named pipe:
//
//   OpenRemoteDesktopHelper.exe --protected-v2 <service pipe> <view|control> <service PID>
//
// Pipe frames are the helper protocol's (1 byte kind, 4 bytes big-endian
// size): video (1) from here; commands (3) both ways, as JSON objects:
//   in:  start {limitWidth, limitHeight, fps, bitrate, hevc, cursor}, stop,
//        keyframe, bitrate {bitrate}, cursor {show}, input {input}, release, switch-display {display}
//   out: started {width, height, encoder, capture}, failed {error},
//        pipeline-changed {captureId, encoder, capture},
//        stats {captureMs, encodeMs}, desktop {name}, display-switched,
//        display-switch-fallback
// Exits when the pipe closes.
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <objbase.h>
#include <share.h>

#include <cstdio>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <cwchar>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

#include "remote_input.h"
#include "remote_json.h"
#include "remote_media.h"
#include "remote_multiscreen_capture.h"
#include "remote_desk_policy.h"
#include "remote_pipe.h"
#include "remote_unlock.h"

using flutter::EncodableMap;
using flutter::EncodableValue;
using namespace openremote_native;

namespace {

constexpr uint8_t kVideo = 1;
constexpr uint8_t kVideoAV1 = 5;
constexpr uint8_t kCommand = 3;
constexpr size_t kMaxFrame = 4 << 20;

class Pipe {
 public:
  explicit Pipe(HANDLE handle) : handle_(handle) {}

  bool Read(uint8_t* kind, std::string* body) {
    uint8_t header[5];
    if (!ReadAll(header, 5)) return false;
    const size_t size = (size_t{header[1]} << 24) | (size_t{header[2]} << 16) | (size_t{header[3]} << 8) | header[4];
    if (size == 0 || size > kMaxFrame) return false;
    body->resize(size);
    *kind = header[0];
    return ReadAll(reinterpret_cast<uint8_t*>(body->data()), size);
  }

  bool Write(uint8_t kind, const uint8_t* data, size_t size) {
    uint8_t header[5] = {kind, static_cast<uint8_t>(size >> 24), static_cast<uint8_t>(size >> 16),
                         static_cast<uint8_t>(size >> 8), static_cast<uint8_t>(size)};
    std::lock_guard<std::mutex> lock(write_);
    return WriteAll(header, 5) && WriteAll(data, size);
  }

  void Json(const EncodableMap& value) {
    const std::string text = json::Stringify(EncodableValue(value));
    Write(kCommand, reinterpret_cast<const uint8_t*>(text.data()), text.size());
  }

 private:
  bool ReadAll(uint8_t* data, size_t size) { return PipeRead(handle_, data, size); }
  bool WriteAll(const uint8_t* data, size_t size) { return PipeWrite(handle_, data, size); }

  HANDLE handle_;
  std::mutex write_;
};

EncodableValue V(const char* s) { return EncodableValue(s); }

// %ProgramData%\OpenRemote\debug present: diagnosis lines (and the capture's
// per-second statistics) in %TEMP%\openremote_remote.log (C:\Windows\Temp for
// SYSTEM).
void DeskLog(const std::string& line) {
  wchar_t flag[4] = {};
  if (::GetEnvironmentVariableW(L"OPENREMOTE_REMOTE_LOG", flag, 4) == 0) return;
  wchar_t dir[MAX_PATH] = {};
  ::GetTempPathW(MAX_PATH, dir);
  if (FILE* log = _wfsopen((std::wstring(dir) + L"openremote_remote.log").c_str(), L"a", _SH_DENYNO)) {
    SYSTEMTIME st{};
    ::GetLocalTime(&st);
    std::fprintf(log, "%02u:%02u:%02u.%03u [desk] %s\n", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds,
                 line.c_str());
    std::fclose(log);
  }
}

// Input on its own thread, which follows the input desktop (SendInput only
// reaches the desktop the calling thread is on).
class InputThread {
 public:
  explicit InputThread(std::shared_ptr<Pipe> pipe) : pipe_(std::move(pipe)), thread_([this] { Run(); }) {}
  ~InputThread() { Stop(); }
  void Stop() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      stop_ = true;
    }
    ready_.notify_one();
    if (thread_.joinable()) thread_.join();
  }
  void Post(EncodableMap input, bool unlock = false) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (unlock) {
        if (unlock_queued_) return;
        unlock_queued_ = true;
      } else if (unlock_queued_ && json::Str(input, "kind") != "display-target") {
        return;
      }
      if (queue_.size() > 512) queue_.pop_front();
      queue_.emplace_back(std::move(input), unlock);
    }
    ready_.notify_one();
  }

 private:
  void Run() {
    ::SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    // UI Automation is used on this non-window thread.
    const auto initialized = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    struct Apartment {
      HRESULT result;
      ~Apartment() { if (SUCCEEDED(result)) ::CoUninitialize(); }
    } apartment{initialized};
    RemoteInput input;
    std::wstring display;
    while (true) {
      EncodableMap next;
      bool unlock = false;
      {
        std::unique_lock<std::mutex> lock(mutex_);
        ready_.wait(lock, [this] { return stop_ || !queue_.empty(); });
        if (stop_) return;
        next = std::move(queue_.front().first);
        unlock = queue_.front().second;
        queue_.pop_front();
      }
      AttachToInputDesktop();
      if (unlock) {
        input.Release();
        auto result = remote_unlock::Run(next, [this] { return stop_.load(); });
        if (auto* secret = std::get_if<std::string>(&next[V("secret")]); secret && !secret->empty()) {
          ::SecureZeroMemory(secret->data(), secret->size());
        }
        {
          std::lock_guard<std::mutex> lock(mutex_);
          unlock_queued_ = false;
        }
        if (!stop_) pipe_->Json({{V("kind"), V("unlock-result")}, {V("unlock"), EncodableValue(result)}});
      } else if (json::Str(next, "kind") == "display-target") {
        input.Release();
        const auto name = json::Str(next, "display");
        display.assign(name.begin(), name.end());  // Windows GDI device names are ASCII.
      } else if (json::Str(next, "kind") == "window-resize") {
        const uint64_t wid = static_cast<uint64_t>(json::Num(next, "windowId"));
        if (wid != 0) {
          RemoteInput::ResizeTargetWindow(reinterpret_cast<HWND>(static_cast<uintptr_t>(wid)),
                                          static_cast<int>(json::Num(next, "width")),
                                          static_cast<int>(json::Num(next, "height")));
        }
      } else if (json::Str(next, "kind") == "window-focus") {
        const uint64_t wid = static_cast<uint64_t>(json::Num(next, "windowId"));
        if (wid != 0) {
          RemoteInput::FocusTargetWindowNow(reinterpret_cast<HWND>(static_cast<uintptr_t>(wid)));
        }
      } else {
        input.Handle(next, display);
      }
    }
  }
  std::mutex mutex_;
  std::condition_variable ready_;
  std::deque<std::pair<EncodableMap, bool>> queue_;
  bool unlock_queued_ = false;
  std::atomic<bool> stop_{false};
  std::shared_ptr<Pipe> pipe_;
  std::thread thread_;
};

}  // namespace

int wmain(int argc, wchar_t** argv) {
  if (argc != 5 || wcscmp(argv[1], L"--protected-v2") != 0) return 2;
  const bool control = wcscmp(argv[3], L"control") == 0;
  if (!control && wcscmp(argv[3], L"view") != 0) return 2;
  const DWORD service_pid = std::wcstoul(argv[4], nullptr, 10);
  if (!service_pid) return 2;
  {
    wchar_t data[MAX_PATH] = {};
    if (::GetEnvironmentVariableW(L"ProgramData", data, MAX_PATH) > 0 &&
        ::GetFileAttributesW((std::wstring(data) + L"\\OpenRemote\\debug").c_str()) != INVALID_FILE_ATTRIBUTES) {
      ::SetEnvironmentVariableW(L"OPENREMOTE_REMOTE_LOG", L"1");
    }
  }
  const bool com_ok = SUCCEEDED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED));
  SetFollowInputDesktop(true);
  AttachToInputDesktop();
  HANDLE handle = INVALID_HANDLE_VALUE;
  for (int i = 0; i < 50 && handle == INVALID_HANDLE_VALUE; ++i) {
    handle = ::CreateFileW(argv[2], GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING,
                           FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS, nullptr);
    if (handle == INVALID_HANDLE_VALUE) {
      if (::GetLastError() == ERROR_PIPE_BUSY) ::WaitNamedPipeW(argv[2], 200);
      ::Sleep(100);
    }
  }
  if (handle == INVALID_HANDLE_VALUE) {
    DeskLog("pipe connect failed");
    if (com_ok) ::CoUninitialize();
    return 3;
  }
  // The service hands the server end to a lower-integrity client. Never
  // let that endpoint impersonate this SYSTEM token.
  ULONG server = 0;
  if (!::GetNamedPipeServerProcessId(handle, &server) || server != service_pid) {
    ::CloseHandle(handle);
    if (com_ok) ::CoUninitialize();
    return 3;
  }
  DeskLog("connected, input desktop " + InputDesktopName());
  auto pipe = std::make_shared<Pipe>(handle);
  pipe->Json({{V("kind"), V("desk-capabilities")},
              {V("protocol"), EncodableValue(2)}, {V("control"), EncodableValue(control)},
              {V("displayTarget"), EncodableValue(true)}, {V("displaySwitch"), EncodableValue(true)},
              {V("sessionUnlock"), EncodableValue(control)}, {V("av1"), EncodableValue(true)},
              {V("bitrateConfirmation"), EncodableValue(true)}, {V("hevcColor"), EncodableValue(true)},
              {V("multiScreen"), EncodableValue(true)},
              {V("captureDrain"), EncodableValue(true)},
              {V("windowTarget"), EncodableValue(true)}});
  // This process is the one that encodes, so its H.265 probe is the one that
  // counts; off the handshake's path (the probe opens an encoder).
  std::thread([pipe] {
    const bool hevc = CanEncodeHevc();
    pipe->Json({{V("kind"), V("desk-codecs")}, {V("hevc"), EncodableValue(hevc)}});
  }).detach();
  InputThread input(pipe);
  std::shared_ptr<ScreenStreamer> streamer;
  int active_capture_id = 0;
  auto multiscreen = std::make_unique<MultiScreenCapture>();
  // Tells the app which desktop is up (it shows "locked" to the viewer).
  std::atomic<bool> done{false};
  std::thread watcher([&] {
    std::string last;
    while (!done) {
      const std::string name = InputDesktopName();
      if (name != last) {
        last = name;
        pipe->Json({{V("kind"), V("desktop")}, {V("name"), EncodableValue(name)}});
      }
      ::Sleep(500);
    }
  });
  uint8_t kind = 0;
  std::string body;
  while (pipe->Read(&kind, &body)) {
    if (kind != kCommand) continue;
    auto value = json::Parse(body);
    if (!value) continue;
    const auto* command = std::get_if<EncodableMap>(&*value);
    if (!command) continue;
    const std::string what = json::Str(*command, "kind");
    if (!AllowsDeskCommand(control, what)) {
      ::SecureZeroMemory(body.data(), body.size());
      continue;
    }
    if (what != "input") DeskLog("command " + what);
    if (what == "start") {
      if (streamer) streamer->Stop();
      CaptureFormat format;
      format.limit_width = static_cast<int>(json::Num(*command, "limitWidth", 1920));
      format.limit_height = static_cast<int>(json::Num(*command, "limitHeight", 1080));
      format.fps = static_cast<int>(json::Num(*command, "fps", 30));
      format.bitrate = static_cast<int>(json::Num(*command, "bitrate", 2000000));
      format.hevc = json::Bool(*command, "hevc");
      format.av1 = json::Bool(*command, "av1");
      const auto color = json::Num(*command, "color");
      format.color = color == 1 ? 1 : color == 2 ? 2 : 0;
      const int capture_id = static_cast<int>(json::Num(*command, "captureId"));
      active_capture_id = capture_id;
      const uint8_t video_kind = format.av1 ? kVideoAV1 : kVideo;
      const auto name = json::Str(*command, "display");
      format.display.assign(name.begin(), name.end());
      input.Post({{V("kind"), V("display-target")}, {V("display"), EncodableValue(name)}});
      std::weak_ptr<Pipe> weak = pipe;
      // [started] may run before the constructor returns: it waits for this.
      auto self = std::make_shared<std::atomic<ScreenStreamer*>>(nullptr);
      streamer = std::make_shared<ScreenStreamer>(
          format, json::Bool(*command, "cursor"),
          [weak, video_kind](const uint8_t* data, size_t size) {
            auto p = weak.lock();
            return p && p->Write(video_kind, data, size);
          },
          [weak, self, name, capture_id](int width, int height) {
            for (int i = 0; i < 200 && !self->load(); ++i) ::Sleep(10);
            ScreenStreamer* s = self->load();
            auto p = weak.lock();
            if (!p || !s) return;
            const std::string encoder = s->encoder_name();
            const std::string capture = s->capture_name();
            const EncoderTelemetry tel = s->encoder_telemetry();
            DeskLog("capture started " + std::to_string(width) + "x" + std::to_string(height) + " " + capture +
                    " / " + encoder + " backend=" + tel.backend +
                    (tel.fallback ? (" fallback=" + tel.fallback_reason) : ""));
            EncodableMap msg{{V("kind"), V("started")},
                             {V("width"), EncodableValue(width)},
                             {V("height"), EncodableValue(height)},
                             {V("display"), EncodableValue(name)},
                             {V("captureId"), EncodableValue(capture_id)},
                             {V("captureFlow"), EncodableValue(true)},
                             {V("videoCadence"), EncodableValue(s->SupportsVideoCadence())},
                             {V("encoder"), EncodableValue(encoder)},
                             {V("capture"), EncodableValue(capture)}};
            if (!tel.backend.empty()) msg[V("encoderBackend")] = EncodableValue(tel.backend);
            if (tel.fallback) msg[V("encoderFallback")] = EncodableValue(true);
            if (!tel.fallback_reason.empty()) msg[V("encoderFallbackReason")] = EncodableValue(tel.fallback_reason);
            if (!tel.gpu_name.empty()) msg[V("gpuName")] = EncodableValue(tel.gpu_name);
            if (!tel.gpu_driver.empty()) msg[V("gpuDriverVersion")] = EncodableValue(tel.gpu_driver);
            p->Json(msg);
          },
          [weak, capture_id](std::string error) {
            DeskLog("capture failed: " + error);
            if (auto p = weak.lock()) {
              p->Json({{V("kind"), V("failed")}, {V("error"), EncodableValue(error)},
                       {V("captureId"), EncodableValue(capture_id)}});
            }
          },
          [weak, self, capture_id](const std::string& encoder, const std::string& capture) {
            ScreenStreamer* s = self->load();
            const EncoderTelemetry tel = s ? s->encoder_telemetry() : EncoderTelemetry{};
            DeskLog("capture pipeline " + capture + " / " + encoder +
                    (tel.backend.empty() ? "" : (" backend=" + tel.backend)) +
                    (tel.fallback ? (" fallback=" + tel.fallback_reason) : ""));
            if (auto p = weak.lock()) {
              EncodableMap msg{{V("kind"), V("pipeline-changed")},
                               {V("captureId"), EncodableValue(capture_id)},
                               {V("encoder"), EncodableValue(encoder)},
                               {V("capture"), EncodableValue(capture)}};
              if (!tel.backend.empty()) msg[V("encoderBackend")] = EncodableValue(tel.backend);
              if (tel.fallback) msg[V("encoderFallback")] = EncodableValue(true);
              if (!tel.fallback_reason.empty()) msg[V("encoderFallbackReason")] = EncodableValue(tel.fallback_reason);
              if (!tel.gpu_name.empty()) msg[V("gpuName")] = EncodableValue(tel.gpu_name);
              if (!tel.gpu_driver.empty()) msg[V("gpuDriverVersion")] = EncodableValue(tel.gpu_driver);
              p->Json(msg);
            }
          });
      self->store(streamer.get());
      streamer->SetStats([weak, self, capture_id](std::optional<double> capture_ms, double encode_ms, const char* source,
                                                  std::optional<double> present_fps) {
        if (auto p = weak.lock()) {
          EncodableMap stats{{V("kind"), V("stats")}, {V("captureId"), EncodableValue(capture_id)},
                             {V("captureTimingVersion"), EncodableValue(1)},
                             {V("encodeMs"), EncodableValue(encode_ms)}};
          if (capture_ms) {
            stats[V("captureMs")] = EncodableValue(*capture_ms);
            stats[V("captureSource")] = EncodableValue(source);
          }
          if (present_fps) {
            stats[V("presentFps")] = EncodableValue(*present_fps);
          }
          if (ScreenStreamer* s = self->load()) {
            const EncoderTelemetry tel = s->encoder_telemetry();
            if (!tel.encoder.empty()) stats[V("encoder")] = EncodableValue(tel.encoder);
            if (!tel.backend.empty()) stats[V("encoderBackend")] = EncodableValue(tel.backend);
            if (tel.fallback) stats[V("encoderFallback")] = EncodableValue(true);
            if (!tel.fallback_reason.empty()) stats[V("encoderFallbackReason")] = EncodableValue(tel.fallback_reason);
            if (!tel.gpu_name.empty()) stats[V("gpuName")] = EncodableValue(tel.gpu_name);
            if (!tel.gpu_driver.empty()) stats[V("gpuDriverVersion")] = EncodableValue(tel.gpu_driver);
          }
          p->Json(stats);
        }
      });
    } else if (what.rfind("multiscreen-", 0) == 0) {
      multiscreen->Handle(*command,
                          [pipe](uint8_t type, const uint8_t* data, size_t size) { return pipe->Write(type, data, size); },
                          [pipe](const EncodableMap& result) { pipe->Json(result); });
    } else if (what == "switch-display") {
      const auto name = json::Str(*command, "display");
      auto complete = [weak = std::weak_ptr<Pipe>(pipe), &input, name](
                          bool switched, int width, int height, const std::string& capture) {
        if (auto p = weak.lock()) {
          if (switched) {
            input.Post({{V("kind"), V("display-target")}, {V("display"), EncodableValue(name)}});
            p->Json({{V("kind"), V("display-switched")}, {V("display"), EncodableValue(name)},
                     {V("width"), EncodableValue(width)}, {V("height"), EncodableValue(height)},
                     {V("capture"), EncodableValue(capture)}});
          } else {
            p->Json({{V("kind"), V("display-switch-fallback")}, {V("display"), EncodableValue(name)}});
          }
        }
      };
      if (!streamer || !streamer->SwitchDisplay(std::wstring(name.begin(), name.end()), complete)) {
        complete(false, 0, 0, {});
      }
    } else if (what == "capture-drain") {
      multiscreen = std::make_unique<MultiScreenCapture>();
      if (streamer) streamer->Stop();
      streamer.reset();
      active_capture_id = 0;
      pipe->Json({{V("kind"), V("capture-drained")},
                  {V("request"), EncodableValue(static_cast<int>(json::Num(*command, "request")))}});
    } else if (what == "stop") {
      if (streamer) streamer->Stop();
      streamer.reset();
      active_capture_id = 0;
    } else if (what == "keyframe") {
      if (streamer) streamer->RequestKeyframe();
    } else if (what == "video-pause" || what == "video-resume") {
      if (streamer) streamer->SetVideoPaused(what == "video-pause");
    } else if (what == "video-cadence") {
      const auto fps = json::Num(*command, "fps");
      const auto capture_id = json::Num(*command, "captureId");
      const bool applied = streamer && active_capture_id == capture_id && fps >= 15 && fps <= 240 &&
                           streamer->SetVideoCadence(static_cast<int>(fps));
      pipe->Json({{V("kind"), V("cadence-result")},
                  {V("request"), EncodableValue(static_cast<int>(json::Num(*command, "request")))},
                  {V("captureId"), EncodableValue(static_cast<int>(capture_id))}, {V("applied"), EncodableValue(applied)}});
    } else if (what == "bitrate") {
      const auto bitrate = json::Num(*command, "bitrate");
      const int request = static_cast<int>(json::Num(*command, "request"));
      const int capture_id = static_cast<int>(json::Num(*command, "captureId"));
      auto reply = [pipe, request, capture_id](bool applied) {
        if (request != 0) {
          pipe->Json({{V("kind"), V("bitrate-result")}, {V("request"), EncodableValue(request)},
                      {V("captureId"), EncodableValue(capture_id)}, {V("applied"), EncodableValue(applied)}});
        }
      };
      if (streamer && capture_id == active_capture_id && bitrate >= kMinVideoBitrate && bitrate <= kMaxVideoBitrate) {
        streamer->SetBitrate(static_cast<int>(bitrate), std::move(reply));
      } else {
        reply(false);
      }
    } else if (what == "cursor") {
      if (streamer) streamer->SetShowsCursor(json::Bool(*command, "show"));
    } else if (what == "unlock-request") {
      if (auto* root = std::get_if<EncodableMap>(&*value)) {
        auto& field = (*root)[V("unlock")];
        if (auto* request = std::get_if<EncodableMap>(&field)) input.Post(std::move(*request), true);
      }
      ::SecureZeroMemory(body.data(), body.size());
    } else if (what == "input") {
      if (const auto* in = json::Map(*command, "input")) input.Post(*in);
    } else if (what == "window-resize" || what == "window-focus") {
      input.Post(*command);
    } else if (what == "release") {
      input.Post({{V("kind"), V("release")}});
    }
  }
  DeskLog("pipe closed");
  done = true;
  input.Stop();
  watcher.join();
  multiscreen.reset();
  if (streamer) streamer->Stop();
  streamer.reset();
  ::CloseHandle(handle);
  if (com_ok) ::CoUninitialize();
  return 0;
}
