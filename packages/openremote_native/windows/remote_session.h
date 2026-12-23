// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// The host side of a session's privacy screen, lock-on-end and sound
// (hostio.SessionSettings) on Windows.
#ifndef OPENREMOTE_NATIVE_REMOTE_SESSION_H_
#define OPENREMOTE_NATIVE_REMOTE_SESSION_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <endpointvolume.h>
#include <mmdeviceapi.h>

#include <flutter/encodable_value.h>

#include "remote_sas.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <functional>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "remote_json.h"
#include "remote_display.h"

namespace openremote_native {

// Marks SendInput events we inject for the viewer (dwExtraInfo), so the
// privacy screen's hooks let them through and drop the local ones.
constexpr ULONG_PTR kInjectedInput = 0x4F524952;  // "ORIR"

// 防窥模式: one cover window per monitor above everything (left out of
// screen capture with WDA_EXCLUDEFROMCAPTURE, and click-through), and
// low-level hooks that drop the local keyboard and mouse. Black: opaque;
// blur: a dark veil (Windows has no full-screen blur for other apps'
// content that still lets clicks through). Releases pass so nothing stays
// held. Runs on its own thread with a message loop.
class PrivacyCurtain {
 public:
  PrivacyCurtain() = default;
  ~PrivacyCurtain() { Set(""); }
  PrivacyCurtain(const PrivacyCurtain&) = delete;
  PrivacyCurtain& operator=(const PrivacyCurtain&) = delete;

  // "black", "blur" or "" (off).
  void Set(const std::string& style) {
    if (style == style_) return;
    Stop();
    style_ = style;
    if (style.empty()) return;
    std::mutex m;
    std::condition_variable ready;
    bool started = false;
    thread_ = std::thread([this, style, &m, &ready, &started] {
      thread_id_ = ::GetCurrentThreadId();
      Run(style, [&] {
        std::lock_guard<std::mutex> lock(m);
        started = true;
        ready.notify_one();
      });
    });
    std::unique_lock<std::mutex> lock(m);
    ready.wait_for(lock, std::chrono::seconds(3), [&] { return started; });
  }

  const std::string& style() const { return style_; }

 private:
  void Stop() {
    if (thread_.joinable()) {
      ::PostThreadMessageW(thread_id_, WM_QUIT, 0, 0);
      thread_.join();
    }
    thread_id_ = 0;
  }

  static LRESULT CALLBACK Keyboard(int code, WPARAM wparam, LPARAM lparam) {
    if (code == HC_ACTION) {
      const auto* k = reinterpret_cast<const KBDLLHOOKSTRUCT*>(lparam);
      const bool ours = (k->flags & LLKHF_INJECTED) && k->dwExtraInfo == kInjectedInput;
      const bool release = wparam == WM_KEYUP || wparam == WM_SYSKEYUP;
      if (!ours && !release) return 1;
    }
    return ::CallNextHookEx(nullptr, code, wparam, lparam);
  }

  static LRESULT CALLBACK Mouse(int code, WPARAM wparam, LPARAM lparam) {
    if (code == HC_ACTION) {
      const auto* m = reinterpret_cast<const MSLLHOOKSTRUCT*>(lparam);
      const bool ours = (m->flags & LLMHF_INJECTED) && m->dwExtraInfo == kInjectedInput;
      const bool release =
          wparam == WM_LBUTTONUP || wparam == WM_RBUTTONUP || wparam == WM_MBUTTONUP || wparam == WM_XBUTTONUP;
      if (!ours && !release) return 1;
    }
    return ::CallNextHookEx(nullptr, code, wparam, lparam);
  }

  static LRESULT CALLBACK CoverProc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
    switch (msg) {
      case WM_NCHITTEST:
        return HTTRANSPARENT;
      case WM_MOUSEACTIVATE:
        return MA_NOACTIVATE;
      case WM_ERASEBKGND: {
        RECT r;
        ::GetClientRect(hwnd, &r);
        const auto brush = reinterpret_cast<HBRUSH>(::GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        ::FillRect(reinterpret_cast<HDC>(wparam), &r, brush ? brush : static_cast<HBRUSH>(::GetStockObject(BLACK_BRUSH)));
        return 1;
      }
    }
    return ::DefWindowProcW(hwnd, msg, wparam, lparam);
  }

  struct Covers {
    std::vector<HWND> windows;
    std::vector<RECT> rects;
  };

  static BOOL CALLBACK Monitor(HMONITOR monitor, HDC, LPRECT rect, LPARAM data) {
    MONITORINFOEXW info{};
    info.cbSize = sizeof(info);
    if (::GetMonitorInfoW(monitor, &info) && virtual_display::IsVirtualDevice(info.szDevice, false)) return TRUE;
    reinterpret_cast<std::vector<RECT>*>(data)->push_back(*rect);
    return TRUE;
  }

  void Run(const std::string& style, std::function<void()> started) {
    HINSTANCE instance = ::GetModuleHandleW(nullptr);
    static const wchar_t* kClass = L"OpenRemotePrivacyCover";
    WNDCLASSW wc{};
    wc.lpfnWndProc = CoverProc;
    wc.hInstance = instance;
    wc.lpszClassName = kClass;
    wc.hCursor = nullptr;
    ::RegisterClassW(&wc);  // Fails harmlessly when already registered.
    const bool blur = style == "blur";
    HBRUSH brush = ::CreateSolidBrush(blur ? RGB(28, 30, 34) : RGB(0, 0, 0));
    Covers covers;
    auto place = [&] {
      std::vector<RECT> rects;
      ::EnumDisplayMonitors(nullptr, nullptr, Monitor, reinterpret_cast<LPARAM>(&rects));
      const bool same = rects.size() == covers.rects.size() &&
                        std::equal(rects.begin(), rects.end(), covers.rects.begin(), [](const RECT& a, const RECT& b) {
                          return a.left == b.left && a.top == b.top && a.right == b.right && a.bottom == b.bottom;
                        });
      if (!same) {
        for (HWND w : covers.windows) ::DestroyWindow(w);
        covers.windows.clear();
        covers.rects = rects;
        for (const RECT& r : rects) {
          HWND w = ::CreateWindowExW(
              WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED | WS_EX_TRANSPARENT, kClass,
              L"OpenRemote", WS_POPUP, r.left, r.top, r.right - r.left, r.bottom - r.top, nullptr, nullptr, instance,
              nullptr);
          if (!w) continue;
          ::SetWindowLongPtrW(w, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(brush));
          ::SetLayeredWindowAttributes(w, 0, blur ? 236 : 255, LWA_ALPHA);
          // WDA_EXCLUDEFROMCAPTURE (Windows 10 2004+); older systems would
          // capture it black, so fall back to monitor-only hiding there.
          if (!::SetWindowDisplayAffinity(w, 0x11)) ::SetWindowDisplayAffinity(w, WDA_MONITOR);
          ::ShowWindow(w, SW_SHOWNOACTIVATE);
          covers.windows.push_back(w);
        }
      }
      for (HWND w : covers.windows) {
        ::SetWindowPos(w, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
      }
    };
    place();
    HHOOK keyboard = ::SetWindowsHookExW(WH_KEYBOARD_LL, Keyboard, instance, 0);
    HHOOK mouse = ::SetWindowsHookExW(WH_MOUSE_LL, Mouse, instance, 0);
    const UINT_PTR timer = ::SetTimer(nullptr, 0, 1000, nullptr);
    started();
    MSG msg;
    while (::GetMessageW(&msg, nullptr, 0, 0) > 0) {
      if (msg.message == WM_TIMER && msg.hwnd == nullptr) {
        place();
        continue;
      }
      ::TranslateMessage(&msg);
      ::DispatchMessageW(&msg);
    }
    ::KillTimer(nullptr, timer);
    if (keyboard) ::UnhookWindowsHookEx(keyboard);
    if (mouse) ::UnhookWindowsHookEx(mouse);
    for (HWND w : covers.windows) ::DestroyWindow(w);
    ::DeleteObject(brush);
  }

  std::string style_;
  std::thread thread_;
  std::atomic<DWORD> thread_id_{0};
};

// The default playback device's volume and mute (Core Audio). Any thread
// with COM initialised.
class SystemSound {
 public:
  static IAudioEndpointVolume* Endpoint() {
    IMMDeviceEnumerator* devices = nullptr;
    if (FAILED(::CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, __uuidof(IMMDeviceEnumerator),
                                  reinterpret_cast<void**>(&devices)))) {
      return nullptr;
    }
    IMMDevice* device = nullptr;
    IAudioEndpointVolume* volume = nullptr;
    if (SUCCEEDED(devices->GetDefaultAudioEndpoint(eRender, eConsole, &device))) {
      device->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(&volume));
      device->Release();
    }
    devices->Release();
    return volume;
  }

  // 0–100, -1 without a playback device.
  static int Volume() {
    IAudioEndpointVolume* v = Endpoint();
    if (!v) return -1;
    float level = 0;
    const bool ok = SUCCEEDED(v->GetMasterVolumeLevelScalar(&level));
    v->Release();
    return ok ? static_cast<int>(std::lround(level * 100)) : -1;
  }

  static bool SetVolume(int percent) {
    IAudioEndpointVolume* v = Endpoint();
    if (!v) return false;
    const float level = static_cast<float>((std::min)((std::max)(percent, 0), 100)) / 100.0f;
    const bool ok = SUCCEEDED(v->SetMasterVolumeLevelScalar(level, nullptr));
    v->Release();
    return ok;
  }

  static std::optional<bool> Muted() {
    IAudioEndpointVolume* v = Endpoint();
    if (!v) return std::nullopt;
    BOOL muted = FALSE;
    const bool ok = SUCCEEDED(v->GetMute(&muted));
    v->Release();
    if (!ok) return std::nullopt;
    return muted != FALSE;
  }

  static bool SetMuted(bool muted) {
    IAudioEndpointVolume* v = Endpoint();
    if (!v) return false;
    const bool ok = SUCCEEDED(v->SetMute(muted, nullptr));
    v->Release();
    return ok;
  }
};

// Privacy screen, lock-on-end and sound for one session. Platform thread.
class HostSessionControls {
 public:
  using Report = std::function<void(flutter::EncodableMap)>;

  // [privacy] and [lock_on_end]: this PC's own defaults (设置 › 安全).
  HostSessionControls(bool privacy, bool lock_on_end, bool can_sas, Report report)
      : lock_on_end_(lock_on_end), can_sas_(can_sas), report_(std::move(report)) {
    muted_ = SystemSound::Muted().value_or(false);
    if (privacy) SetPrivacy("black");
  }

  flutter::EncodableMap State() const {
    using flutter::EncodableValue;
    flutter::EncodableList supports{EncodableValue("lock"), EncodableValue("lock-now"), EncodableValue("privacy"), EncodableValue("blur"), EncodableValue("relative-mouse")};
    const int volume = SystemSound::Volume();
    const auto current_muted = SystemSound::Muted();
    if (current_muted.has_value()) supports.push_back(EncodableValue("mute"));
    if (volume >= 0) supports.push_back(EncodableValue("volume"));
    if (on_virtual_display_) supports.push_back(EncodableValue("virtual-display"));
    if (can_sas_) supports.push_back(EncodableValue("sas"));
    return {{EncodableValue("privacy"), EncodableValue(privacy_)},
            {EncodableValue("lockOnEnd"), EncodableValue(lock_on_end_)},
            {EncodableValue("muted"), EncodableValue(current_muted.value_or(muted_))},
            {EncodableValue("restoreSound"), EncodableValue(restore_sound_)},
            {EncodableValue("volume"), EncodableValue(volume)},
            {EncodableValue("virtualDisplay"), EncodableValue(virtual_display_)},
            {EncodableValue("supports"), EncodableValue(supports)}};
  }

  // The session can move the capture to a virtual screen (the driver is
  // installed): [switch_to](on, done) does it and calls done(now on).
  using VirtualSwitch = std::function<void(bool on, std::function<void(bool)> done)>;
  void SetVirtualDisplaySwitch(VirtualSwitch switch_to) { on_virtual_display_ = std::move(switch_to); }
  void SetVirtualDisplay(bool on) { virtual_display_ = on; }

  // The session started: report now and whenever the sound changes here.
  void Start() {
    Send("");
    poll_ = [this] {
      auto now = State();
      if (now != last_) Send("");
    };
  }

  // Called about once a second from the session's timer.
  void Tick() {
    if (poll_) poll_();
  }

  // The viewer's set-session.
  void Apply(const flutter::EncodableMap& request, const std::string& id) {
    const std::string privacy = json::Str(request, "privacy", "off");
    if (privacy == "off" || privacy == "black" || privacy == "blur") SetPrivacy(privacy);
    lock_on_end_ = json::Bool(request, "lockOnEnd");
    restore_sound_ = json::Bool(request, "restoreSound");
    const bool want_muted = json::Bool(request, "muted");
    const bool current_muted = SystemSound::Muted().value_or(muted_);
    if (want_muted != current_muted) {
      Remember();
      if (SystemSound::SetMuted(want_muted)) muted_ = want_muted;
    } else {
      muted_ = current_muted;
    }
    if (json::Has(request, "volume")) {
      const int volume = static_cast<int>(json::Num(request, "volume", -1));
      if (volume >= 0 && volume <= 100) {
        Remember();
        SystemSound::SetVolume(volume);
      }
    }
    const bool want_virtual = json::Bool(request, "virtualDisplay");
    if (on_virtual_display_ && want_virtual != virtual_display_ && !switching_) {
      // Answered once the capture moved.
      switching_ = true;
      on_virtual_display_(want_virtual, [this, id](bool now) {
        switching_ = false;
        virtual_display_ = now;
        Send(id);
      });
      return;
    }
    Send(id);
  }

  // The session ended: lift the curtain, put the sound back, lock.
  void Finish() {
    poll_ = nullptr;
    curtain_.Set("");
    if (original_ && restore_sound_) {
      if (original_->volume >= 0) SystemSound::SetVolume(original_->volume);
      if (original_->muted.has_value()) SystemSound::SetMuted(*original_->muted);
    }
    original_.reset();
    if (lock_on_end_) ::LockWorkStation();
  }

 private:
  struct Sound {
    int volume;
    std::optional<bool> muted;
  };

  void SetPrivacy(const std::string& value) {
    privacy_ = value;
    curtain_.Set(value == "off" ? "" : value);
  }

  void Remember() {
    if (!original_) original_ = Sound{SystemSound::Volume(), SystemSound::Muted()};
  }

  void Send(const std::string& id) {
    using flutter::EncodableValue;
    last_ = State();
    flutter::EncodableMap message{{EncodableValue("kind"), EncodableValue("session-state")},
                                  {EncodableValue("session"), EncodableValue(last_)}};
    if (!id.empty()) message[EncodableValue("id")] = EncodableValue(id);
    report_(std::move(message));
  }

  PrivacyCurtain curtain_;
  std::string privacy_ = "off";
  bool lock_on_end_ = false;
  const bool can_sas_;
  bool muted_ = false;
  bool restore_sound_ = true;
  bool virtual_display_ = false;
  bool switching_ = false;
  VirtualSwitch on_virtual_display_;
  std::optional<Sound> original_;
  flutter::EncodableMap last_;
  std::function<void()> poll_;
  Report report_;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_SESSION_H_
