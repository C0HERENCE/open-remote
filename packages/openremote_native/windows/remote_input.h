// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Replays the viewer's mouse and keyboard on this PC with SendInput.
#ifndef OPENREMOTE_NATIVE_REMOTE_INPUT_H_
#define OPENREMOTE_NATIVE_REMOTE_INPUT_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <dwmapi.h>

#include <flutter/encodable_value.h>

#include <algorithm>
#include <cstdint>
#include <map>
#include <set>
#include <string>
#include <string_view>

#include "remote_json.h"
#include "remote_display.h"
#include "remote_sas.h"
#include "remote_session.h"

namespace openremote_native {

class RemoteInput {
 public:
  ~RemoteInput() { Release(); }

  void Handle(const flutter::EncodableMap& in, const std::wstring& display = {}, bool extension = false) {
    const std::string kind = json::Str(in, "kind");
    if (kind == "release") {
      Release();
      return;
    }
    if (kind == "lock-now") {
      Release();
      ::LockWorkStation();
      return;
    }
    if (kind == "sas") {
      // SAS is bound to a live control helper and sent by DeskLink only.
      return;
    }
    const uint64_t target_window = static_cast<uint64_t>(json::Num(in, "targetWindow"));
    const bool down = json::Bool(in, "down");
    if (kind == "key") {
      if (target_window != 0) FocusTargetWindow(reinterpret_cast<HWND>(static_cast<uintptr_t>(target_window)), nullptr, true);
      if (const WORD code = VirtualKey(json::Str(in, "key"))) Key(code, down);
      return;
    }
    if (kind == "text") {
      if (target_window != 0) FocusTargetWindow(reinterpret_cast<HWND>(static_cast<uintptr_t>(target_window)), nullptr, true);
      Text(json::Str(in, "text"));
      return;
    }
    if (kind == "move-relative") {
      const auto dx = static_cast<LONG>((std::clamp)(json::Num(in, "dx"), -1200.0, 1200.0));
      const auto dy = static_cast<LONG>((std::clamp)(json::Num(in, "dy"), -1200.0, 1200.0));
      if (dx || dy) Mouse(MOUSEEVENTF_MOVE, dx, dy);
      return;
    }
    if (kind != "move" && kind != "wheel" && kind != "click") return;
    if (target_window != 0) {
      HWND hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(target_window));
      RECT bounds{};
      bool have_rect = false;
      if (const auto* rect_val = json::Field(in, "windowRect")) {
        if (const auto* list = std::get_if<flutter::EncodableList>(rect_val); list && list->size() == 4) {
          auto read_coord = [](const flutter::EncodableValue& v) -> LONG {
            if (const auto* i = std::get_if<int32_t>(&v)) return static_cast<LONG>(*i);
            if (const auto* l = std::get_if<int64_t>(&v)) return static_cast<LONG>(*l);
            if (const auto* d = std::get_if<double>(&v)) return static_cast<LONG>(*d);
            return 0;
          };
          bounds = {read_coord((*list)[0]), read_coord((*list)[1]), read_coord((*list)[2]), read_coord((*list)[3])};
          have_rect = bounds.right > bounds.left && bounds.bottom > bounds.top;
        }
      }
      if (!::IsWindow(hwnd) || (!have_rect && !WindowVisibleBounds(hwnd, &bounds))) return;
      const double cx = (std::clamp)(json::Num(in, "x"), 0.0, 1.0);
      const double cy = (std::clamp)(json::Num(in, "y"), 0.0, 1.0);
      const LONG bw = bounds.right - bounds.left;
      const LONG bh = bounds.bottom - bounds.top;
      if (bw < 2 || bh < 2) return;
      POINT pt{bounds.left + static_cast<LONG>(cx * (bw - 1) + 0.5),
               bounds.top + static_cast<LONG>(cy * (bh - 1) + 0.5)};
      if (kind == "click" && down) {
        FocusTargetWindow(hwnd, &pt, false);
      }
      if (!MoveScreenPoint(pt.x, pt.y)) return;
    } else if (kind == "move" || !json::Bool(in, "atPointer")) {
      std::wstring target = display;
      const auto id = json::Str(in, "targetDisplay");
      if (!id.empty()) {
        if (extension) return;
        const auto screens = virtual_display::Screens();
        const auto screen = std::find_if(screens.begin(), screens.end(), [&](const auto& value) { return value.id == id; });
        if (screen == screens.end()) return;
        target = screen->device;
      }
      if (!MoveAbsolute(json::Num(in, "x"), json::Num(in, "y"), target, extension)) return;
    }
    if (kind == "click") Button(static_cast<int>(json::Num(in, "button")), down);
    if (kind == "wheel") {
      const int dy = static_cast<int>(json::Num(in, "dy"));
      const int dx = static_cast<int>(json::Num(in, "dx"));
      // Pixel deltas from the viewer; Windows counts 120 per notch (about 60 px).
      if (dy) Mouse(MOUSEEVENTF_WHEEL, 0, 0, static_cast<DWORD>(-dy * 2));
      if (dx) Mouse(MOUSEEVENTF_HWHEEL, 0, 0, static_cast<DWORD>(dx * 2));
    }
  }

  void Release() {
    // Ordinary keys first, then modifiers.
    const auto keys = keys_;
    for (const WORD code : keys) {
      if (!IsModifier(code)) Key(code, false);
    }
    for (const WORD code : keys) {
      if (IsModifier(code)) Key(code, false);
    }
    const auto buttons = buttons_;
    for (const int b : buttons) Button(b, false);
  }

  static bool ResizeTargetWindow(HWND hwnd, int logical_width, int logical_height) {
    if (!hwnd || !::IsWindow(hwnd)) return false;
    if (::IsIconic(hwnd) || ::IsZoomed(hwnd)) ::ShowWindow(hwnd, SW_RESTORE);
    RECT raw{}, vis{};
    if (!::GetWindowRect(hwnd, &raw)) return false;
    if (!WindowVisibleBounds(hwnd, &vis)) vis = raw;
    const int border_w = (std::max)(0L, (raw.right - raw.left) - (vis.right - vis.left));
    const int border_h = (std::max)(0L, (raw.bottom - raw.top) - (vis.bottom - vis.top));
    const UINT dpi = ::GetDpiForWindow(hwnd);
    const double scale = dpi >= 96 ? static_cast<double>(dpi) / 96.0 : 1.0;
    const int phys_w = static_cast<int>((std::clamp)(logical_width, 160, 7680) * scale + 0.5);
    const int phys_h = static_cast<int>((std::clamp)(logical_height, 120, 4320) * scale + 0.5);
    return ::SetWindowPos(hwnd, nullptr, 0, 0, phys_w + border_w, phys_h + border_h,
                          SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS) != FALSE;
  }

  static void FocusTargetWindowNow(HWND hwnd) {
    if (!hwnd || !::IsWindow(hwnd)) return;
    if (::IsIconic(hwnd)) ::ShowWindow(hwnd, SW_RESTORE);
    const HWND fg = ::GetForegroundWindow();
    if (fg == hwnd) return;
    const DWORD cur = ::GetCurrentThreadId();
    const DWORD fg_thread = fg ? ::GetWindowThreadProcessId(fg, nullptr) : 0;
    const bool attached = fg_thread && fg_thread != cur && ::AttachThreadInput(cur, fg_thread, TRUE) != FALSE;
    ::BringWindowToTop(hwnd);
    if (!::SetForegroundWindow(hwnd)) {
      ::SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
      ::SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
      ::SetForegroundWindow(hwnd);
    }
    if (attached) ::AttachThreadInput(cur, fg_thread, FALSE);
  }

 private:
  static constexpr WORD kNumpadEnter = 0x100 | VK_RETURN;

  static bool WindowVisibleBounds(HWND hwnd, RECT* out) {
    if (!hwnd || !::IsWindow(hwnd)) return false;
    if (SUCCEEDED(::DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, out, sizeof(RECT))) &&
        out->right > out->left && out->bottom > out->top) {
      return true;
    }
    return ::GetWindowRect(hwnd, out) != FALSE && out->right > out->left && out->bottom > out->top;
  }

  static bool MoveScreenPoint(LONG px, LONG py) {
    const LONG left = ::GetSystemMetrics(SM_XVIRTUALSCREEN), top = ::GetSystemMetrics(SM_YVIRTUALSCREEN);
    const LONG width = ::GetSystemMetrics(SM_CXVIRTUALSCREEN), height = ::GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if (width < 2 || height < 2) return false;
    const double vx = static_cast<double>(px - left);
    const double vy = static_cast<double>(py - top);
    return Mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                 static_cast<LONG>((vx + 0.5) * 65536.0 / width),
                 static_cast<LONG>((vy + 0.5) * 65536.0 / height));
  }

  static bool IsSameAppPopup(HWND candidate, HWND target, DWORD target_pid) {
    if (!candidate || candidate == target || !::IsWindowVisible(candidate)) return false;
    DWORD pid = 0;
    ::GetWindowThreadProcessId(candidate, &pid);
    const HWND owner = ::GetWindow(candidate, GW_OWNER);
    const HWND root_owner = ::GetAncestor(candidate, GA_ROOTOWNER);
    if (pid != target_pid && owner != target && root_owner != target) return false;
    wchar_t cls[64] = {};
    ::GetClassNameW(candidate, cls, 64);
    if (std::wstring_view(cls) == L"#32768" ||
        std::wstring_view(cls) == L"Xaml_WindowedPopupClass" ||
        std::wstring_view(cls) == L"PopupHost") {
      return true;
    }
    const LONG_PTR style = ::GetWindowLongPtrW(candidate, GWL_STYLE);
    const LONG_PTR ex = ::GetWindowLongPtrW(candidate, GWL_EXSTYLE);
    return (style & WS_POPUP) != 0 &&
           ((ex & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST)) != 0 || owner == target);
  }

  static void FocusTargetWindow(HWND hwnd, const POINT* screen_point, bool for_keyboard) {
    if (!hwnd || !::IsWindow(hwnd)) return;
    if (::IsIconic(hwnd)) ::ShowWindow(hwnd, SW_RESTORE);
    DWORD target_pid = 0;
    ::GetWindowThreadProcessId(hwnd, &target_pid);
    // Keep same-process context menus and popups intact when clicking inside them or pressing arrow/Esc keys.
    struct CheckCtx {
      HWND target;
      DWORD pid;
      const POINT* pt;
      bool for_keyboard;
      bool skip = false;
    } ctx{hwnd, target_pid, screen_point, for_keyboard};
    ::EnumWindows([](HWND h, LPARAM lp) -> BOOL {
      auto* c = reinterpret_cast<CheckCtx*>(lp);
      if (!IsSameAppPopup(h, c->target, c->pid)) return TRUE;
      if (c->for_keyboard) {
        c->skip = true;
        return FALSE;
      }
      if (c->pt) {
        RECT r{};
        if (WindowVisibleBounds(h, &r) && ::PtInRect(&r, *c->pt)) {
          c->skip = true;
          return FALSE;
        }
      }
      return TRUE;
    }, reinterpret_cast<LPARAM>(&ctx));
    if (ctx.skip) return;

    const HWND fg = ::GetForegroundWindow();
    if (fg == hwnd) return;
    if (fg && IsSameAppPopup(fg, hwnd, target_pid) && for_keyboard) return;
    const DWORD cur_thread = ::GetCurrentThreadId();
    const DWORD fg_thread = fg ? ::GetWindowThreadProcessId(fg, nullptr) : 0;
    const bool attached = fg_thread && fg_thread != cur_thread && ::AttachThreadInput(cur_thread, fg_thread, TRUE) != FALSE;
    ::BringWindowToTop(hwnd);
    if (!::SetForegroundWindow(hwnd)) {
      ::SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
      ::SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
      ::SetForegroundWindow(hwnd);
    }
    if (attached) ::AttachThreadInput(cur_thread, fg_thread, FALSE);
  }

  static bool MoveAbsolute(double x, double y, const std::wstring& display, bool extension) {
    x = (std::clamp)(x, 0.0, 1.0);
    y = (std::clamp)(y, 0.0, 1.0);
    if (display.empty()) {
      if (extension) return false;
      return Mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE, static_cast<LONG>(x * 65535.0 + 0.5),
                   static_cast<LONG>(y * 65535.0 + 0.5));
    }
    RECT bounds{};
    if (!virtual_display::Bounds(display, &bounds) || (extension && bounds.left == 0 && bounds.top == 0)) return false;
    const LONG left = ::GetSystemMetrics(SM_XVIRTUALSCREEN), top = ::GetSystemMetrics(SM_YVIRTUALSCREEN);
    const LONG width = ::GetSystemMetrics(SM_CXVIRTUALSCREEN), height = ::GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if (width < 2 || height < 2) return false;
    const double px = bounds.left - left + x * (bounds.right - bounds.left - 1);
    const double py = bounds.top - top + y * (bounds.bottom - bounds.top - 1);
    return Mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                 static_cast<LONG>((px + 0.5) * 65536.0 / width),
                 static_cast<LONG>((py + 0.5) * 65536.0 / height));
  }

  static bool IsModifier(WORD code) {
    switch (code) {
      case VK_LSHIFT: case VK_RSHIFT: case VK_LCONTROL: case VK_RCONTROL:
      case VK_LMENU: case VK_RMENU: case VK_LWIN: case VK_RWIN:
        return true;
      default:
        return false;
    }
  }

  static bool Extended(WORD code) {
    switch (code) {
      case VK_RCONTROL: case VK_RMENU: case VK_LWIN: case VK_RWIN: case VK_APPS:
      case VK_PRIOR: case VK_NEXT: case VK_END: case VK_HOME:
      case VK_LEFT: case VK_UP: case VK_RIGHT: case VK_DOWN:
      case VK_INSERT: case VK_DELETE: case VK_DIVIDE: case VK_NUMLOCK: case VK_SNAPSHOT:
      case kNumpadEnter:
        return true;
      default:
        return false;
    }
  }

  void Key(WORD code, bool down) {
    if (!down && keys_.count(code) == 0) return;
    INPUT input{};
    input.type = INPUT_KEYBOARD;
    input.ki.wVk = code == kNumpadEnter ? VK_RETURN : code;
    input.ki.wScan = static_cast<WORD>(::MapVirtualKeyW(input.ki.wVk, MAPVK_VK_TO_VSC));
    input.ki.dwFlags = down ? 0 : KEYEVENTF_KEYUP;
    if (Extended(code)) input.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
    input.ki.dwExtraInfo = kInjectedInput;
    if (::SendInput(1, &input, sizeof(INPUT)) != 1) return;
    if (down) {
      keys_.insert(code);
    } else {
      keys_.erase(code);
    }
  }

  void Button(int button, bool down) {
    static constexpr DWORD kFlags[5][2] = {
        {MOUSEEVENTF_LEFTUP, MOUSEEVENTF_LEFTDOWN},
        {MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_MIDDLEDOWN},
        {MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_RIGHTDOWN},
        {MOUSEEVENTF_XUP, MOUSEEVENTF_XDOWN},
        {MOUSEEVENTF_XUP, MOUSEEVENTF_XDOWN},
    };
    if (button < 0 || button > 4) return;
    if (down == (buttons_.count(button) > 0)) return;
    const DWORD data = button == 3 ? XBUTTON1 : button == 4 ? XBUTTON2 : 0;
    if (!Mouse(kFlags[button][down ? 1 : 0], 0, 0, data)) return;
    if (down) {
      buttons_.insert(button);
    } else {
      buttons_.erase(button);
    }
  }

  static bool Mouse(DWORD flags, LONG x = 0, LONG y = 0, DWORD data = 0) {
    INPUT input{};
    input.type = INPUT_MOUSE;
    input.mi.dx = x;
    input.mi.dy = y;
    input.mi.mouseData = data;
    input.mi.dwFlags = flags;
    input.mi.dwExtraInfo = kInjectedInput;
    return ::SendInput(1, &input, sizeof(INPUT)) == 1;
  }

  // Browser KeyboardEvent.code names -> virtual keys.
  static WORD VirtualKey(const std::string& key) {
    if (key.size() == 4 && key.compare(0, 3, "Key") == 0 && key[3] >= 'A' && key[3] <= 'Z') return key[3];
    if (key.size() == 6 && key.compare(0, 5, "Digit") == 0 && key[5] >= '0' && key[5] <= '9') return key[5];
    if (key.size() == 7 && key.compare(0, 6, "Numpad") == 0 && key[6] >= '0' && key[6] <= '9') {
      return static_cast<WORD>(VK_NUMPAD0 + (key[6] - '0'));
    }
    if (key.size() >= 2 && key[0] == 'F' && key.size() <= 3) {
      const int n = std::atoi(key.c_str() + 1);
      if (n >= 1 && n <= 24) return static_cast<WORD>(VK_F1 + n - 1);
    }
    static const std::map<std::string, WORD> keys{
        {"Escape", VK_ESCAPE}, {"Space", VK_SPACE}, {"Enter", VK_RETURN}, {"NumpadEnter", kNumpadEnter},
        {"Backspace", VK_BACK}, {"Tab", VK_TAB}, {"ArrowUp", VK_UP}, {"ArrowDown", VK_DOWN},
        {"ArrowLeft", VK_LEFT}, {"ArrowRight", VK_RIGHT}, {"ShiftLeft", VK_LSHIFT}, {"ShiftRight", VK_RSHIFT},
        {"ControlLeft", VK_LCONTROL}, {"ControlRight", VK_RCONTROL}, {"AltLeft", VK_LMENU},
        {"AltRight", VK_RMENU}, {"MetaLeft", VK_LWIN}, {"MetaRight", VK_RWIN}, {"ContextMenu", VK_APPS},
        {"Home", VK_HOME}, {"End", VK_END}, {"PageUp", VK_PRIOR}, {"PageDown", VK_NEXT},
        {"Insert", VK_INSERT}, {"Delete", VK_DELETE}, {"CapsLock", VK_CAPITAL}, {"NumLock", VK_NUMLOCK},
        {"ScrollLock", VK_SCROLL}, {"Pause", VK_PAUSE}, {"PrintScreen", VK_SNAPSHOT},
        {"Comma", VK_OEM_COMMA}, {"Period", VK_OEM_PERIOD}, {"Minus", VK_OEM_MINUS}, {"Equal", VK_OEM_PLUS},
        {"Backquote", VK_OEM_3}, {"Semicolon", VK_OEM_1}, {"Slash", VK_OEM_2}, {"BracketLeft", VK_OEM_4},
        {"Backslash", VK_OEM_5}, {"BracketRight", VK_OEM_6}, {"Quote", VK_OEM_7}, {"IntlBackslash", VK_OEM_102},
        {"NumpadAdd", VK_ADD}, {"NumpadSubtract", VK_SUBTRACT}, {"NumpadMultiply", VK_MULTIPLY},
        {"NumpadDivide", VK_DIVIDE}, {"NumpadDecimal", VK_DECIMAL},
        {"AudioVolumeMute", VK_VOLUME_MUTE}, {"AudioVolumeDown", VK_VOLUME_DOWN},
        {"AudioVolumeUp", VK_VOLUME_UP},
    };
    const auto it = keys.find(key);
    return it == keys.end() ? 0 : it->second;
  }

  static void Text(const std::string& utf8) {
    if (utf8.empty() || utf8.size() > 4096) return;
    const int units = ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
    if (units <= 0) return;
    std::wstring wide(units, L'\0');
    ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), wide.data(), units);
    for (const wchar_t c : wide) {
      if (c == L'\n') {
        INPUT enter[2]{};
        for (int i = 0; i < 2; ++i) {
          enter[i].type = INPUT_KEYBOARD;
          enter[i].ki.wVk = VK_RETURN;
          enter[i].ki.dwFlags = i ? KEYEVENTF_KEYUP : 0;
          enter[i].ki.dwExtraInfo = kInjectedInput;
        }
        ::SendInput(2, enter, sizeof(INPUT));
        continue;
      }
      INPUT events[2]{};
      for (int i = 0; i < 2; ++i) {
        events[i].type = INPUT_KEYBOARD;
        events[i].ki.wScan = c;
        events[i].ki.dwFlags = KEYEVENTF_UNICODE | (i ? KEYEVENTF_KEYUP : 0);
        events[i].ki.dwExtraInfo = kInjectedInput;
      }
      ::SendInput(2, events, sizeof(INPUT));
    }
  }

  std::set<WORD> keys_;
  std::set<int> buttons_;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_INPUT_H_
