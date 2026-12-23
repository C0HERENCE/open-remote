// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_host_session.h"
#include "remote_multiscreen_capture.h"
#include "remote_multiscreen_policy.h"
#include "remote_window_capture.h"
#include "remote_clipboard.h"

#include <dwmapi.h>
#include <psapi.h>
#include <pdh.h>
#include <pdhmsg.h>
#include <tlhelp32.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <utility>

#include "remote_apps.h"
#include "remote_audio.h"
#include "remote_channel_internal.h"
#include "remote_desk_link.h"
#include "remote_display.h"
#include "remote_input.h"
#include "remote_json.h"
#include "remote_media.h"
#include "remote_session.h"

namespace openremote_native {

using channel_internal::CodecsArgument;
using channel_internal::EventSink;
using channel_internal::kAudio;
using channel_internal::kVideo;
using channel_internal::kVideoAV1;
using channel_internal::OnMain;
using channel_internal::PipeWriter;
using channel_internal::RemoteLog;
using channel_internal::Spawn;
using channel_internal::TerminateLater;
using channel_internal::Utf8;
using channel_internal::V;
using channel_internal::Wide;
using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

std::mutex virtual_topology;
// The driver is shared by Windows. Retire the previous session's screens
// before another capture can adopt or change the same driver.
HostSession* virtual_topology_owner = nullptr;

std::string ReadRegUtf8(HKEY root, const wchar_t* subkey, const wchar_t* value) {
  wchar_t buffer[256] = {};
  DWORD size = sizeof(buffer);
  if (::RegGetValueW(root, subkey, value, RRF_RT_REG_SZ, nullptr, buffer, &size) != ERROR_SUCCESS) return {};
  std::string text = Utf8(buffer);
  while (!text.empty() && (text.back() == ' ' || text.back() == '\t')) text.pop_back();
  return text;
}

std::optional<DWORD> ReadRegDword(HKEY root, const wchar_t* subkey, const wchar_t* value) {
  DWORD data = 0;
  DWORD size = sizeof(data);
  if (::RegGetValueW(root, subkey, value, RRF_RT_REG_DWORD, nullptr, &data, &size) != ERROR_SUCCESS) {
    return std::nullopt;
  }
  return data;
}

std::string ReadExeVersion() {
  HRSRC res = ::FindResourceW(nullptr, MAKEINTRESOURCEW(1), RT_VERSION);
  if (!res) return {};
  HGLOBAL mem = ::LoadResource(nullptr, res);
  const DWORD sz = ::SizeofResource(nullptr, res);
  const auto* bytes = mem ? static_cast<const uint8_t*>(::LockResource(mem)) : nullptr;
  if (!bytes || sz < sizeof(VS_FIXEDFILEINFO)) return {};
  for (DWORD off = 0; off + sizeof(VS_FIXEDFILEINFO) <= sz; off += 4) {
    const auto* info = reinterpret_cast<const VS_FIXEDFILEINFO*>(bytes + off);
    if (info->dwSignature == 0xFEEF04BDu) {
      return std::to_string(HIWORD(info->dwFileVersionMS)) + "." +
             std::to_string(LOWORD(info->dwFileVersionMS)) + "." +
             std::to_string(HIWORD(info->dwFileVersionLS)) + "+" +
             std::to_string(LOWORD(info->dwFileVersionLS));
    }
  }
  return {};
}

const EncodableMap& HostEnvironmentMap() {
  static const EncodableMap env = [] {
    EncodableMap m{{V("os"), V("windows")}};
    const wchar_t* cv = L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion";
    std::string product = ReadRegUtf8(HKEY_LOCAL_MACHINE, cv, L"ProductName");
    const std::string display_ver = ReadRegUtf8(HKEY_LOCAL_MACHINE, cv, L"DisplayVersion");
    const std::string build = ReadRegUtf8(HKEY_LOCAL_MACHINE, cv, L"CurrentBuildNumber");
    const auto ubr = ReadRegDword(HKEY_LOCAL_MACHINE, cv, L"UBR");
    if (!build.empty()) {
      const int build_num = std::atoi(build.c_str());
      if (build_num >= 22000) {
        if (const auto pos = product.find("Windows 10"); pos != std::string::npos) {
          product.replace(pos, 10, "Windows 11");
        }
      }
    }
    std::string os_ver = product.empty() ? "Windows" : product;
    if (!display_ver.empty()) os_ver += " " + display_ver;
    if (!build.empty()) {
      os_ver += " (" + build;
      if (ubr) os_ver += "." + std::to_string(*ubr);
      os_ver += ")";
    }
    m[V("osVersion")] = EncodableValue(os_ver);

    const wchar_t* bios = L"HARDWARE\\DESCRIPTION\\System\\BIOS";
    const std::string mfg = ReadRegUtf8(HKEY_LOCAL_MACHINE, bios, L"SystemManufacturer");
    std::string model = ReadRegUtf8(HKEY_LOCAL_MACHINE, bios, L"SystemProductName");
    if (model.empty() || model == "System Product Name" || model == "Default string" || model == "To be filled by O.E.M.") {
      model = ReadRegUtf8(HKEY_LOCAL_MACHINE, bios, L"BaseBoardProduct");
    }
    if (!model.empty()) {
      const bool has_mfg = !mfg.empty() && mfg != "System manufacturer" && mfg != "Default string" &&
                           mfg != "To be filled by O.E.M." && model.find(mfg) == std::string::npos;
      m[V("model")] = EncodableValue(has_mfg ? (mfg + " " + model) : model);
    }
    if (const std::string ver = ReadExeVersion(); !ver.empty()) {
      m[V("appVersion")] = EncodableValue(ver);
    }
    if (const auto gpu = QueryGpuAdapterInfo(); !gpu.name.empty() || !gpu.driver_version.empty()) {
      if (!gpu.name.empty()) m[V("gpuName")] = EncodableValue(gpu.name);
      if (!gpu.driver_version.empty()) m[V("gpuDriverVersion")] = EncodableValue(gpu.driver_version);
    }
    return m;
  }();
  return env;
}

int DwmActualRefreshMilliHz() {
  DWM_TIMING_INFO info{};
  info.cbSize = sizeof(info);
  if (FAILED(::DwmGetCompositionTimingInfo(nullptr, &info))) return 0;
  LARGE_INTEGER freq{};
  if (::QueryPerformanceFrequency(&freq) && freq.QuadPart > 0 && info.qpcRefreshPeriod > 0) {
    const double mhz = static_cast<double>(freq.QuadPart) * 1000.0 / static_cast<double>(info.qpcRefreshPeriod);
    if (mhz >= 1000.0 && mhz <= 1000000.0) return static_cast<int>(std::lround(mhz));
  }
  if (info.rateRefresh.uiNumerator > 0 && info.rateRefresh.uiDenominator > 0) {
    const double mhz = static_cast<double>(info.rateRefresh.uiNumerator) * 1000.0 /
                       static_cast<double>(info.rateRefresh.uiDenominator);
    if (mhz >= 1000.0 && mhz <= 1000000.0) return static_cast<int>(std::lround(mhz));
  }
  return 0;
}

std::vector<virtual_display::Screen> SessionScreens(bool show_managed = true) {
  auto screens = virtual_display::Screens();
  if (!show_managed) {
    screens.erase(std::remove_if(screens.begin(), screens.end(), [](const auto& screen) {
      return screen.managed;
    }), screens.end());
  }
  std::vector<std::wstring> connected;
  DISPLAY_DEVICEW adapter{sizeof(adapter)};
  for (DWORD i = 0; ::EnumDisplayDevicesW(nullptr, i, &adapter, 0); ++i, adapter = DISPLAY_DEVICEW{sizeof(adapter)}) {
    if (virtual_display::HasMonitor(adapter)) connected.emplace_back(adapter.DeviceName);
  }
  auto usable = screens;
  usable.erase(std::remove_if(usable.begin(), usable.end(), [&](const auto& screen) {
    return !screen.virtual_screen && std::find(connected.begin(), connected.end(), screen.device) == connected.end();
  }), usable.end());
  return usable.empty() ? screens : usable;
}

std::optional<virtual_display::Screen> FallbackScreen(const std::wstring& except, bool show_managed) {
  const auto screens = SessionScreens(show_managed);
  for (const auto& screen : screens) {
    if (screen.device != except) return screen;
  }
  return std::nullopt;
}

bool CloseManagedScreens() {
  if (!virtual_display::Installed()) return true;
  std::string error;
  // DWM may briefly veto removal of the last headless path. A service
  // reply alone does not mean that Windows has detached the monitor.
  if (!virtual_display::Device().empty()) ::DwmFlush();
  for (int pass = 0; pass < 2; ++pass) {
    const bool disabled = virtual_display::Request(false, 0, 0, &error);
    for (int attempt = 0; attempt < 20; ++attempt) {
      if (disabled && virtual_display::Device().empty()) return true;
      ::Sleep(50);
      if (!disabled && attempt >= 3) break;
    }
  }
  // The old service can be absent. Detach our visible paths where Windows
  // allows it; removing the final headless path requires the service.
  for (const auto& screen : virtual_display::Screens()) {
    if (screen.managed) virtual_display::CloseScreen(screen.device);
  }
  if (virtual_display::Device().empty()) return true;
  RemoteLog(("could not close all OpenRemote virtual screens: " + error).c_str());
  return false;
}

}  // namespace

// The mouse and keyboard replay, shared with the agent reader so input is
// injected straight from that thread (not queued behind the UI).
class InputLane {
 public:
  void Enable(bool on) {
    std::lock_guard<std::mutex> lock(mutex_);
    enabled_ = on;
    if (on && !input_ && !forward_) input_ = std::make_unique<RemoteInput>();
    if (!on && input_) {
      input_->Release();
      input_.reset();
    }
    if (!on && window_input_) {
      window_input_->Release();
      window_input_.reset();
    }
    if (!on && forward_) forward_({{V("kind"), V("release")}});
  }
  // The desktop helper replays the input instead (it reaches the lock
  // screen and UAC prompts).
  void SetForward(std::function<void(const EncodableMap&)> forward, bool supports_window = false) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (input_) {
      input_->Release();
      input_.reset();
    }
    if (window_input_) {
      window_input_->Release();
      window_input_.reset();
    }
    forward_ = std::move(forward);
    forward_supports_window_ = supports_window;
    if (!forward_ && enabled_) input_ = std::make_unique<RemoteInput>();
  }
  void SetDisplay(const std::wstring& display, bool extension = false) {
    std::lock_guard<std::mutex> lock(mutex_);
    display_ = display;
    extension_ = extension;
  }
  void Handle(const EncodableMap& input) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!enabled_) return;
    if (input_) {
      input_->Handle(input, display_, extension_);
    } else if (json::Num(input, "targetWindow") != 0 && !forward_supports_window_) {
      if (!window_input_) window_input_ = std::make_unique<RemoteInput>();
      window_input_->Handle(input, display_, extension_);
    } else if (forward_) {
      forward_(input);
    }
  }
  void Release() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (input_) input_->Release();
    if (window_input_) window_input_->Release();
    if (forward_ && enabled_) forward_({{V("kind"), V("release")}});
  }

 private:
  std::mutex mutex_;
  bool enabled_ = false;
  bool forward_supports_window_ = false;
  std::wstring display_;
  bool extension_ = false;
  std::unique_ptr<RemoteInput> input_;
  std::unique_ptr<RemoteInput> window_input_;
  std::function<void(const EncodableMap&)> forward_;
};

HostSession::HostSession(EventSink sink, bool privacy, bool lock_on_end)
    : sink_(std::move(sink)),
      privacy_default_(privacy),
      lock_default_(lock_on_end),
      window_capture_(std::make_shared<WindowCaptureManager>()),
      lane_(std::make_shared<InputLane>()) {}

HostSession::~HostSession() {
  StopCursorStream();
  if (process_.process) ::CloseHandle(process_.process);
}

namespace {
bool ServiceRunning() { return service_pipe::RunningPID() != 0; }

std::shared_ptr<DeskLink> OpenDesk(std::weak_ptr<PipeWriter> writer, bool control,
                                   std::chrono::milliseconds hello_wait = std::chrono::milliseconds(400)) {
  return DeskLink::Open([writer](uint8_t kind, const uint8_t* data, size_t size) {
    auto w = writer.lock();
    return w && w->Frame(kind, data, size);
  }, control, hello_wait);
}
}  // namespace

bool HostSession::Start(const std::string& server, const std::string& token, const std::string& device,
                        const std::string& name, const EncodableMap* second_display) {
  if (second_display) second_display_ = *second_display;
  if (!second_display) {
    std::thread([] {
      std::lock_guard<std::mutex> lock(virtual_topology);
      if (!virtual_topology_owner && !virtual_display::RecoverDesktop(CloseManagedScreens))
        RemoteLog("startup display recovery pending");
    }).detach();
  }
  // With the OpenRemote service the SYSTEM desk helper encodes, and on a PC
  // with no monitor only it can open the GPU encoder: a listed GPU encoder
  // counts then. prepare-video still opens the encoder and falls back to the
  // next codec if it fails.
  const bool helper = ServiceRunning();
  const bool h264 = CanEncodeH264() || (helper && ListsGpuEncoder(false));
  const bool hevc = CanEncodeHevc() || (helper && ListsGpuEncoder(true));
  const std::wstring capabilities = h264 ? L" -h264-hardware" : L"";
  if (!Spawn(L"agent -server \"" + Wide(server) + L"\" -account -prepare-video -multiscreen -window-remote" + capabilities +
             (second_display ? L"" : L" -resident") + L" -codecs " + CodecsArgument(hevc, CanEncodeAv1()) +
             (CanEncodeHevcColor(1) ? L",h265-444" : L"") + (CanEncodeHevcColor(2) ? L",h265-hdr" : L""),
             &process_)) {
    return false;
  }
  writer_ = std::make_shared<PipeWriter>(process_.input);
  // Credentials go only through the private pipe.
  EncodableMap registration{{V("token"), EncodableValue(token)},
                      {V("device"), EncodableValue(EncodableMap{{V("id"), EncodableValue(device)},
                                                                {V("name"), EncodableValue(name)},
                                                                {V("platform"), V("windows")},
                                                                {V("accepts"), EncodableValue(true)}})}};
  if (!second_display_.empty()) {
    registration[V("displayTarget")] = EncodableValue(json::Str(second_display_, "target"));
    registration[V("displayProfile")] = EncodableValue(json::Str(second_display_, "profile"));
  }
  writer_->FrameJson(registration);
  StartReader();
  return true;
}

namespace {
// PDH can be unavailable on older drivers. Query only the agent PID, off
// the platform thread. The desk helper has a separate per-session lifetime.
bool AgentGpuHigh(DWORD pid) {
  PDH_HQUERY query{};
  if (::PdhOpenQueryW(nullptr, 0, &query) != ERROR_SUCCESS) return false;
  PDH_HCOUNTER counter{};
  const auto path = L"\\GPU Process Memory(pid_" + std::to_wstring(pid) + L"_*)\\Total Committed";
  bool high = false;
  if (::PdhAddEnglishCounterW(query, path.c_str(), 0, &counter) == ERROR_SUCCESS &&
      ::PdhCollectQueryData(query) == ERROR_SUCCESS) {
    DWORD bytes = 0, count = 0;
    if (::PdhGetFormattedCounterArrayW(counter, PDH_FMT_LARGE, &bytes, &count, nullptr) == PDH_MORE_DATA &&
        bytes > 0 && bytes < 1024 * 1024) {
      std::vector<BYTE> storage(bytes);
      auto* items = reinterpret_cast<PDH_FMT_COUNTERVALUE_ITEM_W*>(storage.data());
      if (::PdhGetFormattedCounterArrayW(counter, PDH_FMT_LARGE, &bytes, &count, items) == ERROR_SUCCESS) {
        for (DWORD i = 0; i < count; ++i) {
          const auto& value = items[i].FmtValue;
          if (value.CStatus == PDH_CSTATUS_VALID_DATA || value.CStatus == PDH_CSTATUS_NEW_DATA)
            high |= value.largeValue > 512ll * 1024 * 1024;
        }
      }
    }
  }
  ::PdhCloseQuery(query);
  return high;
}
}  // namespace

void HostSession::StartReader() {
  std::weak_ptr<HostSession> weak = shared_from_this();
  HANDLE output = process_.output;
  std::thread([weak, output, lane = lane_, wc = window_capture_] { ReadLoop(weak, output, lane, wc); }).detach();
  if (!second_display_.empty()) return;
  std::thread([weak, pid = ::GetProcessId(process_.process)] {
    while (!weak.expired()) {
      std::this_thread::sleep_for(std::chrono::seconds(10));
      if (weak.expired()) break;
      OnMain([weak, gpu_high = AgentGpuHigh(pid)] {
        if (auto self = weak.lock()) self->CheckAgent(gpu_high);
      });
    }
  }).detach();
}

void HostSession::CheckAgent(bool gpu_high) {
  if (ended_ || terminating_ || !process_.process) return;
  PROCESS_MEMORY_COUNTERS counters{};
  DWORD handles = 0;
  const DWORD pid = ::GetProcessId(process_.process);
  bool high = ::K32GetProcessMemoryInfo(process_.process, &counters, sizeof(counters)) &&
              counters.WorkingSetSize > 1024ull * 1024 * 1024;
  high |= ::GetProcessHandleCount(process_.process, &handles) && handles > 4096;
  HANDLE snapshot = ::CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snapshot != INVALID_HANDLE_VALUE) {
    PROCESSENTRY32W entry{};
    entry.dwSize = sizeof(entry);
    for (BOOL ok = ::Process32FirstW(snapshot, &entry); ok; ok = ::Process32NextW(snapshot, &entry)) {
      if (entry.th32ProcessID == pid) {
        high |= entry.cntThreads > 256;
        break;
      }
    }
    ::CloseHandle(snapshot);
  }
  high_samples_ = (high || gpu_high) ? high_samples_ + 1 : 0;
  if (high_samples_ >= 3 || std::chrono::steady_clock::now() - last_progress_ > std::chrono::seconds(90)) {
    RemoteLog("resident agent watchdog expired");
    Stop();
  }
}

std::string HostSession::Answer(const EncodableMap& args) {
  if (second_display_.empty() && json::Str(args, "requestId") != request_id_) return "deny";
  const auto mode = json::Str(args, "mode", "deny");
  if (closed_ || !awaiting_) return "deny";
  awaiting_ = false;
  if (json::Field(args, "privacy")) privacy_default_ = json::Bool(args, "privacy");
  if (json::Field(args, "lockOnEnd")) lock_default_ = json::Bool(args, "lockOnEnd");
  const bool display = !second_display_.empty();
  const bool allowed = display ? mode == "second-display" : mode == "control" || mode == "view";
  const std::string granted = allowed ? mode : "deny";
  control_granted_ = granted == "control";
  clipboard_allowed_ = control_granted_;
  microphone_allowed_ = granted == "control";
  // Reserve v1 tracks if the session can use multiple outputs, including
  // those the controller can add through the installed virtual display driver.
  const bool candidate = !display && allowed && CanReserveMultiScreen(
      SessionScreens(false).size(), granted == "control" && ServiceRunning() && virtual_display::Installed());
  if (candidate) {
    opening_desk_ = true;
    std::thread([weak = weak_from_this(), writer = std::weak_ptr<PipeWriter>(writer_), granted] {
      auto link = OpenDesk(writer, granted == "control", std::chrono::milliseconds(1500));
      OnMain([weak, link = std::move(link), granted] {
        auto self = weak.lock();
        if (!self || self->closed_) return;
        self->opening_desk_ = false;
        self->desk_checked_ = true;
        self->desk_ = link;
        // No helper: use the existing local capture and input paths.
        self->multiscreen_enabled_ = CanCaptureMultiScreen(
            static_cast<bool>(link), link && link->SupportsMultiScreen(), link && link->SupportsDisplayTarget());
        self->SendApproval(granted);
      });
    }).detach();
  } else {
    SendApproval(granted);
  }
  return granted;
}

void HostSession::SendApproval(const std::string& granted) {
  // System sound (WASAPI loopback → Opus) with any granted session.
  writer_->FrameJson({{V("mode"), EncodableValue(granted)},
                      {V("audio"), EncodableValue(granted != "deny" && second_display_.empty())},
                      {V("microphone"), EncodableValue(microphone_allowed_)},
                      {V("clipboard"), EncodableValue(clipboard_allowed_)},
                      {V("clipboardV2"), EncodableValue(clipboard_allowed_)},
                      {V("multiScreen"), EncodableValue(multiscreen_enabled_)},
                      {V("fileDirectory"), V("")}});
}

bool HostSession::SetSecondDisplayViewOnly(bool enabled) {
  if (closed_ || second_display_.empty() || !writer_) return false;
  writer_->FrameJson({{V("kind"), V("second-display-view-only")}, {V("viewOnly"), EncodableValue(enabled)}});
  return true;
}

void HostSession::EndSession(const std::string& request_id) {
  if (request_id != request_id_ || closed_ || awaiting_ || !second_display_.empty()) return;
  recycling_ = true;
  writer_->FrameJson({{V("kind"), V("end-session")}});
  Finish({});
}

void HostSession::Stop(bool exiting) {
  recycling_ = false;
  Finish("");
  if (!exiting || second_display_.empty()) return;
  // The last window can exit before the normal asynchronous cleanup runs.
  std::lock_guard<std::mutex> lock(virtual_topology);
  if (virtual_topology_owner != this) return;
  virtual_display::CloseSecondScreen(second_display_device_, second_display_provisioned_);
  virtual_topology_owner = nullptr;
}

void HostSession::ReadLoop(std::weak_ptr<HostSession> weak, HANDLE output, std::shared_ptr<InputLane> lane,
                           std::shared_ptr<WindowCaptureManager> window_capture) {
  std::string pending;
  char chunk[16384];
  auto microphone_tasks = std::make_shared<std::atomic<unsigned>>(0);
  while (true) {
    DWORD got = 0;
    if (!::ReadFile(output, chunk, sizeof(chunk), &got, nullptr) || got == 0) break;
    size_t search_from = pending.size();
    pending.append(chunk, got);
    size_t newline;
    while ((newline = pending.find('\n', search_from)) != std::string::npos) {
      auto value = json::Parse(std::string_view(pending.data(), newline));
      pending.erase(0, newline + 1);
      search_from = 0;
      if (!value) continue;
      auto* event = std::get_if<EncodableMap>(&*value);
      if (!event) continue;
      // Mouse and keyboard go straight in, in order; the rest is handled
      // on the platform thread.
      const auto kind = json::Str(*event, "kind");
      if (kind == "session-ended") {
        // The agent cannot emit another event until host-clean. Transfer
        // the reader only after the old desktop and input lane have drained.
        OnMain([weak, output] {
          if (auto self = weak.lock()) {
            self->reader_done_ = self->output_parked_ = true;
            if (!self->closed_) self->recycling_ = self->replace && self->second_display_.empty();
            self->Finish({});
          } else {
            ::CloseHandle(output);
          }
        });
        return;
      }
      if (kind == "input") {
        const auto* input = json::Map(*event, "input");
        if (input && json::Str(*input, "kind") != "cursor") {
          const uint64_t target_window = static_cast<uint64_t>(json::Num(*input, "targetWindow"));
          RECT canvas_rc{};
          if (target_window != 0 && window_capture && window_capture->GetActiveCanvasRect(target_window, &canvas_rc)) {
            EncodableMap enriched = *input;
            enriched[V("windowRect")] = EncodableValue(flutter::EncodableList{
                EncodableValue(static_cast<int32_t>(canvas_rc.left)),
                EncodableValue(static_cast<int32_t>(canvas_rc.top)),
                EncodableValue(static_cast<int32_t>(canvas_rc.right)),
                EncodableValue(static_cast<int32_t>(canvas_rc.bottom)),
            });
            lane->Handle(enriched);
          } else {
            lane->Handle(*input);
          }
          if (window_capture && target_window != 0 && json::Str(*input, "kind") == "click" && json::Bool(*input, "down")) {
            window_capture->NotifyInteraction(target_window);
          }
          continue;
        }
      }
      if (kind == "microphone-packet") {
        if (microphone_tasks->fetch_add(1) >= 7) {
          microphone_tasks->fetch_sub(1);
          continue;
        }
        const auto received = std::chrono::steady_clock::now();
        OnMain([weak, microphone_tasks, received, event = std::move(*event)] {
          microphone_tasks->fetch_sub(1);
          if (auto self = weak.lock(); self && !self->closed_ &&
              std::chrono::steady_clock::now() - received < std::chrono::milliseconds(120)) {
            self->ReceiveMicrophone("microphone-packet", event);
          }
        });
        continue;
      }
      OnMain([weak, event = *event] {
        if (auto self = weak.lock()) self->Receive(event);
      });
    }
    if (pending.size() > remote_clipboard::kFrameLimit) break;
  }
  ::CloseHandle(output);
  OnMain([weak] {
    if (auto self = weak.lock()) {
      self->reader_done_ = true;
      self->recycling_ = false;
      self->Finish("");
    }
  });
}

void HostSession::Receive(const EncodableMap& event) {
  if (closed_) return;
  const std::string kind = json::Str(event, "kind");
  last_progress_ = std::chrono::steady_clock::now();
  if (kind == "heartbeat") return;
  if (kind == "offline") {
    Emit({{V("kind"), V("offline")}});
  } else if (kind == "ready") {
    Emit({{V("kind"), V("online")}});
  } else if (kind == "request") {
    control_granted_ = false;
    awaiting_ = true;
    EncodableMap notice{{V("kind"), V("request")}, {V("requestId"), EncodableValue(request_id_)},
                        {V("mode"), EncodableValue(json::Str(event, "mode", "view"))},
                        {V("account"), EncodableValue(json::Bool(event, "account"))},
                        {V("assist"), EncodableValue(json::Bool(event, "assist"))},
                        {V("verified"), EncodableValue(json::Bool(event, "verified"))}};
    const std::string requester_user = json::Str(event, "requesterUser");
    if (!requester_user.empty()) {
      notice[V("requesterUser")] = EncodableValue(requester_user);
    }
    if (const auto* requester = json::Map(event, "requester")) {
      notice[V("name")] = EncodableValue(json::Str(*requester, "name"));
      notice[V("platform")] = EncodableValue(json::Str(*requester, "platform"));
    }
    Emit(notice);
  } else if (kind == "prepare-video") {
    PrepareCapture(event);
  } else if (kind == "connected") {
    ActivateCapture(event);
  } else if (kind == "second-display-view-only" || kind == "recovering" || kind == "recovered") {
    Emit(event);
  } else if (kind == "microphone-start" || kind == "microphone-stop") {
    ReceiveMicrophone(kind, event);
  } else if (kind == "cursor-stream-start") {
    StartCursorStream();
  } else if (kind == "cursor-stream-stop") {
    StopCursorStream();
  } else if (kind.rfind("window-", 0) == 0) {
    if (!window_capture_) return;
    if ((kind == "window-resize" || kind == "window-focus") && mode_ != "control") return;
    if ((kind == "window-resize" || kind == "window-focus") && desk_ && desk_->SupportsWindowTarget()) {
      // Execute resize/focus via SYSTEM helper so elevated Admin windows (UIPI) respond.
      desk_->Send(event);
      return;
    }
    std::weak_ptr<PipeWriter> weak_writer = writer_;
    window_capture_->Handle(
        event,
        [weak_writer](uint8_t type, const uint8_t* data, size_t size) {
          auto w = weak_writer.lock();
          return w && w->Frame(type, data, size);
        },
        [weak_writer](const EncodableMap& msg) {
          auto w = weak_writer.lock();
          if (!w) return;
          const std::string body = json::Stringify(EncodableValue(msg));
          w->Frame(channel_internal::kWindowControl, reinterpret_cast<const uint8_t*>(body.data()), body.size());
        });
  } else if (kind.rfind("multiscreen-", 0) == 0) {
    if (!multiscreen_enabled_) return;
    auto command = event;
    command[V("cursor")] = EncodableValue(remote_cursor_);
    if (desk_ && desk_->SupportsMultiScreen()) {
      desk_->Send(command);
    } else if (!desk_) {
      if (!multiscreen_ && kind == "multiscreen-start") multiscreen_ = std::make_unique<MultiScreenCapture>();
      if (!multiscreen_) return;
      multiscreen_->Handle(command,
        [writer = writer_](uint8_t type, const uint8_t* data, size_t size) { return writer->Frame(type, data, size); },
        [writer = writer_](const EncodableMap& status) { writer->FrameJson(status); });
    }
  } else if (kind == "keyframe") {
    if (streamer_) streamer_->RequestKeyframe();
  } else if (kind == "video-pause" || kind == "video-resume") {
    video_paused_ = (kind == "video-pause");
    if (streamer_) streamer_->SetVideoPaused(video_paused_);
  } else if (kind == "bitrate" || kind == "quality-set") {
    const auto requested = json::Num(event, "bitrate");
    const std::string id = kind == "quality-set" ? json::Str(event, "id") : std::string();
    if (!streamer_) {
      if (!id.empty()) {
        writer_->FrameJson({{V("kind"), V("quality-applied")}, {V("id"), EncodableValue(id)},
                            {V("error"), V("Capture changed")}, {V("transient"), EncodableValue(true)}});
      }
      return;
    }
    if (requested < kMinVideoBitrate || requested > streamer_->MaxBitrate()) {
      if (!id.empty()) {
        writer_->FrameJson({{V("kind"), V("quality-applied")}, {V("id"), EncodableValue(id)},
                            {V("error"), V("Video bitrate is unavailable")}});
      }
      return;
    }
    const int bitrate = static_cast<int>(requested);
    std::weak_ptr<HostSession> weak = shared_from_this();
    const auto generation = generation_;
    streamer_->SetBitrate(bitrate, [weak, generation, bitrate, id](bool applied) {
      OnMain([weak, generation, bitrate, id, applied] {
        auto self = weak.lock();
        if (!self || self->closed_) return;
        const bool same_capture = self->generation_ == generation;
        const bool current = applied && same_capture;
        if (current) self->bitrate_ = bitrate;
        if (id.empty()) return;
        EncodableMap result{{V("kind"), V("quality-applied")}, {V("id"), EncodableValue(id)}};
        if (current) {
          result[V("bitrate")] = EncodableValue(bitrate);
        } else if (!same_capture) {
          result[V("error")] = V("Capture changed");
          result[V("transient")] = EncodableValue(true);
        } else {
          result[V("error")] = V("The encoder rejected this bitrate");
        }
        self->writer_->FrameJson(result);
      });
    });
  } else if (kind == "video-format-set") {
    ChangeFormat(event);
  } else if (kind == "video-codec-prepare") {
    PrepareCodec(event);
  } else if (kind == "video-codec-active") {
    codec_change_event_.clear();
  } else if (kind == "display-mode-set") {
    ChangeMode(event);
  } else if (kind == "display-set" || kind == "display-add" || kind == "display-remove" ||
             kind == "display-config" || kind == "display-primary") {
    ChangeDisplay(kind, event);
  } else if (kind == "display-refresh") {
    reported_displays_.clear();
    AnnounceDisplays();
  } else if (kind == "session-set") {
    if (const auto* settings = json::Map(event, "session"); settings && controls_) {
      controls_->Apply(*settings, json::Str(event, "id"));
    }
  } else if (kind == "input") {
    const auto* input = json::Map(event, "input");
    if (!input) return;
    if (json::Str(*input, "kind") == "cursor") {
      remote_cursor_ = json::Bool(*input, "down");
      if (streamer_) streamer_->SetShowsCursor(remote_cursor_ && !cursor_overlay_active_);
      const EncodableMap cursor{{V("kind"), V("multiscreen-cursor")}, {V("cursor"), EncodableValue(remote_cursor_)}};
      if (multiscreen_enabled_ && desk_) desk_->Send(cursor);
      if (multiscreen_) multiscreen_->Handle(cursor, {}, {});
    } else {
      lane_->Handle(*input);
    }
  } else if (kind == "unlock-request") {
    const auto* request = json::Map(event, "unlock");
    if (!request) return;
    if (mode_ == "control" && desk_ && desk_->Unlock(*request, [weak = std::weak_ptr(writer_)](const EncodableMap& reply) {
      if (auto writer = weak.lock()) writer->FrameJson(reply);
    })) return;
    writer_->FrameJson({{V("kind"), V("unlock-result")},
                        {V("unlock"), EncodableValue(EncodableMap{
                          {V("id"), EncodableValue(json::Str(*request, "id"))},
                          {V("status"), V(opening_desk_ ? "busy" : "unsupported")}})}});
  } else if (kind == "launch-app") {
    if (!launch_authorized_) return;
    const auto id = json::Str(event, "id");
    const auto app_id = json::Str(event, "appId");
    std::thread([weak = weak_from_this(), id, app_id] {
      const auto outcome = remote_apps::Launch(app_id, [weak] {
        auto host = weak.lock();
        return host && host->launch_authorized_.load();
      });
      OnMain([weak, id, app_id, outcome] {
        if (auto host = weak.lock(); host && host->launch_authorized_) {
          host->writer_->FrameJson({{V("kind"), V("launch-result")}, {V("id"), EncodableValue(id)},
                                    {V("appId"), EncodableValue(app_id)}, {V("ok"), EncodableValue(outcome.error.empty())},
                                    {V("status"), EncodableValue(outcome.status)}, {V("error"), EncodableValue(outcome.error)}});
        }
      });
    }).detach();
  } else if (kind == "clipboard") {
    if (const auto* clip = json::Map(event, "clip"); clip && clipboard_allowed_) Clipboard(*clip);
  } else if (kind == "clipboard-v2") {
    if (const auto* clip = json::Map(event, "richClip"); clip && clipboard_allowed_) {
      const auto body = json::Stringify(EncodableValue(remote_clipboard::Reply(*clip)));
      writer_->Frame(channel_internal::kClipboardRich, reinterpret_cast<const uint8_t*>(body.data()), body.size());
    }
  } else if (kind == "route-release") {
    lane_->Release();
    const std::string id = json::Str(event, "id");
    if (!id.empty()) writer_->FrameJson({{V("kind"), V("route-released")}, {V("id"), EncodableValue(id)}});
  } else if (kind == "error") {
    Emit({{V("kind"), V("error")}, {V("error"), EncodableValue(json::Str(event, "error"))}});
  }
}

void HostSession::PrepareCapture(const EncodableMap& event) {
  prepare_event_ = event;
  if (opening_desk_ || stopping_for_codec_) return;
  if (streamer_) {
    stopping_for_codec_ = true;
    StopCapture(0, [this] {
      stopping_for_codec_ = false;
      StartPreparedCapture();
    });
    return;
  }
  StartPreparedCapture();
}

void HostSession::StartPreparedCapture() {
  const auto event = prepare_event_;
  if (json::Str(event, "mode") == "control" && !control_granted_) {
    Finish("Desktop helper control was not approved");
    return;
  }
  if (!second_display_.empty() && !desk_tried_) {
    CreateExtension();
    return;
  }
  if (!desk_tried_) {
    // The desktop helper (lock screen, UAC) when the OpenRemote service is
    // installed; asking takes a moment, so not on this thread.
    desk_tried_ = true;
    opening_desk_ = true;
    std::weak_ptr<HostSession> weak = shared_from_this();
    std::weak_ptr<PipeWriter> writer = writer_;
    // A headless desktop cannot reload its only active adapter mid-session.
    // Reserve the other connectors now, leaving just the primary path active.
    std::thread([weak, writer, event, desk_checked = desk_checked_] {
      std::optional<virtual_display::Screen> initial;
      {
        std::lock_guard<std::mutex> lock(virtual_topology);
        const auto session = weak.lock();
        if (!session || session->closed_) return;
        if (virtual_topology_owner != nullptr) {
          OnMain([weak] {
            if (const auto active = weak.lock()) active->Finish("Another remote desktop session is still closing");
          });
          return;
        }
        // A disconnected monitor or a corrupt journal may never recover.
        // Replace the stale value only after a fresh, complete CCD read.
        if (!virtual_display::RecoverDesktop(CloseManagedScreens))
          RemoteLog("rebasing stale display snapshot on current desktop");
        if (!virtual_display::SaveDesktop()) {
          OnMain([weak] {
            if (const auto active = weak.lock()) active->Finish("Cannot snapshot or restore the desktop");
          });
          return;
        }
        virtual_topology_owner = session.get();
        if (virtual_display::AnyPhysicalScreen()) {
          initial = virtual_display::PreferredPhysicalScreen();
        }
        if (!initial && virtual_display::Installed()) {
          const auto existing = virtual_display::Device();
          if (!existing.empty()) initial = virtual_display::FindScreen(existing);
          if (!initial) {
            // Reserve connectors while the driver is off. Later additions must
            // not restart the only adapter keeping this desktop alive.
            initial = virtual_display::OpenScreen(
                std::clamp(static_cast<int>(json::Num(event, "width", 1920)), 640, 7680),
                std::clamp(static_cast<int>(json::Num(event, "height", 1080)), 480, 4320), true);
          }
        }
      }
      auto link = desk_checked ? nullptr : OpenDesk(writer, json::Str(event, "mode") == "control");
      OnMain([weak, link, initial, desk_checked] {
        auto self = weak.lock();
        if (!self || self->closed_) return;
        self->opening_desk_ = false;
        if (initial) {
          self->show_managed_screens_ = initial->managed || !virtual_display::Device().empty();
          self->format_.display = initial->device;
        }
        if (!desk_checked) self->desk_ = link;
        self->StartPreparedCapture();
      });
    }).detach();
    return;
  }
  if (desk_ && desk_->Control() != (json::Str(event, "mode") == "control")) {
    Finish("Desktop helper permission changed. Reconnect to request access again.");
    return;
  }
  if (desk_ && !desk_->IsOpen()) {
    Finish("The desktop helper disconnected");
    return;
  }
  if (const auto screen = virtual_display::FindScreen(format_.display)) virtual_on_ = screen->managed;
  mode_ = json::Str(event, "mode", "view");
  format_.limit_width = static_cast<int>(json::Num(event, "width", 1920));
  format_.limit_height = static_cast<int>(json::Num(event, "height", 1080));
  if (!second_display_.empty() && json::Num(second_display_, "height") > json::Num(second_display_, "width")) {
    std::swap(format_.limit_width, format_.limit_height);
  }
  format_.require_extended_display = !second_display_.empty();
  format_.prefer_dxgi = format_.require_extended_display;
  format_.fps = static_cast<int>(json::Num(event, "fps", 30));
  bitrate_ = static_cast<int>(json::Num(event, "bitrate", 2000000));
  const auto codec = json::Str(event, "codec");
  const auto id = json::Str(event, "id");
  format_.hevc = codec == "h265" || codec == "h265-444" || codec == "h265-hdr";
  format_.av1 = codec == "av1";
  format_.color = codec == "h265-444" ? 1 : codec == "h265-hdr" ? 2 : 0;
  std::weak_ptr<HostSession> weak = shared_from_this();
  Capture(
      [weak, id, codec](int, int) {
        if (auto self = weak.lock()) {
          self->writer_->FrameJson({{V("kind"), V("video-prepared")}, {V("id"), EncodableValue(id)},
                                    {V("codec"), EncodableValue(codec)}});
        }
      },
      [weak, id, codec](const std::string& error) {
        if (auto self = weak.lock()) {
          if (self->prepare_event_.empty()) {
            self->Finish(error);
          } else {
            self->writer_->FrameJson({{V("kind"), V("video-prepare-failed")}, {V("id"), EncodableValue(id)},
                                      {V("codec"), EncodableValue(codec)}, {V("error"), EncodableValue(error)}});
          }
        }
      });
}

void HostSession::CreateExtension() {
  desk_tried_ = opening_desk_ = true;
  const int width = static_cast<int>(json::Num(second_display_, "width"));
  const int height = static_cast<int>(json::Num(second_display_, "height"));
  std::thread([weak = weak_from_this(), width, height] {
    std::wstring device;
    {
      std::lock_guard<std::mutex> lock(virtual_topology);
      const auto self = weak.lock();
      if (!self || self->closed_) return;
      if (virtual_topology_owner == nullptr) {
        virtual_topology_owner = self.get();
        const auto screen = virtual_display::OpenSecondScreen(width, height, &self->second_display_provisioned_);
        if (screen) {
          self->second_display_device_ = screen->device;
          if (!screen->primary && virtual_display::SetSize(screen->device, width, height) &&
              virtual_display::PlaceSecondScreenOnRight(screen->device)) device = screen->device;
        }
      }
    }
    OnMain([weak, device] {
      const auto self = weak.lock();
      if (!self || self->closed_) return;
      self->opening_desk_ = false;
      if (device.empty()) {
        self->Finish("second-display-create-failed");
        return;
      }
      self->format_.display = device;
      self->StartPreparedCapture();
    });
  }).detach();
}

void HostSession::ActivateCapture(const EncodableMap& event) {
  if (!streamer_) {
    Finish("The prepared desktop capture is unavailable");
    return;
  }
  prepare_event_.clear();
  bitrate_ = static_cast<int>(json::Num(event, "bitrate", bitrate_));
  streamer_->SetBitrate(bitrate_);
  launch_authorized_ = mode_ == "control";
  if (json::Bool(event, "audio") && !audio_) {
    std::weak_ptr<PipeWriter> sound_writer = writer_;
    audio_ = std::make_unique<SystemAudioCapture>([sound_writer](const uint8_t* data, size_t size) {
      if (auto w = sound_writer.lock()) w->Frame(kAudio, data, size);
    });
  }
  if (mode_ == "control" || mode_ == "second-display") lane_->Enable(true);
  Emit({{V("kind"), V("connected")}, {V("mode"), EncodableValue(mode_)}});
  if (!second_display_.empty()) {
    writer_->FrameJson(FormatState("quality-ready", size_.first, size_.second));
    return;
  }
  StartControls();
  AnnounceDisplays();
  auto state = FormatState("quality-ready", size_.first, size_.second);
  for (auto& [k, v] : ModeState()) state[k] = v;
  state[V("videoFormat")] = EncodableValue(true);
  writer_->FrameJson(state);
}

void HostSession::StartControls() {
  if (controls_) return;
  std::weak_ptr<PipeWriter> writer = writer_;
  controls_ = std::make_unique<HostSessionControls>(privacy_default_ && mode_ == "control", lock_default_,
                                                    desk_ && desk_->Control(),
                                                    [writer](EncodableMap message) {
                                                      if (auto w = writer.lock()) w->FrameJson(message);
                                                    });
  if (virtual_display::Installed()) {
    std::weak_ptr<HostSession> weak = shared_from_this();
    controls_->SetVirtualDisplay(virtual_on_);
    controls_->SetVirtualDisplaySwitch([weak](bool on, std::function<void(bool)> done) {
      if (auto self = weak.lock()) self->SwitchVirtualDisplay(on, std::move(done));
    });
  }
  controls_->Start();
  // Report volume changes made here, about once a second.
  std::weak_ptr<HostSession> weak = shared_from_this();
  std::thread([weak] {
    while (true) {
      ::Sleep(1500);
      auto self = weak.lock();
      if (!self || self->closed_) return;
      self.reset();
      OnMain([weak] {
        auto self = weak.lock();
        if (self && !self->closed_ && self->controls_) {
          if (!self->changing_display_ && self->desk_ && !self->desk_->IsOpen()) {
            self->Finish("The desktop helper disconnected");
            return;
          }
          self->controls_->Tick();
          if (!self->changing_display_ && self->streamer_) self->AnnounceDisplays();
        }
      });
    }
  }).detach();
}

void HostSession::Capture(std::function<void(int, int)> started, std::function<void(std::string)> failed) {
  CaptureFormat format = format_;
  RECT target_bounds{};
  if (virtual_display::Bounds(format.display, &target_bounds)) {
    const bool screen_portrait = (target_bounds.bottom - target_bounds.top) > (target_bounds.right - target_bounds.left);
    if (screen_portrait && format.limit_width > format.limit_height) {
      std::swap(format.limit_width, format.limit_height);
    } else if (!screen_portrait && format.limit_height > format.limit_width) {
      std::swap(format.limit_width, format.limit_height);
    }
  }
  lane_->SetDisplay(format.display, format.require_extended_display);
  format.bitrate = bitrate_;
  std::weak_ptr<HostSession> weak = shared_from_this();
  std::weak_ptr<PipeWriter> writer = writer_;
  auto generation = ++generation_;
  auto on_started = [weak, generation, started](int width, int height) {
    OnMain([weak, generation, started, width, height] {
      auto self = weak.lock();
      if (!self || self->closed_ || self->generation_ != generation) return;
      self->size_ = {width, height};
      started(width, height);
    });
  };
  auto on_failed = [weak, generation, failed](std::string error) {
    OnMain([weak, generation, failed, error] {
      auto self = weak.lock();
      if (!self || self->closed_ || self->generation_ != generation) return;
      failed(error);
    });
  };
  struct TelemetrySource {
    std::mutex mutex;
    std::weak_ptr<HostCapture> capture;
  };
  auto telemetry_source = std::make_shared<TelemetrySource>();
  // Per-frame timing for the viewer's 帧延迟 line (capture thread; the
  // writer is thread-safe).
  auto on_stats = [writer, telemetry_source](std::optional<double> capture_ms, double encode_ms, const char* source,
                                             std::optional<double> present_fps) {
    auto w = writer.lock();
    if (!w) return;
    EncodableMap stats{{V("kind"), V("frame-stats")}};
    if (encode_ms > 0) stats[V("encodeMs")] = EncodableValue(encode_ms);
    if (capture_ms) {
      stats[V("captureMs")] = EncodableValue(*capture_ms);
      stats[V("captureSource")] = EncodableValue(source);
    }
    if (present_fps) {
      stats[V("presentFps")] = EncodableValue(*present_fps);
    }
    std::shared_ptr<HostCapture> active;
    {
      std::lock_guard<std::mutex> lock(telemetry_source->mutex);
      active = telemetry_source->capture.lock();
    }
    if (active) {
      const EncoderTelemetry tel = active->encoder_telemetry();
      if (!tel.encoder.empty()) stats[V("encoder")] = EncodableValue(tel.encoder);
      if (!tel.backend.empty()) stats[V("encoderBackend")] = EncodableValue(tel.backend);
      if (tel.fallback) stats[V("encoderFallback")] = EncodableValue(true);
      if (!tel.fallback_reason.empty()) stats[V("encoderFallbackReason")] = EncodableValue(tel.fallback_reason);
      if (!tel.gpu_name.empty()) stats[V("gpuName")] = EncodableValue(tel.gpu_name);
      if (!tel.gpu_driver.empty()) stats[V("gpuDriverVersion")] = EncodableValue(tel.gpu_driver);
    }
    w->FrameJson(stats);
  };
  auto on_pipeline = [weak, generation](std::string encoder, std::string capture) {
    OnMain([weak, generation, encoder = std::move(encoder), capture = std::move(capture)] {
      auto self = weak.lock();
      if (!self || self->closed_ || self->generation_ != generation || !self->prepare_event_.empty()) return;
      EncodableMap state{{V("kind"), V("capture-state")}};
      if (!encoder.empty()) state[V("encoder")] = EncodableValue(encoder);
      if (!capture.empty()) state[V("capture")] = EncodableValue(capture);
      if (self->streamer_) {
        const EncoderTelemetry tel = self->streamer_->encoder_telemetry();
        if (!tel.backend.empty()) state[V("encoderBackend")] = EncodableValue(tel.backend);
        if (tel.fallback) state[V("encoderFallback")] = EncodableValue(true);
        if (!tel.fallback_reason.empty()) state[V("encoderFallbackReason")] = EncodableValue(tel.fallback_reason);
        if (!tel.gpu_name.empty()) state[V("gpuName")] = EncodableValue(tel.gpu_name);
        if (!tel.gpu_driver.empty()) state[V("gpuDriverVersion")] = EncodableValue(tel.gpu_driver);
      }
      if (state.size() > 1) self->writer_->FrameJson(state);
    });
  };
  // The legacy SYSTEM helper can capture the primary screen only. Keep it
  // for that screen and pair local input with local capture on other screens.
  if (desk_ && !desk_->SupportsDisplayTarget() && !format.display.empty()) {
    if (const auto screen = virtual_display::FindScreen(format.display); screen && screen->primary) {
      format.display.clear();
    }
  }
  if (desk_ && (format.display.empty() || desk_->SupportsDisplayTarget())) {
    if (format.color && !desk_->SupportsColor()) {
      on_failed("The installed desktop helper does not support these color formats");
      return;
    }
    if (format.av1 && !desk_->SupportsAv1()) {
      on_failed("The installed desktop helper does not support AV1");
      return;
    }
    desk_->SetDesktopHandler([wc = window_capture_](const std::string& name) {
      if (wc) wc->SetSecureDesktop(!name.empty() && name != "Default");
    });
    lane_->SetForward([link = desk_](const EncodableMap& input) {
      if (json::Str(input, "kind") == "release") {
        link->Send({{V("kind"), V("release")}});
      } else {
        link->Send({{V("kind"), V("input")}, {V("input"), EncodableValue(input)}});
      }
    }, desk_->SupportsWindowTarget());
    streamer_ = std::make_shared<DeskCapture>(desk_, format, remote_cursor_ && !cursor_overlay_active_,
                                             generation, on_started, on_failed, on_stats, on_pipeline);
    {
      std::lock_guard<std::mutex> lock(telemetry_source->mutex);
      telemetry_source->capture = streamer_;
    }
    if (video_paused_) streamer_->SetVideoPaused(true);
    return;
  }
  lane_->SetForward(nullptr);
  auto local = std::make_shared<ScreenStreamer>(
      format, remote_cursor_ && !cursor_overlay_active_,
      [writer, video_kind = format.av1 ? kVideoAV1 : kVideo](const uint8_t* data, size_t size) {
        auto w = writer.lock();
        return w && w->Frame(video_kind, data, size);
      },
      on_started, on_failed,
      [on_pipeline](const std::string& encoder, const std::string& capture) { on_pipeline(encoder, capture); });
  local->SetStats(on_stats);
  streamer_ = std::make_shared<LocalCapture>(local);
  {
    std::lock_guard<std::mutex> lock(telemetry_source->mutex);
    telemetry_source->capture = streamer_;
  }
  if (video_paused_) streamer_->SetVideoPaused(true);
}

void HostSession::StopCapture(int delay_ms, std::function<void()> next) {
  auto old = std::move(streamer_);
  ++generation_;
  std::weak_ptr<HostSession> weak = shared_from_this();
  const auto prior_stop = capture_stop_;
  const auto stopped = std::make_shared<std::promise<void>>();
  capture_stop_ = stopped->get_future().share();
  std::thread([old, delay_ms, weak, next, prior_stop, stopped]() mutable {
    if (prior_stop.valid()) prior_stop.wait();
    if (old) old->Stop();
    old.reset();
    stopped->set_value();
    if (delay_ms > 0) ::Sleep(delay_ms);
    OnMain([weak, next] {
      auto self = weak.lock();
      if (self && !self->closed_) next();
    });
  }).detach();
}

EncodableMap HostSession::FormatState(const char* kind, int width, int height) const {
  EncodableMap state{{V("kind"), V(kind)},
                     {V("limitWidth"), EncodableValue(format_.limit_width)},
                     {V("limitHeight"), EncodableValue(format_.limit_height)},
                     {V("width"), EncodableValue(width)},
                     {V("height"), EncodableValue(height)},
                     {V("fps"), EncodableValue(format_.fps)},
                     {V("captureFlow"), EncodableValue(streamer_ && streamer_->SupportsCaptureFlow())},
                     {V("maxBitrate"), EncodableValue(streamer_ ? streamer_->MaxBitrate() : kDefaultVideoBitrate)},
                     {V("encoder"), EncodableValue(streamer_ ? streamer_->encoder_name() : std::string())},
                     {V("capture"), EncodableValue(streamer_ ? streamer_->capture_name() : std::string())}};
  if (streamer_) {
    const EncoderTelemetry tel = streamer_->encoder_telemetry();
    if (!tel.backend.empty()) state[V("encoderBackend")] = EncodableValue(tel.backend);
    if (tel.fallback) state[V("encoderFallback")] = EncodableValue(true);
    if (!tel.fallback_reason.empty()) state[V("encoderFallbackReason")] = EncodableValue(tel.fallback_reason);
    if (!tel.gpu_name.empty()) state[V("gpuName")] = EncodableValue(tel.gpu_name);
    if (!tel.gpu_driver.empty()) state[V("gpuDriverVersion")] = EncodableValue(tel.gpu_driver);
  }
  if (std::strcmp(kind, "quality-ready") == 0) {
    state[V("hostEnv")] = EncodableValue(HostEnvironmentMap());
  }
  return state;
}

EncodableMap HostSession::ModeState() const {
  std::string current;
  EncodableList modes = display_modes::List(&current, format_.display);
  return {{V("modes"), EncodableValue(modes)}, {V("mode"), EncodableValue(current)}};
}

void HostSession::AnnounceDisplays() {
  const auto current = virtual_display::FindScreen(format_.display);
  if (!current) return;
  const auto screens = SessionScreens(show_managed_screens_);
  const bool driver = virtual_display::Installed();
  const int dwm_refresh = DwmActualRefreshMilliHz();
  EncodableList displays;
  for (const auto& screen : screens) {
    const bool managed = screen.managed && driver;
    const int pixel_w = static_cast<int>(screen.rect.right - screen.rect.left);
    const int pixel_h = static_cast<int>(screen.rect.bottom - screen.rect.top);
    EncodableMap info{{V("id"), EncodableValue(screen.id)},
                      {V("name"), EncodableValue(screen.managed ? std::string("OpenRemote Virtual Display") : Utf8(screen.device))},
                      {V("primary"), EncodableValue(screen.primary)},
                      {V("canSetPrimary"), EncodableValue(mode_ == "control" && screens.size() > 1)},
                      {V("virtual"), EncodableValue(screen.virtual_screen)},
                      {V("width"), EncodableValue(pixel_w)},
                      {V("height"), EncodableValue(pixel_h)},
                      {V("pixelWidth"), EncodableValue(pixel_w)},
                      {V("pixelHeight"), EncodableValue(pixel_h)}};
    if (multiscreen_enabled_) {
      info[V("desktop")] = EncodableValue(EncodableMap{
        {V("x"), EncodableValue(static_cast<int>(screen.rect.left))},
        {V("y"), EncodableValue(static_cast<int>(screen.rect.top))},
        {V("width"), EncodableValue(pixel_w)}, {V("height"), EncodableValue(pixel_h)}});
    }
    if (const int refresh = display_modes::CurrentRefreshMilliHz(screen.device); refresh > 0)
      info[V("refreshMilliHz")] = EncodableValue(refresh);
    if (dwm_refresh > 0 && (screen.primary || screens.size() == 1))
      info[V("actualRefreshMilliHz")] = EncodableValue(dwm_refresh);
    if (!screen.virtual_screen && screen.id == current->id) {
      if (const auto mode = display_modes::Current(screen.device); !mode.empty())
        info[V("modeId")] = EncodableValue(mode);
    }
    if (managed) {
      info[V("canRemove")] = EncodableValue(screens.size() > 1);
      info[V("canResize")] = EncodableValue(true);
      if (screen.id == current->id) display_modes::AddVirtualTimings(info, screen.device);
    }
    int scale_pct = 100;
    if (!screen.virtual_screen || managed) {
      const auto scales = virtual_display::Scales(screen.device);
      if (!scales.choices.empty()) {
        EncodableList options;
        for (const int scale : scales.choices) options.emplace_back(scale);
        info[V("scale")] = EncodableValue(scales.current);
        info[V("recommendedScale")] = EncodableValue(scales.recommended);
        info[V("scales")] = EncodableValue(std::move(options));
        if (scales.current >= 100) scale_pct = scales.current;
      }
    }
    info[V("pointWidth")] = EncodableValue(static_cast<int>(std::lround(pixel_w * 100.0 / scale_pct)));
    info[V("pointHeight")] = EncodableValue(static_cast<int>(std::lround(pixel_h * 100.0 / scale_pct)));
    info[V("hiDPI")] = EncodableValue(scale_pct > 100);
    displays.emplace_back(std::move(info));
    if (displays.size() == 32) break;
  }
  EncodableMap state{{V("kind"), V("display-list")},
                     {V("version"), EncodableValue(1)},
                     {V("current"), EncodableValue(current->id)},
                     {V("maxVirtual"), EncodableValue(mode_ == "control" && driver ? virtual_display::Capacity() : 0)},
                     {V("displays"), EncodableValue(std::move(displays))}};
  const std::string encoded = json::Stringify(EncodableValue(state));
  if (encoded != reported_displays_) {
    writer_->FrameJson(state);
    reported_displays_ = encoded;
  }
}

bool HostSession::RestorePrimary(const std::wstring& excluded) {
  if (!original_primary_) return true;
  if (*original_primary_ != excluded) {
    const auto original = virtual_display::FindScreen(*original_primary_);
    if (original && !original->managed) return virtual_display::SetPrimary(original->device);
  }
  if (const auto physical = virtual_display::PreferredPhysicalScreen())
    return virtual_display::SetPrimary(physical->device);
  if (!excluded.empty()) {
    if (const auto remaining = FallbackScreen(excluded, show_managed_screens_))
      return virtual_display::SetPrimary(remaining->device);
  }
  return true;
}

void HostSession::ChangeDisplay(const std::string& operation, const EncodableMap& event,
                                std::function<void(bool)> done) {
  const std::string id = json::Str(event, "id");
  const std::string target_id = json::Str(event, "display");
  const auto current = virtual_display::FindScreen(format_.display);
  const auto screens = SessionScreens(show_managed_screens_);
  const auto target = std::find_if(screens.begin(), screens.end(), [&](const auto& screen) {
    return screen.id == target_id;
  });
  const int width = static_cast<int>(json::Num(event, "width"));
  const int height = static_cast<int>(json::Num(event, "height"));
  int scale = static_cast<int>(json::Num(event, "scale"));
  if (scale == 0) scale = static_cast<int>(json::Num(event, "systemScale"));
  const int refresh_millihz = static_cast<int>(json::Num(event, "refreshMilliHz"));
  RemoteLog(("display request " + operation + " " + id + " " + std::to_string(width) + "x" + std::to_string(height) + " scale=" + std::to_string(scale) + " rate=" + std::to_string(refresh_millihz)).c_str());
  auto reject = [&](const char* error) {
    RemoteLog(error);
    if (!id.empty()) {
      writer_->FrameJson({{V("kind"), V("display-rejected")}, {V("id"), EncodableValue(id)}, {V("error"), V(error)}});
    }
    if (done) done(virtual_on_);
  };

  const bool add = operation == "display-add", select = operation == "display-set";
  if (!streamer_ || changing_display_ || !current || (!select && mode_ != "control" && !id.empty())) {
    return reject("Screen is unavailable or another change is in progress");
  }
  const bool remove = operation == "display-remove";
  if (!add && (target == screens.end() || (remove && !target->managed))) {
    return reject("The selected screen is unavailable");
  }
  if (operation == "display-primary" && (current->id != target_id || target->primary || screens.size() < 2)) {
    return reject("Select a non-primary display first");
  }
  if ((add || remove) && !virtual_display::Installed()) return reject("Install the virtual display driver first");
  if (operation == "display-remove" && screens.size() < 2) return reject("At least one usable display must remain");
  if (refresh_millihz != 0 &&
      (operation != "display-config" || width < 320 || width > 16384 || height < 240 || height > 16384 ||
       scale != 0 || refresh_millihz < 1000 || refresh_millihz > 1000000)) {
    return reject("Invalid virtual display mode");
  }
  if (operation == "display-config") {
    if (current->id != target_id) return reject("Select the display before configuring it");
    if (!target->managed) {
      if (target->virtual_screen || width != 0 || height != 0 || scale == 0)
        return reject("This display cannot be configured");
      const int original = virtual_display::Scales(target->device).current;
      if (original == 0) return reject("This display does not offer scaling options");
    }
  }
  if (!id.empty()) managed_displays_ = true;
  const bool show_managed = show_managed_screens_;
  const std::wstring device = add ? std::wstring{} : target->device;
  const std::wstring previous_target = format_.display;
  changing_display_ = true;
  lane_->Release();
  std::weak_ptr<HostSession> weak = shared_from_this();
  auto change_capture = [weak, operation, id, device, previous_target, current = *current, show_managed,
                         width, height, scale, refresh_millihz, done] {
    std::thread([weak, operation, id, device, previous_target, current, show_managed, width, height, scale,
                 refresh_millihz, done] {
      RemoteLog("display capture stopped");
      std::wstring next = previous_target, added, affected = device;
      std::wstring rollback_primary;
      std::string error, rollback_mode;
      int rollback_refresh = 0;
      auto before_reload = [] {
        if (virtual_display::AnyPhysicalScreen() && !virtual_display::Device().empty()) ::DwmFlush();
      };
      {
        std::lock_guard<std::mutex> lock(virtual_topology);
        auto self = weak.lock();
        if (!self || self->closed_) return;
        if (operation == "display-set") {
          next = device;
        } else if (operation == "display-add") {
          auto output = virtual_display::AddScreenWithMode(width, height, scale, !virtual_display::AnyPhysicalScreen(),
                                                           &affected, before_reload);
          if (output) {
            next = added = output->device;
          } else {
            if (!virtual_display::FindScreen(next)) {
              if (const auto fallback = FallbackScreen(L"", show_managed)) next = fallback->device;
              else if (const auto primary = virtual_display::FindScreen(L"")) next = primary->device;
            }
            if (error.empty()) {
              error = !virtual_display::AnyPhysicalScreen()
                          ? "This custom resolution is not preloaded on a headless Windows host"
                          : "The Windows driver could not create a virtual display at this resolution";
            }
          }
        } else if (operation == "display-remove") {
          const auto alternative = FallbackScreen(device, show_managed);
          const auto removing = virtual_display::FindScreen(device);
          if (alternative && removing &&
              (!removing->primary || self->RestorePrimary(device)) &&
              virtual_display::CloseScreen(device)) {
            if (current.device == device) next = alternative->device;
            if (virtual_display::AnyPhysicalScreen() && virtual_display::Device().empty())
              virtual_display::Request(false, 0, 0, nullptr);
          } else {
            error = "Could not close the virtual display while keeping another screen";
          }
        } else if (operation == "display-primary") {
          const auto previous_primary = virtual_display::FindScreen(L"");
          if (previous_primary && virtual_display::SetPrimary(device)) {
            rollback_primary = previous_primary->device;
            if (!self->original_primary_) self->original_primary_ = rollback_primary;
          } else {
            if (previous_primary && !virtual_display::SetPrimary(previous_primary->device) && !self->original_primary_)
              self->original_primary_ = previous_primary->device;
            error = "Windows could not set the primary display";
          }
        } else if (operation == "display-config") {
          const bool have_size = width > 0 && height > 0;
          const std::string previous = have_size ? display_modes::Current(device) : std::string{};
          const int previous_refresh = have_size ? display_modes::CurrentRefreshMilliHz(device) : 0;
          const auto subject = virtual_display::FindScreen(device);
          if (!subject) {
            error = "The selected display is no longer available";
          } else if (have_size) {
            if (!virtual_display::ConfigureScreen(*subject, width, height, refresh_millihz, scale, &affected,
                                                  before_reload)) {
              if (!virtual_display::FindScreen(next)) {
                if (const auto fallback = FallbackScreen(L"", show_managed)) next = fallback->device;
                else if (const auto primary = virtual_display::FindScreen(L"")) next = primary->device;
              }
              error = !virtual_display::AnyPhysicalScreen()
                          ? "This custom resolution is not preloaded on a headless Windows host"
                          : "The Windows driver does not support this display mode";
            } else {
              next = affected;
              if (!previous.empty()) {
                rollback_mode = previous;
                rollback_refresh = previous_refresh;
              }
            }
          } else if (scale && !virtual_display::SetScale(device, scale)) {
            error = "This Windows display does not support the selected scaling";
          }
        }
      }
      RemoteLog(("display change " + operation + " result=" + error + " mode=" + display_modes::Current(next)).c_str());
      // Wait for Windows composition to catch up after a real path/mode change.
      if (operation != "display-set" && (error.empty() || next != previous_target || !added.empty())) ::Sleep(350);
      OnMain([weak, id, next, previous_target, current, added, error, rollback_mode, rollback_refresh,
              rollback_primary, operation, affected, done] {
        auto self = weak.lock();
        if (!self || self->closed_) return;
        auto complete = [weak, id, done, added](const std::string& problem, int width, int height) {
          if (auto self = weak.lock()) self->CompleteDisplayChange(id, added, problem, width, height, false, done);
        };
        self->format_.display = next;
        self->Capture(
            [complete, error](int width, int height) { complete(error, width, height); },
            [weak, current, previous_target, next, added, rollback_mode, rollback_refresh,
             rollback_primary, operation, affected, complete](const std::string& reason) {
              auto self = weak.lock();
              if (!self) return;
              if (next == previous_target && added.empty() &&
                  rollback_mode.empty() && rollback_primary.empty()) return self->Finish(reason);
              self->StopCapture(0, [weak, current, previous_target, added, rollback_mode, rollback_refresh,
                                    rollback_primary, operation, affected, complete, reason] {
                auto self = weak.lock();
                if (!self) return;
                if (!rollback_primary.empty()) {
                  bool restored;
                  {
                    std::lock_guard<std::mutex> lock(virtual_topology);
                    restored = virtual_display::SetPrimary(rollback_primary);
                  }
                  if (!restored) return self->Finish(reason);
                  ::Sleep(350);
                }
                if (!rollback_mode.empty()) {
                  bool restored;
                  {
                    std::lock_guard<std::mutex> lock(virtual_topology);
                    restored = display_modes::Apply(rollback_mode, affected.empty() ? current.device : affected, rollback_refresh);
                  }
                  if (!restored) return self->Finish(reason);
                  ::Sleep(350);
                }
                if (!added.empty()) {
                  std::lock_guard<std::mutex> lock(virtual_topology);
                  virtual_display::CloseScreen(added);
                  if (virtual_display::AnyPhysicalScreen() && virtual_display::Device().empty())
                    virtual_display::Request(false, 0, 0, nullptr);
                }
                const auto fallback = virtual_display::FindScreen(current.device);
                const auto replacement = FallbackScreen(L"", self->show_managed_screens_);
                if (!fallback && !replacement) return self->Finish(reason);
                self->format_.display = fallback ? fallback->device : replacement->device;
                self->Capture(
                    [complete, reason](int width, int height) { complete(reason, width, height); },
                    [weak](const std::string& error) { if (auto self = weak.lock()) self->Finish(error); });
              });
            });
      });
    }).detach();
  };
  auto restart = [weak, change_capture] {
    auto self = weak.lock();
    if (self && !self->closed_) self->StopCapture(0, change_capture);
  };

  auto switched_display = [weak, generation = generation_, id, device, done, restart](
                              bool switched, int width, int height) {
    OnMain([weak, generation, id, device, done, restart, switched, width, height] {
      auto self = weak.lock();
      if (!self || self->closed_ || self->generation_ != generation) return;
      if (!switched) return restart();
      self->format_.display = device;
      self->lane_->SetDisplay(device);
      self->size_ = {width, height};
      self->CompleteDisplayChange(id, {}, {}, width, height, true, done);
    });
  };
  if (select && !format_.color && streamer_->SwitchDisplay(device, switched_display)) return;
  restart();
}

void HostSession::CompleteDisplayChange(const std::string& id, const std::wstring& added, const std::string& problem,
                                        int width, int height, bool switch_keyframe,
                                        const std::function<void(bool)>& done) {
  changing_display_ = false;
  const auto screen = virtual_display::FindScreen(format_.display);
  if (!screen) return Finish("The selected desktop is no longer available");
  if (!added.empty() && problem.empty()) show_managed_screens_ = true;
  if (!switch_keyframe && virtual_display::Device().empty()) show_managed_screens_ = false;
  virtual_on_ = screen->managed;
  if (controls_) controls_->SetVirtualDisplay(virtual_on_);
  RemoteLog(("display reply " + id + " " + (problem.empty() ? "applied" : "rejected") + " " + problem + " mode=" + display_modes::Current(format_.display)).c_str());
  if (!switch_keyframe) AnnounceDisplays();
  if (!id.empty()) {
    if (problem.empty()) {
      writer_->FrameJson({{V("kind"), V("display-applied")}, {V("id"), EncodableValue(id)},
                          {V("display"), EncodableValue(screen->id)}});
    } else {
      writer_->FrameJson({{V("kind"), V("display-rejected")}, {V("id"), EncodableValue(id)},
                          {V("error"), EncodableValue(problem)}});
    }
  }
  if (switch_keyframe && streamer_) {
    // Queue the first target keyframe immediately after display-applied so
    // the agent can mark it before inventory and mode enumeration.
    streamer_->ResumeVideo();
    AnnounceDisplays();
  }
  EncodableMap mode{{V("kind"), V("mode-applied")}, {V("id"), EncodableValue(id.empty() ? "virtual-display" : id)},
                    {V("width"), EncodableValue(width)}, {V("height"), EncodableValue(height)}};
  if (streamer_) {
    if (const auto encoder = streamer_->encoder_name(); !encoder.empty()) mode[V("encoder")] = EncodableValue(encoder);
    if (const auto capture = streamer_->capture_name(); !capture.empty()) mode[V("capture")] = EncodableValue(capture);
  }
  for (auto& [k, v] : ModeState()) mode[k] = v;
  writer_->FrameJson(mode);
  if (!switch_keyframe && streamer_) streamer_->RequestKeyframe();
  if (done && controls_) done(virtual_on_);
}

void HostSession::SwitchVirtualDisplay(bool on, std::function<void(bool)> done) {
  if (managed_displays_ || changing_display_ || on == virtual_on_) return done(virtual_on_);
  if (on) {
    ChangeDisplay("display-add", {{V("width"), EncodableValue(format_.limit_width)},
                                  {V("height"), EncodableValue(format_.limit_height)}}, std::move(done));
    return;
  }
  const auto current = virtual_display::FindScreen(format_.display);
  if (!current || !current->managed) return done(virtual_on_);
  ChangeDisplay("display-remove", {{V("display"), EncodableValue(current->id)}}, std::move(done));
}

void HostSession::Emit(EncodableMap event) { sink_(std::move(event)); }

void HostSession::Finish(const std::string& error) {
  if (ended_) return;
  launch_authorized_ = false;
  if (!closed_) {
    if (!error.empty() && second_display_.empty() && !reader_done_ && writer_) {
      recycling_ = true;
      writer_->FrameJson({{V("kind"), V("end-session")}, {V("error"), EncodableValue(error)}});
    }
    closed_ = true;
    StopMicrophone();
    StopCursorStream();
    if (!error.empty()) {
      RemoteLog(("finish: " + error).c_str());
      Emit({{V("kind"), V("error")}, {V("error"), EncodableValue(error)}});
    }
    lane_->Enable(false);
    if (auto controls = std::move(controls_)) controls->Finish();
    audio_.reset();
    multiscreen_.reset();
    if (window_capture_) window_capture_->StopAll();
    lane_->SetForward(nullptr);
    auto desk = std::move(desk_);
    ++generation_;
    auto old = std::move(streamer_);
    if (desk_tried_) {
      cleaning_displays_ = true;
      std::thread([self = shared_from_this(), desk, old, prior_stop = capture_stop_]() {
        if (prior_stop.valid()) prior_stop.wait();
        if (old) old->Stop();
        const bool drained = !desk || !desk->SupportsCaptureDrain() || desk->DrainCaptures();
        if (desk) desk->Close();
        bool displays_clean = drained;
        {
          std::lock_guard<std::mutex> lock(virtual_topology);
          if (virtual_topology_owner == self.get() && !self->second_display_.empty()) {
            if (!virtual_display::CloseSecondScreen(self->second_display_device_, self->second_display_provisioned_)) {
              OnMain([self] {
                self->Emit({{V("kind"), V("error")}, {V("error"), V("second-display-cleanup-failed")}});
              });
            }
            virtual_topology_owner = nullptr;
          } else if (virtual_topology_owner == self.get()) {
            if (!drained) RemoteLog("capture drain timed out during display cleanup");
            if (!virtual_display::RecoverDesktop(CloseManagedScreens)) {
              displays_clean = false;
              RemoteLog("display recovery pending, retaining the pre-session snapshot");
            }
            virtual_topology_owner = nullptr;
          }
        }
        OnMain([self, displays_clean] {
          if (!displays_clean) self->recycling_ = false;
          self->cleaning_displays_ = false;
          self->Finish({});
        });
      }).detach();
    }
  }
  if (recycling_) {
    // Local stop and remote disconnect can arrive in either order.
    if (cleaning_displays_ || !output_parked_) return;
    auto next = std::make_shared<HostSession>(sink_, privacy_default_, lock_default_);
    next->replace = replace;
    next->process_ = process_;
    process_ = {};
    output_parked_ = false;
    next->writer_ = writer_->Successor();
    ended_ = true;
    replace(next);
    Emit({{V("kind"), V("session-ended")}});
    next->StartReader();
    next->writer_->FrameJson({{V("kind"), V("host-clean")}});
    return;
  }
  if (output_parked_) {
    ::CloseHandle(process_.output);
    output_parked_ = false;
  }
  if (!terminating_) {
    terminating_ = true;
    if (writer_) writer_->Close();
    if (process_.process) TerminateLater(process_.process, 2000);
  }
  // `ended` once the agent is gone (the reader saw its stdout close).
  if (!reader_done_ || cleaning_displays_ || ended_) return;
  ended_ = true;
  Emit({{V("kind"), V("ended")}});
}

}  // namespace openremote_native
