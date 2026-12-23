// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include <cmath>
#include "capture_backend_policy.h"
#include "capture_timing.h"
#include "../environment_log.h"
#include "remote_media.h"
#include "remote_display.h"
#include "remote_media_internal.h"
#include "remote_wgc.h"

#include <d3d11_4.h>
#include <dxgi1_6.h>
#include <timeapi.h>
#include <share.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <thread>
#include <vector>

namespace openremote_native {

using Microsoft::WRL::ComPtr;
using media_internal::Failure;
using media_internal::Foundation;
using media_internal::GpuNv12;
using media_internal::ParallelRows;
using media_internal::VideoEncoder;

namespace {
std::atomic<bool> g_follow_desktop{false};

std::string DesktopName(HDESK desk) {
  wchar_t name[128] = {};
  DWORD needed = 0;
  if (!desk || !::GetUserObjectInformationW(desk, UOI_NAME, name, sizeof(name), &needed)) return {};
  char out[128] = {};
  ::WideCharToMultiByte(CP_UTF8, 0, name, -1, out, sizeof(out), nullptr, nullptr);
  return out;
}
}  // namespace

void SetFollowInputDesktop(bool follow) { g_follow_desktop = follow; }
bool FollowsInputDesktop() { return g_follow_desktop; }

std::string InputDesktopName() {
  HDESK input = ::OpenInputDesktop(0, FALSE, GENERIC_ALL);
  if (!input) return {};
  std::string name = DesktopName(input);
  ::CloseDesktop(input);
  return name;
}

bool AttachToInputDesktop() {
  HDESK input = ::OpenInputDesktop(0, FALSE, GENERIC_ALL);
  if (!input) return false;
  const std::string target = DesktopName(input);
  const std::string current = DesktopName(::GetThreadDesktop(::GetCurrentThreadId()));
  if (target.empty() || target == current || !::SetThreadDesktop(input)) {
    ::CloseDesktop(input);
    return false;
  }
  // The thread keeps the handle while it is attached; the previous one
  // (if we opened it) can go.
  thread_local HDESK attached = nullptr;
  if (attached) ::CloseDesktop(attached);
  attached = input;
  return true;
}

// MARK: - Capture

namespace {

// Nearest-neighbour scale of a BGRA surface into a packed one.
void ScaleBgra(const uint8_t* source, size_t pitch, int source_width, int source_height, uint8_t* target, int width,
               int height) {
  if (source_width == width && source_height == height) {
    for (int y = 0; y < height; ++y) {
      std::memcpy(target + static_cast<size_t>(y) * width * 4, source + static_cast<size_t>(y) * pitch,
                  static_cast<size_t>(width) * 4);
    }
    return;
  }
  ParallelRows(height, [&](int begin, int end) {
    for (int y = begin; y < end; ++y) {
      const uint8_t* row = source + static_cast<size_t>(y) * source_height / height * pitch;
      uint8_t* out = target + static_cast<size_t>(y) * width * 4;
      for (int x = 0; x < width; ++x) {
        std::memcpy(out + x * 4, row + static_cast<size_t>(x) * source_width / width * 4, 4);
      }
    }
  });
}

// BT.709 limited range with exact zero-sum chroma coefficients (no gray bias).
void BgraToNv12(const uint8_t* pixels, int width, int height, uint8_t* nv12) {
  uint8_t* luma = nv12;
  uint8_t* chroma = luma + static_cast<size_t>(width) * height;
  ParallelRows(height, [&](int begin, int end) {
    for (int y = begin; y < end; y += 2) {
      for (int x = 0; x < width; x += 2) {
        int sr = 0, sg = 0, sb = 0;
        for (int dy = 0; dy < 2; ++dy) {
          for (int dx = 0; dx < 2; ++dx) {
            const size_t index = static_cast<size_t>(y + dy) * width + x + dx;
            const uint8_t* p = pixels + 4 * index;
            const int b = p[0], g = p[1], r = p[2];
            luma[index] = static_cast<uint8_t>(((11966 * r + 40254 * g + 4064 * b + 32768) >> 16) + 16);
            sr += r;
            sg += g;
            sb += b;
          }
        }
        chroma[static_cast<size_t>(y / 2) * width + x] =
            static_cast<uint8_t>(((-6596 * sr - 22188 * sg + 28784 * sb + 131072) >> 18) + 128);
        chroma[static_cast<size_t>(y / 2) * width + x + 1] =
            static_cast<uint8_t>(((28784 * sr - 26145 * sg - 2639 * sb + 131072) >> 18) + 128);
      }
    }
  });
}

// Use the same Windows icon compositing as the memory path, for the cursor
// rectangle only. The rest of the desktop never leaves the GPU.
class DxgiCursor {
 public:
  ~DxgiCursor() { Reset(); }

  bool Update(bool show, int screen_left, int screen_top) {
    CURSORINFO info{sizeof(CURSORINFO)};
    const bool visible = show && ::GetCursorInfo(&info) && (info.flags & CURSOR_SHOWING);
    const HCURSOR shape = visible ? info.hCursor : nullptr;
    const POINT position{info.ptScreenPos.x - screen_left, info.ptScreenPos.y - screen_top};
    const bool changed = shape != shape_ ||
                         (shape && (position.x != position_.x || position.y != position_.y));
    shape_ = shape;
    position_ = position;
    return changed;
  }

  bool visible() const { return shape_ != nullptr; }

  bool Draw(ID3D11Texture2D* target, ID3D11DeviceContext* context) {
    if (!shape_) return true;
    ICONINFO icon{};
    if (!::GetIconInfo(shape_, &icon)) return false;
    const HBITMAP bitmap = icon.hbmColor ? icon.hbmColor : icon.hbmMask;
    BITMAP dims{};
    const bool valid = bitmap && ::GetObject(bitmap, sizeof(dims), &dims);
    const LONG height = icon.hbmColor ? dims.bmHeight : dims.bmHeight / 2;
    if (icon.hbmColor) ::DeleteObject(icon.hbmColor);
    if (icon.hbmMask) ::DeleteObject(icon.hbmMask);
    if (!valid || dims.bmWidth <= 0 || height <= 0) return false;
    D3D11_TEXTURE2D_DESC target_desc{};
    target->GetDesc(&target_desc);
    if (position_.x < 0 || position_.y < 0 || position_.x >= static_cast<LONG>(target_desc.Width) ||
        position_.y >= static_cast<LONG>(target_desc.Height)) return true;
    const LONG left = position_.x - static_cast<LONG>(icon.xHotspot);
    const LONG top = position_.y - static_cast<LONG>(icon.yHotspot);
    const RECT clipped{(std::max)(0L, left), (std::max)(0L, top),
                       (std::min)(static_cast<LONG>(target_desc.Width), left + dims.bmWidth),
                       (std::min)(static_cast<LONG>(target_desc.Height), top + height)};
    if (clipped.left >= clipped.right || clipped.top >= clipped.bottom) return true;
    const UINT w = static_cast<UINT>(clipped.right - clipped.left);
    const UINT h = static_cast<UINT>(clipped.bottom - clipped.top);
    if (!Prepare(context, w, h)) return false;
    const D3D11_BOX box{static_cast<UINT>(clipped.left), static_cast<UINT>(clipped.top), 0,
                       static_cast<UINT>(clipped.right), static_cast<UINT>(clipped.bottom), 1};
    context->CopySubresourceRegion(staging_.Get(), 0, 0, 0, 0, target, 0, &box);
    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(context->Map(staging_.Get(), 0, D3D11_MAP_READ, 0, &mapped))) return false;
    const size_t row_bytes = static_cast<size_t>(w) * 4;
    const bool readable = mapped.pData && mapped.RowPitch >= row_bytes;
    if (readable) {
      for (UINT row = 0; row < h; ++row) {
        std::memcpy(pixels_ + row * row_bytes,
                    static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(row) * mapped.RowPitch, row_bytes);
      }
    }
    context->Unmap(staging_.Get(), 0);
    if (!readable) return false;
    const BOOL drawn = ::DrawIconEx(dc_, left - clipped.left, top - clipped.top, shape_, dims.bmWidth, height, 0,
                                    nullptr, DI_NORMAL);
    ::GdiFlush();
    if (!drawn) return false;
    context->UpdateSubresource(target, 0, &box, pixels_, w * 4, 0);
    return true;
  }

  void Reset() {
    shape_ = nullptr;
    ResetSurface();
  }

 private:
  void ResetSurface() {
    if (dc_) ::DeleteDC(dc_);
    if (dib_) ::DeleteObject(dib_);
    dc_ = nullptr;
    dib_ = nullptr;
    pixels_ = nullptr;
    staging_.Reset();
  }

  bool Prepare(ID3D11DeviceContext* context, UINT w, UINT h) {
    if (staging_ && pixels_ && w == width_ && h == height_) return true;
    ResetSurface();
    width_ = w;
    height_ = h;
    ComPtr<ID3D11Device> device;
    context->GetDevice(&device);
    D3D11_TEXTURE2D_DESC desc{};
    desc.Width = w;
    desc.Height = h;
    desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(device->CreateTexture2D(&desc, nullptr, &staging_))) return false;
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = static_cast<LONG>(w);
    info.bmiHeader.biHeight = -static_cast<LONG>(h);
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    dc_ = ::CreateCompatibleDC(nullptr);
    void* data = nullptr;
    if (dc_) dib_ = ::CreateDIBSection(dc_, &info, DIB_RGB_COLORS, &data, nullptr, 0);
    if (!dib_ || !data) return false;
    const auto previous = ::SelectObject(dc_, dib_);
    if (!previous || previous == HGDI_ERROR) return false;
    pixels_ = static_cast<uint8_t*>(data);
    return true;
  }

  HCURSOR shape_ = nullptr;
  POINT position_{};
  HDC dc_ = nullptr;
  HBITMAP dib_ = nullptr;
  uint8_t* pixels_ = nullptr;
  UINT width_ = 0, height_ = 0;
  ComPtr<ID3D11Texture2D> staging_;
};

// The selected screen as BGRA or scRGB at the target size.
class Desktop {
 public:
  Desktop(int width, int height, std::wstring target, bool disable_wgc, bool hdr = false)
      : width_(width), height_(height), target_(std::move(target)), hdr_(hdr),
        allow_wgc_fallback_(!disable_wgc),
        last_(hdr ? 0 : static_cast<size_t>(width) * height * 4) {
    LARGE_INTEGER frequency{};
    if (::QueryPerformanceFrequency(&frequency)) qpc_frequency_ = frequency.QuadPart;
    wgc_failed_ = disable_wgc;
    RECT bounds{};
    if (!virtual_display::Bounds(target_, &bounds, &monitor_)) return;
    source_left_ = bounds.left;
    source_top_ = bounds.top;
    source_width_ = bounds.right - bounds.left;
    source_height_ = bounds.bottom - bounds.top;
    // HDR capture only uses GPU DXGI texture conversion (RunColor) and never
    // reads back to CPU or falls back to GDI, so skip the ~96 MB 4K buffers.
    if (hdr_) return;
    screen_ = ::GetDC(nullptr);
    memory_ = screen_ ? ::CreateCompatibleDC(screen_) : nullptr;
    if (!memory_) return;
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    void* data = nullptr;
    bitmap_ = ::CreateDIBSection(memory_, &info, DIB_RGB_COLORS, &data, nullptr, 0);
    pixels_ = static_cast<uint8_t*>(data);
    if (bitmap_) old_ = ::SelectObject(memory_, bitmap_);
    // HALFTONE looks better but costs ~10x; DXGI does the usual path.
    ::SetStretchBltMode(memory_, COLORONCOLOR);
  }

  ~Desktop() {
    ResetDxgi();
    if (old_) ::SelectObject(memory_, old_);
    if (bitmap_) ::DeleteObject(bitmap_);
    if (memory_) ::DeleteDC(memory_);
    if (screen_) ::ReleaseDC(nullptr, screen_);
  }

  bool ok() const { return (hdr_ || pixels_ != nullptr) && source_width_ > 0 && source_height_ > 0; }
  void ReuseDxgiDevice(const Desktop& previous) {
    device_ = previous.device_;
    context_ = previous.context_;
    adapter_id_ = previous.adapter_id_;
  }
  bool used_dxgi() const { return used_dxgi_; }
  const std::string& dxgi_error() const { return dxgi_error_; }
  const char* path() const { return path_; }
  int64_t TakeFrameTiming() { const auto value = frame_timing_us_; frame_timing_us_ = 0; return value; }
  // WGC only: the newest frame's texture to [sink]. 1 = handed over,
  // 0 = no new frame, -1 = not on WGC any more (use Read).
  int ReadGpu(bool cursor, const WgcCapture::TextureSink& sink) {
    if (!wgc_ || !have_wgc_) return -1;
    wgc_->SetCursor(cursor);
    bool lost = false;
    const bool fresh = wgc_->ReadTexture(sink, &lost);
    if (lost) {
      dxgi_error_ = wgc_->error();
      wgc_.reset();
      have_wgc_ = false;
      wgc_converted_ = false;
      if (++wgc_lost_ > 3) wgc_failed_ = true;
      return -1;
    }
    return fresh ? 1 : 0;
  }
  const uint8_t* last_bgra() const { return last_.data(); }
  ID3D11Device* wgc_device() const { return wgc_ && have_wgc_ ? wgc_->device() : nullptr; }

  // Signalled when WGC has a new frame; null on the other paths.
  HANDLE frame_event() const { return wgc_ && have_wgc_ ? wgc_->frame_event() : nullptr; }
  void StopWgc() {
    wgc_.reset();
    have_wgc_ = false;
    wgc_converted_ = false;
  }
  // Each capture path owns its own timestamp semantics and accumulator.
  std::optional<double> TakeCaptureDelay() {
    LARGE_INTEGER now{};
    if (std::strcmp(path_, "wgc") == 0 && wgc_ && have_wgc_) {
      capture_timing_.Reset();
      return wgc_->TakeDelayAverage();
    }
    if (std::strcmp(path_, "dxgi") != 0 || !::QueryPerformanceCounter(&now)) {
      capture_timing_.Reset();
      return std::nullopt;
    }
    return capture_timing_.TakeAverage(now.QuadPart, qpc_frequency_);
  }

  // The helper follows the active input desktop, including Winlogon.
  bool SyncInputDesktop() {
    if (!FollowsInputDesktop()) return false;
    wgc_failed_ = true;
    if (!AttachToInputDesktop()) return false;
    if (screen_) ::ReleaseDC(nullptr, screen_);
    screen_ = ::GetDC(nullptr);
    ResetDxgi();
    retry_ = {};
    return true;
  }

  ID3D11Device* dxgi_device() const { return device_.Get(); }
  bool has_dxgi() const { return duplication_ != nullptr; }
  bool dxgi_has_frame() const { return duplication_ != nullptr && have_; }
  bool dxgi_permanent_error() const { return IsPermanentDxgiError(dxgi_error_, allow_wgc_fallback_); }
  void ClearDxgiRetry() { retry_ = {}; }

  ID3D11Texture2D* PromoteStagingToDxgiTexture() {
    if (!duplication_ || !have_ || !staging_ || !device_ || !context_) return nullptr;
    if (!dxgi_frame_) {
      D3D11_TEXTURE2D_DESC desc{};
      staging_->GetDesc(&desc);
      desc.Usage = D3D11_USAGE_DEFAULT;
      desc.CPUAccessFlags = 0;
      desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
      desc.MiscFlags = 0;
      if (FAILED(device_->CreateTexture2D(&desc, nullptr, &dxgi_frame_))) {
        desc.BindFlags = 0;
        if (FAILED(device_->CreateTexture2D(&desc, nullptr, &dxgi_frame_))) return nullptr;
      }
      context_->CopyResource(dxgi_frame_.Get(), staging_.Get());
    }
    used_dxgi_ = true;
    failed_ = false;
    path_ = "dxgi";
    return dxgi_frame_.Get();
  }

  ID3D11Texture2D* ReadDxgiTexture(bool& fresh, bool break_on_pointer = true, bool* waiting_frame = nullptr,
                                   UINT first_wait_override_ms = 0) {
    if (waiting_frame) *waiting_frame = false;
    if (!RefreshBounds()) return nullptr;
    const bool read = ReadDxgi([this](ID3D11Texture2D* texture) {
      if (!dxgi_frame_) {
        D3D11_TEXTURE2D_DESC desc{};
        texture->GetDesc(&desc);
        desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        desc.MiscFlags = 0;
        HRESULT created = device_->CreateTexture2D(&desc, nullptr, &dxgi_frame_);
        if (FAILED(created)) {
          desc.BindFlags = 0;
          created = device_->CreateTexture2D(&desc, nullptr, &dxgi_frame_);
        }
        if (FAILED(created)) return Fail("CreateTexture2D", created);
      }
      context_->CopyResource(dxgi_frame_.Get(), texture);
      return true;
    }, &fresh, break_on_pointer, first_wait_override_ms);
    if (!read) return nullptr;
    if (!dxgi_frame_) {
      // CPU readback (ReadBackDxgi) already holds the latest desktop image in
      // [staging_] on the same D3D11 device. Copy it into a default GPU
      // texture so upgrading to DXGI GPU succeeds immediately even on a still
      // desktop, instead of treating WAIT_TIMEOUT as a DXGI failure.
      if (staging_ && device_ && context_) {
        D3D11_TEXTURE2D_DESC desc{};
        staging_->GetDesc(&desc);
        desc.Usage = D3D11_USAGE_DEFAULT;
        desc.CPUAccessFlags = 0;
        desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        desc.MiscFlags = 0;
        HRESULT created = device_->CreateTexture2D(&desc, nullptr, &dxgi_frame_);
        if (FAILED(created)) {
          desc.BindFlags = 0;
          created = device_->CreateTexture2D(&desc, nullptr, &dxgi_frame_);
        }
        if (SUCCEEDED(created)) {
          context_->CopyResource(dxgi_frame_.Get(), staging_.Get());
        } else {
          return nullptr;
        }
      } else {
        if (waiting_frame) *waiting_frame = true;
        return nullptr;
      }
    }
    used_dxgi_ = true;
    failed_ = false;
    path_ = "dxgi";
    return dxgi_frame_.Get();
  }

  ID3D11Texture2D* ConvertDxgi(GpuNv12& gpu, ID3D11Texture2D* texture, bool cursor, bool& fresh,
                              ID3D11Texture2D* previous = nullptr) {
    fresh = dxgi_cursor_.Update(cursor, source_left_, source_top_) || fresh;
    if (!fresh && previous) return previous;
    if (!dxgi_cursor_.visible()) return gpu.ConvertRetained(texture, source_width_, source_height_);
    return gpu.Convert(texture, source_width_, source_height_, [this](auto* target, auto* context) {
      return dxgi_cursor_.Draw(target, context);
    });
  }

  void DiscardDxgiTexture() {
    if (!dxgi_frame_) return;
    // A still desktop may not send another image after switching to CPU input.
    have_ = have_ && ReadBackDxgi(dxgi_frame_.Get());
    dxgi_nv12_ready_ = false;
    dxgi_frame_.Reset();
    dxgi_cursor_.Reset();
  }

  // BGRA of the screen with (optionally) the cursor drawn in.
  // On an unchanged frame, reuse the caller's NV12 buffer and report freshness.
  bool Read(bool cursor, std::vector<uint8_t>& nv12, bool* fresh_out = nullptr) {
    frame_timing_us_ = 0;
    if (fresh_out) *fresh_out = true;
    SyncInputDesktop();
    if (!RefreshBounds()) return false;
    path_ = "gdi";
    bool fresh = false;
    if (ReadWgc(cursor, &fresh)) {
      path_ = "wgc";
      dxgi_nv12_ready_ = false;
      // WGC draws (or leaves out) the cursor itself. No new frame: [nv12]
      // still holds the last one.
      if (fresh || !wgc_converted_) BgraToNv12(last_.data(), width_, height_, nv12.data());
      if (fresh_out) *fresh_out = fresh || !wgc_converted_;
      wgc_converted_ = true;
      return true;
    }
    wgc_converted_ = false;
    if (wgc_ && !have_wgc_) return false;  // The first frame is on its way.
    used_dxgi_ = ReadDxgi([this](ID3D11Texture2D* texture) { return ReadBackDxgi(texture); }, &fresh, cursor);
    if (used_dxgi_) {
      failed_ = false;
      path_ = "dxgi";
      if (!cursor) {
        if (fresh || !dxgi_nv12_ready_) BgraToNv12(last_.data(), width_, height_, nv12.data());
        if (fresh_out) *fresh_out = fresh || !dxgi_nv12_ready_;
        dxgi_nv12_ready_ = true;
        return true;
      }
      ::GdiFlush();
      std::memcpy(pixels_, last_.data(), last_.size());
    } else {
      dxgi_nv12_ready_ = false;
      const BOOL copied = width_ == source_width_ && height_ == source_height_
                              ? ::BitBlt(memory_, 0, 0, width_, height_, screen_, source_left_, source_top_, SRCCOPY)
                              : ::StretchBlt(memory_, 0, 0, width_, height_, screen_, source_left_, source_top_, source_width_,
                                             source_height_, SRCCOPY);
      if (!copied) return false;
    }
    if (cursor) DrawCursor();
    ::GdiFlush();
    BgraToNv12(pixels_, width_, height_, nv12.data());
    dxgi_nv12_ready_ = false;
    return true;
  }

 private:
  bool RefreshBounds() {
    RECT bounds{};
    HMONITOR monitor = nullptr;
    if (!virtual_display::Bounds(target_, &bounds, &monitor)) return false;
    const int sw = bounds.right - bounds.left, sh = bounds.bottom - bounds.top;
    source_left_ = bounds.left;
    source_top_ = bounds.top;
    if (sw <= 0 || sh <= 0) return false;
    const bool new_monitor = monitor != monitor_;
    if (new_monitor) {
      monitor_ = monitor;
      wgc_.reset();
    }
    if (new_monitor || sw != source_width_ || sh != source_height_) {
      source_width_ = sw;
      source_height_ = sh;
      ResetDxgi();
      if (new_monitor) retry_ = {};
    }
    return true;
  }

  // Windows.Graphics.Capture first; gives up for good after a few losses.
  bool ReadWgc(bool cursor, bool* fresh) {
    if (wgc_failed_) return false;
    if (!wgc_) {
      wgc_ = std::make_unique<WgcCapture>();
      have_wgc_ = false;
      if (!wgc_->Start(monitor_, cursor)) {
        dxgi_error_ = wgc_->error();
        wgc_.reset();
        wgc_failed_ = true;
        return false;
      }
    }
    wgc_->SetCursor(cursor);
    bool lost = false;
    *fresh = wgc_->Read(
        [this](const uint8_t* pixels, size_t pitch, int w, int h) {
          ScaleBgra(pixels, pitch, w, h, last_.data(), width_, height_);
          have_wgc_ = true;
        },
        &lost);
    if (lost) {
      dxgi_error_ = wgc_->error();
      wgc_.reset();
      have_wgc_ = false;
      if (++wgc_lost_ > 3) wgc_failed_ = true;
      return false;
    }
    return have_wgc_;
  }

  void DrawCursor() {
    CURSORINFO info{sizeof(CURSORINFO)};
    if (!::GetCursorInfo(&info) || !(info.flags & CURSOR_SHOWING)) return;
    const LONG x_on_screen = info.ptScreenPos.x - source_left_, y_on_screen = info.ptScreenPos.y - source_top_;
    if (x_on_screen < 0 || x_on_screen >= source_width_ || y_on_screen < 0 || y_on_screen >= source_height_) {
      return;
    }
    ICONINFO icon{};
    if (!::GetIconInfo(info.hCursor, &icon)) return;
    BITMAP dims{};
    HBITMAP shape = icon.hbmColor ? icon.hbmColor : icon.hbmMask;
    if (shape && ::GetObject(shape, sizeof(dims), &dims)) {
      const int shape_height = icon.hbmColor ? dims.bmHeight : dims.bmHeight / 2;
      const int x = (x_on_screen - static_cast<int>(icon.xHotspot)) * width_ / source_width_;
      const int y = (y_on_screen - static_cast<int>(icon.yHotspot)) * height_ / source_height_;
      ::DrawIconEx(memory_, x, y, info.hCursor, (std::max)(1, static_cast<int>(dims.bmWidth) * width_ / source_width_),
                   (std::max)(1, shape_height * height_ / source_height_), 0, nullptr, DI_NORMAL);
    }
    if (icon.hbmColor) ::DeleteObject(icon.hbmColor);
    if (icon.hbmMask) ::DeleteObject(icon.hbmMask);
  }

  void ResetDxgi() {
    capture_timing_.Reset();
    dxgi_nv12_ready_ = false;
    dxgi_cursor_.Reset();
    dxgi_frame_.Reset();
    staging_.Reset();
    duplication_.Reset();
    context_.Reset();
    device_.Reset();
    have_ = false;
    empty_ = 0;
    dxgi_idle_ = 0;
    retry_ = std::chrono::steady_clock::now() + std::chrono::seconds(2);
  }

  bool StartDxgi() {
    ComPtr<IDXGIFactory1> factory;
    const HRESULT factory_hr = ::CreateDXGIFactory1(IID_PPV_ARGS(&factory));
    if (FAILED(factory_hr)) return Fail("factory", factory_hr);
    for (UINT a = 0;; ++a) {
      ComPtr<IDXGIAdapter1> adapter;
      if (factory->EnumAdapters1(a, &adapter) == DXGI_ERROR_NOT_FOUND || !adapter) break;
      for (UINT o = 0;; ++o) {
        ComPtr<IDXGIOutput> output;
        if (adapter->EnumOutputs(o, &output) == DXGI_ERROR_NOT_FOUND || !output) break;
        DXGI_OUTPUT_DESC desc{};
        if (FAILED(output->GetDesc(&desc)) || !desc.AttachedToDesktop || desc.Monitor != monitor_) continue;
        if (desc.Rotation != DXGI_MODE_ROTATION_IDENTITY && desc.Rotation != DXGI_MODE_ROTATION_UNSPECIFIED) {
          return Fail("rotated", 0);
        }
        ComPtr<IDXGIOutput1> output1;
        const HRESULT output_hr = output.As(&output1);
        if (FAILED(output_hr)) return Fail("output1", output_hr);
        DXGI_ADAPTER_DESC1 adapter_desc{};
        const bool identified = SUCCEEDED(adapter->GetDesc1(&adapter_desc));
        const LUID id = adapter_desc.AdapterLuid;
        if (!device_ || !identified || id.HighPart != adapter_id_.HighPart || id.LowPart != adapter_id_.LowPart) {
          context_.Reset();
          device_.Reset();
          const HRESULT hr = ::D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
                                                 D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0, D3D11_SDK_VERSION,
                                                 &device_, nullptr, &context_);
          if (FAILED(hr)) return Fail("D3D11CreateDevice", hr);
          ComPtr<ID3D11Multithread> multithread;
          if (SUCCEEDED(context_.As(&multithread))) multithread->SetMultithreadProtected(TRUE);
          adapter_id_ = id;
        }
        HRESULT hr;
        if (hdr_) {
          ComPtr<IDXGIOutput5> output5;
          ComPtr<IDXGIOutput6> output6;
          DXGI_OUTPUT_DESC1 output_desc{};
          if (FAILED(output.As(&output5)) || FAILED(output.As(&output6)) || FAILED(output6->GetDesc1(&output_desc)) ||
              output_desc.ColorSpace != DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020) {
            return Fail("HDR is not enabled on this DXGI output", 0);
          }
          const DXGI_FORMAT formats[] = {DXGI_FORMAT_R16G16B16A16_FLOAT, DXGI_FORMAT_B8G8R8A8_UNORM};
          hr = output5->DuplicateOutput1(device_.Get(), 0, 2, formats, &duplication_);
        } else {
          hr = output1->DuplicateOutput(device_.Get(), &duplication_);
        }
        if (FAILED(hr)) return Fail("DuplicateOutput", hr);
        DXGI_OUTDUPL_DESC dd{};
        duplication_->GetDesc(&dd);
        const auto format = hdr_ ? DXGI_FORMAT_R16G16B16A16_FLOAT : DXGI_FORMAT_B8G8R8A8_UNORM;
        if (dd.ModeDesc.Format != format ||
            dd.ModeDesc.Width != static_cast<UINT>(source_width_) ||
            dd.ModeDesc.Height != static_cast<UINT>(source_height_)) {
          char text[96];
          std::snprintf(text, sizeof(text), "mode %ux%u fmt %d vs %dx%d", dd.ModeDesc.Width, dd.ModeDesc.Height,
                        static_cast<int>(dd.ModeDesc.Format), source_width_, source_height_);
          return Fail(text, 0);
        }
        return true;
      }
    }
    return Fail("no primary output", 0);
  }

  bool Fail(const char* stage, HRESULT hr) {
    if (!failed_ || failure_ != hr) {
      failed_ = true;
      failure_ = hr;
      or_log::Observe(or_log::Change::DxgiFailed, static_cast<uint32_t>(hr));
    }
    dxgi_error_ = hr ? Failure(stage, hr) : std::string(stage);
    return false;
  }

  bool ReadBackDxgi(ID3D11Texture2D* texture) {
    if (hdr_) return false;
    D3D11_TEXTURE2D_DESC desc{};
    texture->GetDesc(&desc);
    if (desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM) return false;
    if (!staging_) {
      desc.Usage = D3D11_USAGE_STAGING;
      desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
      desc.BindFlags = desc.MiscFlags = 0;
      const HRESULT result = device_->CreateTexture2D(&desc, nullptr, &staging_);
      if (FAILED(result)) return Fail("staging", result);
    }
    context_->CopyResource(staging_.Get(), texture);
    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(context_->Map(staging_.Get(), 0, D3D11_MAP_READ, 0, &mapped))) return false;
    const bool ok = mapped.pData && mapped.RowPitch >= static_cast<UINT>(source_width_) * 4u;
    if (ok) {
      ScaleBgra(static_cast<const uint8_t*>(mapped.pData), mapped.RowPitch, source_width_, source_height_,
                last_.data(), width_, height_);
    }
    context_->Unmap(staging_.Get(), 0);
    return ok;
  }

  // False: no desktop frame is available from this duplication.
  template <class Consumer>
  bool ReadDxgi(const Consumer& consume, bool* fresh = nullptr, bool break_on_pointer = true,
                UINT first_wait_override_ms = 0) {
    frame_timing_us_ = 0;
    if (!duplication_) {
      if (std::chrono::steady_clock::now() < retry_) return false;
      if (!StartDxgi()) {
        ResetDxgi();
        return false;
      }
    }
    const UINT total_wait_ms = have_ ? acquire_wait_ms_ : (first_wait_override_ms > 0 ? first_wait_override_ms : 50u);
    const auto wait_deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(total_wait_ms);
    constexpr int kMaxAttempts = 16;
    for (int attempt = 0; attempt < kMaxAttempts; ++attempt) {
      UINT wait_ms = 0;
      if (attempt == 0) {
        wait_ms = total_wait_ms;
      } else {
        const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(
            wait_deadline - std::chrono::steady_clock::now());
        if (rem.count() <= 0) {
          if (dxgi_idle_ < 100) ++dxgi_idle_;
          return have_;
        }
        wait_ms = static_cast<UINT>(rem.count());
      }
      DXGI_OUTDUPL_FRAME_INFO info{};
      ComPtr<IDXGIResource> resource;
      const HRESULT result = duplication_->AcquireNextFrame(wait_ms, &info, &resource);
      LARGE_INTEGER received{};
      const bool have_received = SUCCEEDED(result) && ::QueryPerformanceCounter(&received);
      if (result == DXGI_ERROR_WAIT_TIMEOUT) {
        if (dxgi_idle_ < 100) ++dxgi_idle_;
        return have_;
      }
      if (FAILED(result)) {
        Fail("AcquireNextFrame", result);
        ResetDxgi();
        // A mode change or desktop switch: recreate the duplication at once
        // (a few times in a row), not after the usual back-off.
        if (result == DXGI_ERROR_ACCESS_LOST && ++lost_ <= 5) {
          retry_ = {};
          return ReadDxgi(consume, fresh, break_on_pointer, first_wait_override_ms);
        }
        return false;
      }
      lost_ = 0;
      // Pointer-only updates carry no new desktop image, and neither does the
      // first frame of a new duplication (black, no present time): GDI fills
      // in until the first real one.
      bool ok = true;
      bool got_image = false;
      if (info.LastPresentTime.QuadPart != 0) {
        // QPC and FILETIME are read adjacent to each other. Do not attach a
        // timestamp to pointer-only updates or to a frame whose clock mapping
        // was interrupted for more than 1 ms.
        int64_t source_us = 0;
        const auto age = have_received ? CaptureTiming::Milliseconds(info.LastPresentTime.QuadPart, received.QuadPart, qpc_frequency_) : std::nullopt;
        const bool due = last_timing_sample_ == 0 ||
            (received.QuadPart >= last_timing_sample_ && qpc_frequency_ > 0 &&
             static_cast<double>(received.QuadPart - last_timing_sample_) * 1000.0 / qpc_frequency_ >= 250.0);
        if (age && due && info.LastPresentTime.QuadPart > last_timing_present_) {
          FILETIME filetime{};
          LARGE_INTEGER after{};
          ::GetSystemTimePreciseAsFileTime(&filetime);
          if (::QueryPerformanceCounter(&after)) {
            const auto wall_read = CaptureTiming::Milliseconds(received.QuadPart, after.QuadPart, qpc_frequency_);
            ULARGE_INTEGER value{};
            value.LowPart = filetime.dwLowDateTime;
            value.HighPart = filetime.dwHighDateTime;
            constexpr uint64_t kUnixEpoch100ns = 116444736000000000ULL;
            if (wall_read && *wall_read <= 1.0 && value.QuadPart > kUnixEpoch100ns) {
              const int64_t now_us = static_cast<int64_t>((value.QuadPart - kUnixEpoch100ns) / 10);
              source_us = now_us - static_cast<int64_t>(*age * 1000.0);
              last_timing_sample_ = received.QuadPart;
              last_timing_present_ = info.LastPresentTime.QuadPart;
            }
          }
        }
        ComPtr<ID3D11Texture2D> texture;
        const HRESULT query = resource.As(&texture);
        ok = FAILED(query) ? Fail("texture", query) : consume(texture.Get());
        if (ok) {
          frame_timing_us_ = source_us;
          if (have_received) capture_timing_.Add(info.LastPresentTime.QuadPart, received.QuadPart, qpc_frequency_);
          have_ = true;
          got_image = true;
          dxgi_idle_ = 0;
          if (fresh) *fresh = true;
        }
      }
      const HRESULT release = duplication_->ReleaseFrame();
      if (FAILED(release)) Fail("ReleaseFrame", release);
      if (!ok || FAILED(release)) {
        ResetDxgi();
        return false;
      }
      if (got_image) {
        empty_ = 0;
        return true;
      }
      // The empty first frame of a new duplication: the real one follows at
      // once (so the first picture, and the path reported, is DXGI).
      if (!have_) {
        if (++empty_ <= 3) continue;
        empty_ = 0;
        return false;
      }
      // Pointer-only update (LastPresentTime == 0): when the desktop is still
      // and the host renders the cursor into video, return immediately; while
      // the desktop is animating (or cursor is hidden/client-overlaid), keep
      // waiting within the remaining budget so pointer moves do not cause a
      // stale repeat followed by a skipped desktop frame.
      if (break_on_pointer && dxgi_idle_ >= 2) return true;
    }
    return have_;
  }

  int empty_ = 0;
  int64_t qpc_frequency_ = 0;
  int64_t frame_timing_us_ = 0;
  int64_t last_timing_sample_ = 0;
  int64_t last_timing_present_ = 0;
  CaptureTiming capture_timing_;
  HDC screen_ = nullptr;
  HDC memory_ = nullptr;
  HBITMAP bitmap_ = nullptr;
  HGDIOBJ old_ = nullptr;
  uint8_t* pixels_ = nullptr;
  int width_, height_;
  int source_width_ = 0, source_height_ = 0, source_left_ = 0, source_top_ = 0;
  std::wstring target_;
  const bool hdr_;
  const bool allow_wgc_fallback_;
  HMONITOR monitor_ = nullptr;
  LUID adapter_id_{};
  ComPtr<ID3D11Device> device_;
  ComPtr<ID3D11DeviceContext> context_;
  ComPtr<IDXGIOutputDuplication> duplication_;
  ComPtr<ID3D11Texture2D> staging_;
  ComPtr<ID3D11Texture2D> dxgi_frame_;
  DxgiCursor dxgi_cursor_;
  std::vector<uint8_t> last_;
  std::chrono::steady_clock::time_point retry_{};
  bool have_ = false;
  UINT acquire_wait_ms_ = 0;
  bool dxgi_native_pace_ = false;
  int dxgi_idle_ = 0;

 public:
  // Longest wait for a new desktop image when the previous one could be reused.
  // When capturing at or above the display refresh rate, pace 1:1 with DXGI
  // AcquireNextFrame presents instead of a free-running timer, and coalesce
  // pointer-only updates while animating. Below refresh rate, keep throttling
  // to [fps].
  void set_frame_rate(int fps, int refresh_hz = 0) {
    dxgi_native_pace_ = fps > 0 && refresh_hz > 0 && fps >= refresh_hz;
    if (fps <= 0) {
      acquire_wait_ms_ = 0;
    } else if (dxgi_native_pace_) {
      // Wait up to two refresh intervals (capped at 50 ms) so minor DWM jitter
      // never triggers a spurious timeout/repeat while a still screen still
      // settles and checks stop/display events promptly.
      acquire_wait_ms_ = (std::min)(50u, static_cast<UINT>(2000 / fps));
    } else {
      acquire_wait_ms_ = static_cast<UINT>((std::max)(1, 500 / fps));
    }
  }
  bool dxgi_native_pace() const { return dxgi_native_pace_; }

 private:
  bool used_dxgi_ = false;
  bool dxgi_nv12_ready_ = false;
  int lost_ = 0;
  std::string dxgi_error_;
  std::unique_ptr<WgcCapture> wgc_;
  bool have_wgc_ = false;
  bool wgc_failed_ = false;
  bool wgc_converted_ = false;
  int wgc_lost_ = 0;
  bool failed_ = false;
  HRESULT failure_ = S_OK;
  const char* path_ = "gdi";
};

int RefreshRate(const std::wstring& display) {
  DEVMODEW mode{};
  mode.dmSize = sizeof(mode);
  if (::EnumDisplaySettingsW(display.empty() ? nullptr : display.c_str(), ENUM_CURRENT_SETTINGS, &mode) && mode.dmDisplayFrequency > 1) {
    return static_cast<int>(mode.dmDisplayFrequency);
  }
  return 60;
}

std::pair<int, int> EncodedSize(const CaptureFormat& format, const RECT& bounds) {
  // The software encoder tops out at 4K; orient the limit box with the display
  // so portrait virtual displays (e.g. 1080x2400) are not clipped by a landscape height cap.
  const int sw = bounds.right - bounds.left, sh = bounds.bottom - bounds.top;
  const bool portrait = sh > sw;
  const int long_limit = (std::max)(format.limit_width, format.limit_height);
  const int short_limit = (std::min)(format.limit_width, format.limit_height);
  const int limit_w = (std::min)(portrait ? short_limit : long_limit, portrait ? 2304 : 4096);
  const int limit_h = (std::min)(portrait ? long_limit : short_limit, portrait ? 4096 : 2304);
  const double scale = (std::min)({1.0, static_cast<double>(limit_w) / sw, static_cast<double>(limit_h) / sh});
  return {(std::max)(2, static_cast<int>(scale * sw) & ~1),
          (std::max)(2, static_cast<int>(scale * sh) & ~1)};
}

int CaptureFps(const CaptureFormat& format, const std::wstring& display) {
  return (std::max)(5, (std::min)(format.fps, RefreshRate(display)));
}

const char* CaptureName(const Desktop& desktop) {
  return desktop.path() == std::string("wgc") ? "WGC" : desktop.path() == std::string("dxgi") ? "DXGI" : "GDI";
}

}  // namespace

ScreenStreamer::ScreenStreamer(CaptureFormat format, bool shows_cursor,
                               std::function<bool(const uint8_t*, size_t)> send,
                               std::function<void(int, int)> started, std::function<void(std::string)> failed,
                               PipelineChanged pipeline_changed)
    : bitrate_(format.bitrate), cursor_(shows_cursor) {
  if (FollowsInputDesktop()) display_event_ = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  thread_ = std::thread([this, format, send = std::move(send), started = std::move(started),
                         failed = std::move(failed), pipeline_changed = std::move(pipeline_changed)]() mutable {
    Run(format, std::move(send), std::move(started), std::move(failed), std::move(pipeline_changed));
    std::optional<BitrateChange> pending;
    {
      std::lock_guard<std::mutex> lock(bitrate_mutex_);
      stop_ = true;
      pending.swap(bitrate_change_);
    }
    if (pending && pending->complete) pending->complete(false);
  });
}

ScreenStreamer::~ScreenStreamer() {
  Stop();
  if (display_event_) ::CloseHandle(display_event_);
}

bool ScreenStreamer::SwitchDisplay(std::wstring display, DisplaySwitch complete) {
  std::lock_guard<std::mutex> lock(display_mutex_);
  if (!display_event_ || stop_ || display.empty() || display_change_) return false;
  display_change_ = DisplayChange{std::move(display), std::move(complete)};
  ::SetEvent(display_event_);
  return true;
}

void ScreenStreamer::SetBitrate(int bitrate, BitrateApplied complete) {
  {
    std::lock_guard<std::mutex> lock(bitrate_mutex_);
    if (!stop_ && !bitrate_change_ && bitrate >= kMinVideoBitrate && bitrate <= kMaxVideoBitrate) {
      bitrate_change_ = BitrateChange{bitrate, std::move(complete)};
      return;
    }
  }
  if (complete) complete(false);
}

void ScreenStreamer::Stop() {
  stop_ = true;
  if (display_event_) ::SetEvent(display_event_);
  if (thread_.joinable()) {
    if (thread_.get_id() == std::this_thread::get_id()) {
      thread_.detach();
    } else {
      thread_.join();
    }
  }
}

void ScreenStreamer::RunColor(CaptureFormat format, int width, int height, int fps,
                              const std::function<bool(const uint8_t*, size_t)>& send,
                              const std::function<void(int, int)>& started,
                              const std::function<void(std::string)>& failed) {
  const bool hdr = format.color == 2;
  Desktop desktop(width, height, format.display, true, hdr);
  desktop.set_frame_rate(fps, RefreshRate(format.display));
  if (!desktop.ok()) {
    failed("DXGI could not open the selected desktop");
    return;
  }
  GpuNv12 converter;
  ComPtr<ID3D11Device> device;
  std::unique_ptr<VideoEncoder> encoder;
  ID3D11Texture2D* picture = nullptr;
  auto last_valid = std::chrono::steady_clock::now();
  auto stats_window = last_valid;
  int fresh_presents = 0;
  const auto interval = std::chrono::microseconds(1000000 / fps);
  while (!stop_) {
    const auto tick = std::chrono::steady_clock::now();
    desktop.SyncInputDesktop();
    bool fresh = false;
    bool dxgi_fresh = false;
    if (auto* texture = desktop.ReadDxgiTexture(fresh, cursor_ && !hdr)) {
      dxgi_fresh = fresh;
      if (dxgi_fresh) ++fresh_presents;
      last_valid = tick;
      if (!encoder) {
        device = desktop.dxgi_device();
        if (!converter.Init(device.Get(), width, height, format.color)) {
          failed("The GPU cannot create the requested HEVC color surface");
          return;
        }
        encoder = std::make_unique<VideoEncoder>(width, height, fps, bitrate_, true, send, device.Get(), true, false, format.color);
        if (!encoder->ok() || !encoder->hardware() || !encoder->gpu_input()) {
          failed(encoder->error());
          return;
        }
        {
          std::lock_guard<std::mutex> lock(names_mutex_);
          encoder_name_ = encoder->name();
          capture_name_ = hdr ? "DXGI DuplicateOutput1 (HDR)" : "DXGI (BGRA8)";
          encoder_telemetry_ = encoder->telemetry(false);
        }
        started(width, height);
      }
      if (desktop.dxgi_device() != device.Get()) {
        failed("The capture adapter changed");
        return;
      }
      picture = desktop.ConvertDxgi(converter, texture, cursor_ && !hdr, fresh, picture);
      if (!picture) {
        failed("The GPU rejected the requested HEVC color conversion");
        return;
      }
      const bool refresh = keyframe_.exchange(false);
      if (!video_paused_ && (fresh || refresh)) {
        if (refresh) encoder->RequestKeyframe();
        if (!encoder->EncodeTexture(picture)) {
          failed(encoder->error());
          return;
        }
      } else if (refresh) {
        keyframe_ = true;
      }
    } else if (tick - last_valid > std::chrono::seconds(3)) {
      failed(desktop.dxgi_error().empty() ? "DXGI color capture is unavailable" : desktop.dxgi_error());
      return;
    }
    std::optional<BitrateChange> change;
    {
      std::lock_guard<std::mutex> lock(bitrate_mutex_);
      change.swap(bitrate_change_);
    }
    if (change) {
      const bool applied = encoder && encoder->SetBitrate(change->bitrate);
      if (applied) bitrate_ = change->bitrate;
      if (change->complete) change->complete(applied);
    }
    const double color_stats_secs = std::chrono::duration<double>(tick - stats_window).count();
    if (color_stats_secs >= 1.0) {
      const std::optional<double> present_fps =
          color_stats_secs >= 0.2 ? std::optional<double>(fresh_presents / color_stats_secs) : std::nullopt;
      fresh_presents = 0;
      stats_window = tick;
      std::function<void(std::optional<double>, double, const char*, std::optional<double>)> stats;
      {
        std::lock_guard<std::mutex> lock(stats_mutex_);
        stats = stats_;
      }
      if (stats) stats(desktop.TakeCaptureDelay(), encoder ? encoder->TakeEncodeAverage() : 0, desktop.path(), present_fps);
    }
    if (!desktop.dxgi_native_pace() || !dxgi_fresh) {
      std::this_thread::sleep_until(tick + interval);
    }
  }
}

void ScreenStreamer::Run(CaptureFormat format, std::function<bool(const uint8_t*, size_t)> send,
                         std::function<void(int, int)> started, std::function<void(std::string)> failed,
                         PipelineChanged pipeline_changed) {
  const auto run_start = std::chrono::steady_clock::now();
  Foundation foundation;
  if (!foundation.ok()) {
    failed("Media Foundation is unavailable");
    return;
  }
  ::SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
  RECT bounds{};
  if (!virtual_display::Bounds(format.display, &bounds)) {
    failed("No interactive desktop is available");
    return;
  }
  const int sw = bounds.right - bounds.left, sh = bounds.bottom - bounds.top;
  const auto [width, height] = EncodedSize(format, bounds);
  const int refresh_hz = RefreshRate(format.display);
  const int fps = (std::max)(5, (std::min)(format.fps, refresh_hz));
  if (format.color) {
    RunColor(format, width, height, fps, send, started, failed);
    return;
  }
  // A newly attached managed display may not present within the physical
  // display's 120 ms budget. Permanent failures still fall back immediately.
  const bool managed = format.display.empty() ? !virtual_display::Device().empty()
                                              : virtual_display::IsVirtualDevice(format.display);
  // strategy: W1
  const CaptureBackendPlan backend_plan =
      ChooseCaptureBackend(format.prefer_dxgi, FollowsInputDesktop(), format.require_extended_display, managed);
  auto desktop = std::make_unique<Desktop>(width, height, format.display, !backend_plan.allow_wgc_fallback);
  desktop->set_frame_rate(fps, refresh_hz);
  if (!desktop->ok()) {
    failed("Could not open the desktop for capture");
    return;
  }
  // OPENREMOTE_REMOTE_LOG=1: per-second capture statistics in %TEMP%.
  struct LogFile {
    FILE* f = nullptr;
    ~LogFile() { if (f) std::fclose(f); }
  } log_guard;
  {
    wchar_t flag[4] = {};
    if (::GetEnvironmentVariableW(L"OPENREMOTE_REMOTE_LOG", flag, 4) > 0) {
      wchar_t dir[MAX_PATH] = {};
      ::GetTempPathW(MAX_PATH, dir);
      // Shared, so it can be read while a session runs.
      log_guard.f = _wfsopen((std::wstring(dir) + L"openremote_remote.log").c_str(), L"a", _SH_DENYNO);
    }
  }
  FILE* log = log_guard.f;
  auto log_ts = [](char (&buf)[32]) {
    SYSTEMTIME st{};
    ::GetLocalTime(&st);
    std::snprintf(buf, sizeof(buf), "%02u:%02u:%02u.%03u", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds);
  };
  // Shared with the GPU encoder's output thread.
  std::atomic<size_t> bytes{0};
  std::atomic<int> refused{0};
  auto counting_send = [&bytes, &refused, &send](const uint8_t* data, size_t size) {
    bytes += size;
    const bool ok = send(data, size);
    if (!ok) ++refused;
    return ok;
  };
  std::vector<uint8_t> frame(static_cast<size_t>(width) * height * 3 / 2);
  auto make_encoder = [&](ID3D11Device* device) {
    return std::make_unique<VideoEncoder>(width, height, fps, bitrate_, true, counting_send, device, format.hevc,
                                          format.av1, 0, log);
  };

  // The capture texture and encoder must use the same D3D device. WGC has
  // its own device; DXGI can change adapters when the active display changes.
  GpuNv12 gpu;
  ID3D11Texture2D* gpu_frame = nullptr;
  ComPtr<ID3D11Device> dxgi_encoder_device;
  std::unique_ptr<VideoEncoder> encoder;
  bool use_gpu = false;
  auto update_names = [&](bool notify) {
    if (!encoder) return;
    const EncoderTelemetry next_telemetry = encoder->telemetry(use_gpu);
    const std::string next_encoder = next_telemetry.encoder;
    const std::string next_capture = CaptureName(*desktop);
    bool changed = false;
    {
      std::lock_guard<std::mutex> lock(names_mutex_);
      if (next_encoder != encoder_name_ || next_capture != capture_name_ ||
          !(next_telemetry == encoder_telemetry_)) {
        encoder_name_ = next_encoder;
        capture_name_ = next_capture;
        encoder_telemetry_ = next_telemetry;
        changed = true;
      }
    }
    if (notify && changed && pipeline_changed) pipeline_changed(next_encoder, next_capture);
  };
  auto start_dxgi_gpu = [&](ID3D11Texture2D* texture, bool& fresh) {
    auto* device = desktop->dxgi_device();
    GpuNv12 next;
    if (!next.Init(device, width, height)) return false;
    auto* converted = desktop->ConvertDxgi(next, texture, cursor_, fresh);
    if (!converted) return false;
    // Some hardware encoders only allow one instance at this size.
    encoder.reset();
    encoder = make_encoder(device);
    if (!encoder->ok() || !encoder->gpu_input()) return false;
    gpu = std::move(next);
    gpu_frame = converted;
    dxgi_encoder_device = device;
    desktop->StopWgc();
    use_gpu = true;
    keyframe_ = true;
    return true;
  };
  auto use_dxgi_memory = [&] {
    encoder.reset();
    gpu_frame = nullptr;
    gpu = GpuNv12{};
    desktop->DiscardDxgiTexture();
    dxgi_encoder_device.Reset();
    use_gpu = false;
    encoder = make_encoder(nullptr);
    keyframe_ = true;
  };

  // Try DXGI GPU first across all displays (adapter-matched device, 0.15 ms
  // capture latency, monotonic timestamps, 1:1 present pacing). User-mode
  // physical displays fall back automatically to WGC GPU when DXGI is
  // unavailable (hybrid GPU, rotated display, HDR-on-SDR, DD slots exhausted);
  // SYSTEM helper and extended/multiscreen paths stay strict DXGI.
  const bool prefer_dxgi = backend_plan.try_dxgi_first;
  const bool allow_dxgi_retry = !backend_plan.allow_wgc_fallback;
  const auto no_dxgi_retry = std::chrono::steady_clock::time_point::max();
  auto retry_dxgi_gpu = no_dxgi_retry;
  int dxgi_fast_retries = 0;
  bool dxgi_gpu_rejected = false;
  bool have_first = false;
  if (prefer_dxgi) {
    desktop->SyncInputDesktop();
    // A newly enabled virtual display (IddCx/MttVDD) or a fresh mode change
    // typically takes ~60–450 ms before DWM presents the first DXGI frame;
    // falling back early wastes ~550 ms creating a throwaway CPU encoder before
    // upgrading. Retry in 50 ms slices up to startup_retry_ms total; an
    // already-active display returns on the first slice with zero added delay.
    // Skip retrying on non-Default desktops (Winlogon) or permanent DXGI errors.
    const std::string desk_name = FollowsInputDesktop() ? InputDesktopName() : std::string{};
    const bool allow_startup_retry = desk_name.empty() || desk_name == "Default";
    const auto startup_deadline = std::chrono::steady_clock::now() +
                                  std::chrono::milliseconds(allow_startup_retry ? backend_plan.startup_retry_ms : 0);
    while (!stop_) {
      bool fresh = false;
      const auto now = std::chrono::steady_clock::now();
      const auto rem_ms = std::chrono::duration_cast<std::chrono::milliseconds>(startup_deadline - now).count();
      const UINT slice_ms = allow_startup_retry
                                ? static_cast<UINT>(std::clamp<long long>(rem_ms, 1, 50))
                                : 50u;
      if (auto* texture = desktop->ReadDxgiTexture(fresh, true, nullptr, slice_ms)) {
        have_first = start_dxgi_gpu(texture, fresh);
        if (!have_first) {
          dxgi_gpu_rejected = true;
          desktop->DiscardDxgiTexture();
        }
        break;
      }
      if (!allow_startup_retry || desktop->dxgi_permanent_error()) break;
      const auto after = std::chrono::steady_clock::now();
      if (after >= startup_deadline) break;
      if (!desktop->has_dxgi()) {
        desktop->ClearDxgiRetry();
        const auto left_ms = std::chrono::duration_cast<std::chrono::milliseconds>(startup_deadline - after).count();
        if (left_ms <= 0) break;
        std::this_thread::sleep_for(std::chrono::milliseconds((std::min)(30LL, left_ms)));
      }
    }
    if (!have_first && !dxgi_gpu_rejected && allow_dxgi_retry) {
      retry_dxgi_gpu = std::chrono::steady_clock::now() + std::chrono::milliseconds(250);
      dxgi_fast_retries = 3;
    }
  }
  if (!have_first) {
    encoder.reset();
    for (int i = 0; i < 100 && !stop_ && !(have_first = desktop->Read(cursor_, frame)); ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    if (allow_dxgi_retry && have_first && !dxgi_gpu_rejected && desktop->dxgi_has_frame()) {
      bool fresh = false;
      if (auto* texture = desktop->PromoteStagingToDxgiTexture()) {
        if (start_dxgi_gpu(texture, fresh)) {
          retry_dxgi_gpu = no_dxgi_retry;
          dxgi_fast_retries = 0;
        } else {
          dxgi_gpu_rejected = true;
          retry_dxgi_gpu = no_dxgi_retry;
          desktop->DiscardDxgiTexture();
          encoder.reset();
        }
      }
    }
    if (!use_gpu) encoder = make_encoder(desktop->wgc_device());
  }
  if (!encoder->ok()) {
    failed(encoder->error());
    return;
  }
  // The WGC probe already read the first picture to memory. Upload it once.
  if (auto* device = desktop->wgc_device();
      device && have_first && encoder->gpu_input() && gpu.Init(device, width, height)) {
    D3D11_TEXTURE2D_DESC desc{};
    desc.Width = width;
    desc.Height = height;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    D3D11_SUBRESOURCE_DATA data{desktop->last_bgra(), static_cast<UINT>(width) * 4, 0};
    ComPtr<ID3D11Texture2D> upload;
    if (SUCCEEDED(device->CreateTexture2D(&desc, &data, &upload))) gpu_frame = gpu.Convert(upload.Get(), width, height);
    use_gpu = gpu_frame != nullptr;
  }
  update_names(false);
  cadence_ceiling_ = fps;
  started(width, height);
  // Precise sleeps: the default 15.6 ms tick caps the frame rate near 48.
  ::timeBeginPeriod(1);
  HANDLE timer = ::CreateWaitableTimerExW(nullptr, nullptr, 0x00000002 /* HIGH_RESOLUTION */, TIMER_ALL_ACCESS);
  if (!timer) timer = ::CreateWaitableTimerW(nullptr, TRUE, nullptr);
  struct Period {
    HANDLE timer;
    ~Period() {
      ::timeEndPeriod(1);
      if (timer) ::CloseHandle(timer);
    }
  } period{timer};
  auto sleep_until = [this, timer](std::chrono::steady_clock::time_point when) {
    // strategy: S3
    const auto left = when - std::chrono::steady_clock::now();
    if (left <= std::chrono::steady_clock::duration::zero()) return;
    auto sleep = [&] {
      if (display_event_) {
        ::WaitForSingleObject(display_event_, static_cast<DWORD>(std::chrono::ceil<std::chrono::milliseconds>(left).count()));
      } else {
        std::this_thread::sleep_until(when);
      }
    };
    if (!timer) return sleep();
    LARGE_INTEGER due;
    due.QuadPart = -static_cast<LONGLONG>(std::chrono::duration_cast<std::chrono::nanoseconds>(left).count() / 100);
    if (::SetWaitableTimer(timer, &due, 0, nullptr, nullptr, FALSE)) {
      if (display_event_) {
        HANDLE events[] = {timer, display_event_};
        ::WaitForMultipleObjects(2, events, FALSE, INFINITE);
      } else {
        ::WaitForSingleObject(timer, INFINITE);
      }
    } else {
      sleep();
    }
  };
  auto deadline = std::chrono::steady_clock::now();
  const auto interval = std::chrono::microseconds(1000000 / fps);
  int misses = 0;
  if (log) {
    char ts[32];
    log_ts(ts);
    const auto startup_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - run_start).count();
    std::fprintf(log, "%s start %dx%d (screen %dx%d) fps %d bitrate %d encoder %s capture %s startup %lldms\n",
                 ts, width, height, sw, sh, fps, format.bitrate, encoder_name().c_str(), capture_name().c_str(),
                 static_cast<long long>(startup_ms));
    std::fflush(log);
  }
  constexpr int kSettleFrames = 6;
  int idle = 0, still = 0;
  bool replay_on_resume = false;
  int previous_cadence = 0;
  int cadence_phase = 0;
  int frames = 0, dxgi = 0, fresh_presents = 0;
  double read_ms = 0, encode_ms = 0;
  auto window = std::chrono::steady_clock::now();
  auto stats_window = window;
  auto switch_deadline = deadline;
  auto last_backend = or_log::Change::DxgiFailed;
  int64_t fallback_start = 0;
  while (!stop_) {
    if (backend_plan.fail_on_display_lost) {
      RECT current{};
      if (!virtual_display::Bounds(format.display, &current) ||
          (format.require_extended_display && current.left == 0 && current.top == 0)) {
        failed("second-display-lost");
        return;
      }
    }
    std::optional<BitrateChange> bitrate_change;
    {
      std::lock_guard<std::mutex> lock(bitrate_mutex_);
      bitrate_change.swap(bitrate_change_);
    }
    if (bitrate_change) {
      const auto prev_telemetry = encoder->telemetry(use_gpu);
      const bool applied = encoder->SetBitrate(bitrate_change->bitrate);
      if (applied) bitrate_ = bitrate_change->bitrate;
      if (!(encoder->telemetry(use_gpu) == prev_telemetry)) update_names(true);
      if (bitrate_change->complete) bitrate_change->complete(applied);
    }
    if (dxgi_encoder_device && desktop->SyncInputDesktop()) have_first = false;
    if (display_event_ && ::WaitForSingleObject(display_event_, 0) == WAIT_OBJECT_0) {
      std::optional<DisplayChange> change;
      {
        std::lock_guard<std::mutex> lock(display_mutex_);
        change.swap(display_change_);
        ::ResetEvent(display_event_);
      }
      if (change) {
        RECT target_bounds{};
        const bool compatible = (!use_gpu || dxgi_encoder_device) && !encoder->DisplaySwitchPending() &&
                                virtual_display::Bounds(change->display, &target_bounds) &&
                                EncodedSize(format, target_bounds) == std::make_pair(width, height) &&
                                CaptureFps(format, change->display) == fps;
        auto next = compatible
                        ? std::make_unique<Desktop>(width, height, change->display, !backend_plan.allow_wgc_fallback)
                        : nullptr;
        if (next) next->set_frame_rate(fps, RefreshRate(change->display));
        bool captured = false;
        if (next && next->ok()) {
          next->ReuseDxgiDevice(*desktop);
          if (dxgi_encoder_device) {
            bool fresh = false;
            auto* texture = next->ReadDxgiTexture(fresh);
            if (texture && next->dxgi_device() == dxgi_encoder_device.Get()) {
              if (auto* converted = next->ConvertDxgi(gpu, texture, cursor_, fresh)) {
                gpu_frame = converted;
                captured = true;
              }
            }
          } else {
            captured = next->Read(cursor_, frame);
          }
        }
        if (captured) {
          auto complete = std::move(change->complete);
          const std::string capture = CaptureName(*next);
          encoder->BeginDisplaySwitch([complete, width, height, capture] { complete(true, width, height, capture); });
          desktop = std::move(next);
          update_names(false);
          have_first = true;
          idle = 0;
          deadline = std::chrono::steady_clock::now();
          switch_deadline = deadline + std::chrono::milliseconds(350);
        } else {
          change->complete(false, 0, 0, {});
        }
      }
    }
    const bool switching = encoder->DisplaySwitchPending();
    if (switching && std::chrono::steady_clock::now() >= switch_deadline) {
      failed("The encoder did not produce a keyframe for the selected screen");
      return;
    }
    if (dxgi_encoder_device && !have_first && !switching && !video_paused_ && !replay_on_resume && !keyframe_.load()) {
      if (format.hevc && int64_t(width) * height >= 3840LL * 2160 && fps >= 90) {
        encoder->WaitForGpuInput(interval / 2);
      } else if (!encoder->uses_direct()) {
        // Avoid entering AcquireNextFrame(wait_ms) while an async MFT still
        // needs the shared D3D11 device lock to complete the in-flight frame.
        const auto wait_budget = (std::min)(interval * 3 / 4, std::chrono::microseconds(15000));
        encoder->WaitForAsyncOutput(wait_budget);
      }
    }
    const auto t0 = std::chrono::steady_clock::now();
    if (HANDLE arrived = desktop->frame_event(); arrived && !have_first) ::ResetEvent(arrived);
    bool read = have_first;
    bool fresh = true;
    bool dxgi_fresh = false;
    const bool try_dxgi_upgrade =
        prefer_dxgi && !switching && retry_dxgi_gpu != no_dxgi_retry &&
        (desktop->dxgi_has_frame() || t0 >= retry_dxgi_gpu);
    if (!have_first && (dxgi_encoder_device || try_dxgi_upgrade)) {
      if (!dxgi_encoder_device) {
        desktop->SyncInputDesktop();
        if (!desktop->has_dxgi() && dxgi_fast_retries > 0) desktop->ClearDxgiRetry();
      }
      fresh = false;
      bool waiting_frame = false;
      auto* texture = desktop->ReadDxgiTexture(fresh, cursor_, &waiting_frame);
      dxgi_fresh = fresh;
      if (texture && desktop->dxgi_device() == dxgi_encoder_device.Get()) {
        gpu_frame = desktop->ConvertDxgi(gpu, texture, cursor_, fresh, gpu_frame);
        read = gpu_frame != nullptr;
      } else if (texture && !switching) {
        read = start_dxgi_gpu(texture, fresh);
        if (read) {
          retry_dxgi_gpu = no_dxgi_retry;
          dxgi_fast_retries = 0;
          update_names(true);
          if (log) {
            char ts[32];
            log_ts(ts);
            const auto since_start_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - run_start).count();
            std::fprintf(log, "%s DXGI GPU capture ready (%s / %s, +%lldms, %s)\n",
                         ts, encoder_name().c_str(), capture_name().c_str(),
                         static_cast<long long>(since_start_ms),
                         gpu.uses_shader() ? "color shader" : "video processor");
            std::fflush(log);
          }
        }
      }
      if (!read) {
        if (switching) {
          failed("DXGI capture lost during the display switch");
          return;
        }
        if (texture || (backend_plan.allow_wgc_fallback && desktop->dxgi_permanent_error())) {
          retry_dxgi_gpu = no_dxgi_retry;
          dxgi_fast_retries = 0;
        } else if (waiting_frame) {
          // DXGI duplication is alive (have_ == true) and simply timed out on
          // a still screen; do not treat timeout as failure or defer 2 s.
          retry_dxgi_gpu = t0;
        } else if (dxgi_fast_retries > 0) {
          --dxgi_fast_retries;
          retry_dxgi_gpu = t0 + std::chrono::milliseconds(250);
        } else {
          retry_dxgi_gpu = t0 + std::chrono::seconds(2);
        }
        if (dxgi_encoder_device || !encoder->ok() || encoder->gpu_input()) {
          use_dxgi_memory();
          if (!encoder->ok()) {
            failed(encoder->error());
            return;
          }
          update_names(true);
          if (log) {
            char ts[32];
            log_ts(ts);
            std::fprintf(log, "%s DXGI GPU capture unavailable; using memory path (%s / %s)\n",
                         ts, encoder_name().c_str(), capture_name().c_str());
            std::fflush(log);
          }
        } else if (!waiting_frame) {
          desktop->DiscardDxgiTexture();
        }
      }
    }
    if (!have_first && use_gpu && !dxgi_encoder_device) {
      bool broken = false;
      const int got = desktop->ReadGpu(cursor_, [&](ID3D11Texture2D* texture, int w, int h) {
        if (ID3D11Texture2D* nv12 = gpu.Convert(texture, w, h)) {
          gpu_frame = nv12;
        } else {
          broken = true;
        }
      });
      if (got < 0 || broken) {
        // Back to the memory path for good.
        if (log) std::fprintf(log, "gpu path off (%s)\n", broken ? "convert" : "capture");
        use_gpu = false;
        gpu_frame = nullptr;
        update_names(true);
      } else {
        read = gpu_frame != nullptr;
        fresh = got == 1;
      }
    }
    if (!read && !use_gpu) {
      read = desktop->Read(cursor_, frame, &fresh);
      dxgi_fresh = read && desktop->used_dxgi() && fresh;
      if (read) update_names(true);
    }
    if (read) {
      const auto backend = std::strcmp(desktop->path(), "dxgi") == 0 ? or_log::Change::Dxgi :
          std::strcmp(desktop->path(), "wgc") == 0 ? or_log::Change::Wgc : or_log::Change::Gdi;
      if (backend != last_backend) {
        const auto stamp = or_log::Millis();
        if (backend == or_log::Change::Wgc && !fallback_start) fallback_start = stamp;
        or_log::Observe(backend, fallback_start ? stamp - fallback_start : 0);
        if (backend == or_log::Change::Dxgi) fallback_start = 0;
        last_backend = backend;
      }
    }
    if (desktop->used_dxgi() ? dxgi_fresh : (read && fresh)) ++fresh_presents;
    have_first = false;
    const auto t1 = std::chrono::steady_clock::now();
    read_ms += std::chrono::duration<double, std::milli>(t1 - t0).count();
    const double stats_secs = std::chrono::duration<double>(t1 - stats_window).count();
    if (stats_secs >= 1.0) {
      const std::optional<double> present_fps =
          stats_secs >= 0.2 ? std::optional<double>(fresh_presents / stats_secs) : std::nullopt;
      fresh_presents = 0;
      stats_window = t1;
      const auto capture = desktop->TakeCaptureDelay();
      const double encode = encoder->TakeEncodeAverage();
      std::function<void(std::optional<double>, double, const char*, std::optional<double>)> stats;
      {
        std::lock_guard<std::mutex> lock(stats_mutex_);
        stats = stats_;
      }
      if (stats) stats(capture, encode, desktop->path(), present_fps);
    }
    if (log && std::chrono::duration<double>(t1 - window).count() >= 1.0) {
      char ts[32];
      log_ts(ts);
      std::fprintf(log, "%s [%s] frames %d still %d dxgi %d read %.1fms encode %.1fms bytes %zu refused %d %s\n",
                   ts, desktop->path(), frames, still, dxgi, frames ? read_ms / frames : 0, frames ? encode_ms / frames : 0,
                   bytes.load(), refused.load(), desktop->dxgi_error().c_str());
      std::fflush(log);
      frames = dxgi = still = 0;
      refused = 0;
      read_ms = encode_ms = 0;
      bytes = 0;
      window = t1;
    }
    // A still screen: a few more passes over the same picture let the
    // encoder sharpen it, then nothing is sent until something changes (or
    // the viewer asks for a keyframe).
    // strategy: W3
    idle = fresh ? 0 : idle + 1;
    const int cadence = video_cadence_.load();
    if (cadence != previous_cadence) {
      previous_cadence = cadence;
      cadence_phase = fps - cadence;
    }
    const bool force_picture = replay_on_resume || keyframe_.load() || switching;
    const bool paused = video_paused_.load() && !switching;
    bool cadence_due = true;
    if (read && !paused && !force_picture && cadence > 0 && cadence < fps) {
      // Spread samples over source presents. Rounding an interval to the
      // next source tick would turn 90 -> 60 into every other (45) frame.
      cadence_phase += cadence;
      cadence_due = cadence_phase >= fps;
      if (cadence_due) cadence_phase -= fps;
    }
    if (read && paused) {
      // Keep acquiring while the queue drains so resume encodes the latest image.
      replay_on_resume = true;
      misses = 0;
    } else if (read && (!cadence_due || (idle > kSettleFrames && !force_picture))) {
      misses = 0;
      ++still;
    } else if (!read) {
      // Locked or switching desktops (UAC, Ctrl+Alt+Del) stop GDI for a while.
      // Without the desktop helper a locked PC cannot be captured at all
      // (this process cannot open the Winlogon desktop): wait for unlock.
      const bool secure = !FollowsInputDesktop() && InputDesktopName().empty();
      if (!secure && ++misses > fps * 10) {
        failed("Windows refused desktop capture");
        return;
      }
    } else {
      misses = 0;
      replay_on_resume = false;
      if (keyframe_.exchange(false) || switching) encoder->RequestKeyframe();
      ++frames;
      if (desktop->used_dxgi()) ++dxgi;
      const auto t2 = std::chrono::steady_clock::now();
      const int64_t captured_timing = desktop->TakeFrameTiming();
      const int64_t source_us = fresh && !switching && desktop->used_dxgi() ? captured_timing : 0;
      const EncoderTelemetry previous_telemetry = encoder->telemetry(use_gpu);
      const bool encoded = use_gpu && gpu_frame ? encoder->EncodeTexture(gpu_frame, source_us)
                                               : encoder->Encode(frame, source_us);
      if (encoded && !(previous_telemetry == encoder->telemetry(use_gpu))) {
        update_names(true);
        if (log) {
          std::fprintf(log, "encoder fallback: %s (%s) -> %s (%s) reason=%s\n",
                       previous_telemetry.encoder.c_str(), previous_telemetry.backend.c_str(),
                       encoder_name().c_str(), encoder->backend_name(), encoder->fallback_reason().c_str());
          std::fflush(log);
        }
      }
      if (!encoded) {
        const std::string error = encoder->error().empty() ? "Video encode failed" : encoder->error();
        const auto prior_history = encoder->fallback_history();
        const auto failed_backend = encoder->backend();
        if (log) std::fprintf(log, "encoder failed: %s\n", error.c_str());
        if (dxgi_encoder_device && !switching) {
          use_dxgi_memory();
          if (encoder->ok()) {
            encoder->InheritFallbackHistory(prior_history, failed_backend, "gpu_encode_failed");
            retry_dxgi_gpu = no_dxgi_retry;
            dxgi_fast_retries = 0;
            update_names(true);
            continue;
          }
          retry_dxgi_gpu = no_dxgi_retry;
          dxgi_fast_retries = 0;
        }
        // The GPU encoder gave up: carry on with the CPU one (H.264 only:
        // the session's codec cannot change).
        if (encoder->hardware() && !format.hevc && !format.av1 && !switching) {
          encoder.reset();
          encoder = std::make_unique<VideoEncoder>(width, height, fps, bitrate_, false, counting_send);
          use_gpu = false;
          gpu_frame = nullptr;
          if (encoder->ok()) {
            encoder->InheritFallbackHistory(prior_history, failed_backend, "hw_encode_failed");
            update_names(true);
            keyframe_ = true;
            continue;
          }
        }
        failed(error);
        return;
      }
      encode_ms += std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t2).count();
    }
    // strategy: W2
    HANDLE arrived = desktop->frame_event();
    if (!arrived) {
      if (desktop->used_dxgi() && desktop->dxgi_native_pace() && dxgi_fresh) {
        // Anchored directly to DXGI present arrival: AcquireNextFrame paces
        // 1:1 with DWM presents without timer-vs-refresh beat drift.
        deadline = t1;
        continue;
      }
      deadline = (std::max)(std::chrono::steady_clock::now(), deadline + interval);
      sleep_until(deadline);
      continue;
    }
    deadline = (std::max)(std::chrono::steady_clock::now(), deadline + interval);
    // WGC: encode as soon as a new frame lands (but no faster than the frame
    // rate); otherwise check again after one more interval.
    sleep_until(deadline - interval / 4);
    const auto left =
        std::chrono::duration_cast<std::chrono::milliseconds>(deadline + interval - std::chrono::steady_clock::now());
    const long long wait_ms = left.count() > 0 ? left.count() : 0;
    ::WaitForSingleObject(arrived, static_cast<DWORD>(wait_ms));
    deadline = (std::max)(deadline, std::chrono::steady_clock::now());
  }
}

}  // namespace openremote_native
