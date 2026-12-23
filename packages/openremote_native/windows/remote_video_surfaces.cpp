// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_media.h"
#include "decoded_picture.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <d3d11.h>
#include <d3d11_4.h>
#include <dxgi1_4.h>
#include <wrl/client.h>

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <string>
#include <mutex>
#include <thread>
#include <vector>

namespace openremote_native {

using Microsoft::WRL::ComPtr;

// MARK: - GPU surfaces

struct VideoSurfaces::Impl {
  // Showing, up to two waiting (smooth playback) and one being written.
  static constexpr int kSlots = 4;

  ComPtr<ID3D11Device> device;
  ComPtr<ID3D11DeviceContext> context;
  ComPtr<ID3D11VideoDevice> video;
  ComPtr<ID3D11VideoContext> video_context;
  ComPtr<ID3D11Query> done;
  bool multithread_protected = false;
  // The processor for the current input/output sizes.
  ComPtr<ID3D11VideoProcessorEnumerator> enumerator;
  ComPtr<ID3D11VideoProcessor> processor;
  UINT input_w = 0, input_h = 0;
  int out_w = 0, out_h = 0;
  bool color_bt709 = true, color_full = false, color_set = false;
  bool input_hdr = false;
  // Output slots (shared BGRA) and the set before the last resize, kept
  // alive in case the raster thread is still opening one of its handles.
  struct Slot {
    ComPtr<ID3D11Texture2D> texture;
    ComPtr<ID3D11VideoProcessorOutputView> view;
    HANDLE handle = nullptr;
    std::optional<FrameLatencyAnchor> timing;
    uint32_t serial = 0;
  };
  Slot slots[kSlots];
  Slot retired[kSlots];
  // Input views of the decoder's texture arrays.
  struct Input {
    ComPtr<ID3D11Texture2D> texture;
    UINT slice;
    ComPtr<ID3D11VideoProcessorInputView> view;
  };
  std::vector<Input> inputs;
  // NV12 from memory goes through these.
  ComPtr<ID3D11Texture2D> staging, upload;
  UINT upload_w = 0, upload_h = 0;

  std::mutex mutex;  // Guards the three below and slot handles/sizes.
  int latest = -1, showing = -1;
  int latest_w = 0, latest_h = 0;
  // Smooth playback (the 流畅优先 setting): Flutter takes
  // pictures in order, one per vsync, instead of only the newest, so a
  // display clock that drifts against the host's does not drop frames. At
  // most 2 wait; a backlog that lasts ~0.5 s drops one (bounded latency).
  bool fifo = false;
  std::deque<int> pending;
  int backlog = 0;
  struct Size {
    int w = 0, h = 0;
  } sizes[kSlots];

  bool Waiting(int slot) const { return std::find(pending.begin(), pending.end(), slot) != pending.end(); }

  bool Outputs(int w, int h) {
    if (slots[0].texture && w == out_w && h == out_h) return true;
    std::lock_guard<std::mutex> lock(mutex);
    for (int i = 0; i < kSlots; ++i) {
      retired[i] = std::move(slots[i]);
      slots[i] = Slot{};
    }
    latest = showing = -1;
    pending.clear();
    backlog = 0;
    out_w = out_h = 0;
    processor.Reset();
    for (auto& slot : slots) {
      D3D11_TEXTURE2D_DESC desc{};
      desc.Width = w;
      desc.Height = h;
      desc.MipLevels = 1;
      desc.ArraySize = 1;
      desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
      desc.SampleDesc.Count = 1;
      desc.Usage = D3D11_USAGE_DEFAULT;
      desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
      desc.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
      ComPtr<IDXGIResource> resource;
      if (FAILED(device->CreateTexture2D(&desc, nullptr, &slot.texture)) || FAILED(slot.texture.As(&resource)) ||
          FAILED(resource->GetSharedHandle(&slot.handle))) {
        slot = Slot{};
        return false;
      }
    }
    out_w = w;
    out_h = h;
    return true;
  }

  bool Processor(UINT in_w, UINT in_h, bool hdr) {
    if (processor && in_w == input_w && in_h == input_h && hdr == input_hdr) return true;
    processor.Reset();
    enumerator.Reset();
    inputs.clear();
    for (auto& slot : slots) slot.view.Reset();
    color_set = false;
    D3D11_VIDEO_PROCESSOR_CONTENT_DESC content{};
    content.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    content.InputWidth = in_w;
    content.InputHeight = in_h;
    content.OutputWidth = out_w;
    content.OutputHeight = out_h;
    content.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;
    if (FAILED(video->CreateVideoProcessorEnumerator(&content, &enumerator)) ||
        FAILED(video->CreateVideoProcessor(enumerator.Get(), 0, &processor))) {
      processor.Reset();
      return false;
    }
    ComPtr<ID3D11VideoContext1> colors;
    if (hdr) {
      // Only for the moment a menu covers the HDR window: the driver's plain
      // conversion will do, and not every driver has one.
      constexpr auto kFrom = DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_LEFT_P2020;
      constexpr auto kTo = DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
      ComPtr<ID3D11VideoProcessorEnumerator1> formats;
      BOOL supported = FALSE;
      if (FAILED(enumerator.As(&formats)) || FAILED(video_context.As(&colors)) ||
          FAILED(formats->CheckVideoProcessorFormatConversion(DXGI_FORMAT_P010, kFrom, DXGI_FORMAT_B8G8R8A8_UNORM, kTo,
                                                              &supported)) || !supported) {
        processor.Reset();
        return false;
      }
      colors->VideoProcessorSetStreamColorSpace1(processor.Get(), 0, kFrom);
      colors->VideoProcessorSetOutputColorSpace1(processor.Get(), kTo);
    }
    for (auto& slot : slots) {
      D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC out{};
      out.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
      if (FAILED(video->CreateVideoProcessorOutputView(slot.texture.Get(), enumerator.Get(), &out, &slot.view))) {
        processor.Reset();
        return false;
      }
    }
    // No auto processing (it can soften text or shift colours).
    video_context->VideoProcessorSetStreamAutoProcessingMode(processor.Get(), 0, FALSE);
    if (!hdr) {
      D3D11_VIDEO_PROCESSOR_COLOR_SPACE rgb{};
      rgb.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
      video_context->VideoProcessorSetOutputColorSpace(processor.Get(), &rgb);
    }
    input_w = in_w;
    input_h = in_h;
    input_hdr = hdr;
    return true;
  }

  ID3D11VideoProcessorInputView* InputView(ID3D11Texture2D* texture, UINT slice) {
    for (auto& input : inputs) {
      if (input.texture.Get() == texture && input.slice == slice) return input.view.Get();
    }
    if (inputs.size() >= 32) inputs.clear();
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC desc{};
    desc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    desc.Texture2D.ArraySlice = slice;
    Input input{texture, slice, nullptr};
    if (FAILED(video->CreateVideoProcessorInputView(texture, enumerator.Get(), &desc, &input.view))) return nullptr;
    inputs.push_back(std::move(input));
    return inputs.back().view.Get();
  }

  bool Present(ID3D11Texture2D* texture, UINT slice, int left, int top, int w, int h, bool bt709, bool full,
               bool hdr, std::optional<FrameLatencyAnchor> timing, uint32_t serial) {
    if (w <= 0 || h <= 0 || w > 8192 || h > 8192) return false;
    D3D11_TEXTURE2D_DESC desc{};
    texture->GetDesc(&desc);
    const bool format = hdr ? desc.Format == DXGI_FORMAT_P010
                            : desc.Format == DXGI_FORMAT_NV12 || desc.Format == DXGI_FORMAT_AYUV;
    if (!format || slice >= desc.ArraySize) return false;
    if (!Outputs(w, h) || !Processor(desc.Width, desc.Height, hdr)) return false;
    ID3D11VideoProcessorInputView* view = InputView(texture, slice);
    if (!view) return false;
    if (!hdr && (!color_set || bt709 != color_bt709 || full != color_full)) {
      D3D11_VIDEO_PROCESSOR_COLOR_SPACE yuv{};
      yuv.YCbCr_Matrix = bt709 ? 1 : 0;
      yuv.Nominal_Range = full ? D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255 : D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
      video_context->VideoProcessorSetStreamColorSpace(processor.Get(), 0, &yuv);
      color_bt709 = bt709;
      color_full = full;
      color_set = true;
    }
    const int slot = WritableSlot();
    const RECT from{left, top, left + w, top + h};
    const RECT to{0, 0, w, h};
    video_context->VideoProcessorSetStreamSourceRect(processor.Get(), 0, TRUE, &from);
    video_context->VideoProcessorSetStreamDestRect(processor.Get(), 0, TRUE, &to);
    video_context->VideoProcessorSetOutputTargetRect(processor.Get(), TRUE, &to);
    D3D11_VIDEO_PROCESSOR_STREAM stream{};
    stream.Enable = TRUE;
    stream.pInputSurface = view;
    if (FAILED(video_context->VideoProcessorBlt(processor.Get(), slots[slot].view.Get(), 0, 1, &stream))) return false;
    return Finish(slot, w, h, timing, serial);
  }

  int WritableSlot() {
    std::lock_guard<std::mutex> lock(mutex);
    int slot = 0;
    while (slot == latest || slot == showing || Waiting(slot)) ++slot;
    return slot;
  }

  bool Finish(int slot, int w, int h, std::optional<FrameLatencyAnchor> timing, uint32_t serial) {
    // Flutter samples the texture on another device. Finish the writes before publishing the handle.
    context->End(done.Get());
    context->Flush();
    const auto give_up = std::chrono::steady_clock::now() + std::chrono::milliseconds(100);
    HRESULT status;
    while ((status = context->GetData(done.Get(), nullptr, 0, 0)) == S_FALSE &&
           std::chrono::steady_clock::now() < give_up) {
      std::this_thread::yield();
    }
    if (status != S_OK) return false;
    std::lock_guard<std::mutex> lock(mutex);
    latest = slot;
    slots[slot].timing = timing;
    slots[slot].serial = serial;
    latest_w = w;
    latest_h = h;
    sizes[slot] = {w, h};
    // strategy: W10
    if (fifo) {
      pending.push_back(slot);
      if (pending.size() > 2) pending.pop_front();
    }
    return true;
  }

  ID3D11Texture2D* Upload(const uint8_t* nv12, int stride, int rows, int right, int bottom) {
    const UINT tw = static_cast<UINT>(right + 1) & ~1u, th = static_cast<UINT>(rows) & ~1u;
    if (tw > static_cast<UINT>(stride) || static_cast<UINT>(bottom) > th) return nullptr;
    if (!upload || tw != upload_w || th != upload_h) {
      staging.Reset();
      upload.Reset();
      D3D11_TEXTURE2D_DESC desc{};
      desc.Width = tw;
      desc.Height = th;
      desc.MipLevels = 1;
      desc.ArraySize = 1;
      desc.Format = DXGI_FORMAT_NV12;
      desc.SampleDesc.Count = 1;
      desc.Usage = D3D11_USAGE_STAGING;
      desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
      if (FAILED(device->CreateTexture2D(&desc, nullptr, &staging))) return nullptr;
      desc.Usage = D3D11_USAGE_DEFAULT;
      desc.CPUAccessFlags = 0;
      desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
      if (FAILED(device->CreateTexture2D(&desc, nullptr, &upload))) {
        desc.BindFlags = D3D11_BIND_RENDER_TARGET;
        if (FAILED(device->CreateTexture2D(&desc, nullptr, &upload))) return nullptr;
      }
      upload_w = tw;
      upload_h = th;
    }
    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(context->Map(staging.Get(), 0, D3D11_MAP_WRITE, 0, &mapped))) return nullptr;
    auto* out = static_cast<uint8_t*>(mapped.pData);
    for (UINT y = 0; y < th; ++y) std::memcpy(out + y * mapped.RowPitch, nv12 + static_cast<size_t>(y) * stride, tw);
    const uint8_t* chroma = nv12 + static_cast<size_t>(stride) * rows;
    uint8_t* out_chroma = out + static_cast<size_t>(mapped.RowPitch) * th;
    for (UINT y = 0; y < th / 2; ++y) {
      std::memcpy(out_chroma + y * mapped.RowPitch, chroma + static_cast<size_t>(y) * stride, tw);
    }
    context->Unmap(staging.Get(), 0);
    context->CopyResource(upload.Get(), staging.Get());
    return upload.Get();
  }
};

bool VideoSurfaces::ReadFrame(std::vector<uint8_t>* bgra, int* width, int* height) {
  Impl& d = *impl_;
  ComPtr<ID3D11Texture2D> source;
  int w = 0, h = 0;
  {
    std::lock_guard<std::mutex> lock(d.mutex);
    if (d.latest < 0 || !d.slots[d.latest].texture) return false;
    source = d.slots[d.latest].texture;
    w = d.latest_w;
    h = d.latest_h;
  }
  if (!source || w <= 0 || h <= 0) return false;
  D3D11_TEXTURE2D_DESC desc{};
  desc.Width = static_cast<UINT>(w);
  desc.Height = static_cast<UINT>(h);
  desc.MipLevels = 1;
  desc.ArraySize = 1;
  desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  desc.SampleDesc.Count = 1;
  desc.Usage = D3D11_USAGE_STAGING;
  desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  ComPtr<ID3D11Texture2D> staging;
  if (FAILED(d.device->CreateTexture2D(&desc, nullptr, &staging))) return false;
  d.context->CopyResource(staging.Get(), source.Get());
  D3D11_MAPPED_SUBRESOURCE mapped{};
  if (FAILED(d.context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped))) return false;
  const size_t row_bytes = static_cast<size_t>(w) * 4;
  bgra->resize(row_bytes * static_cast<size_t>(h));
  for (int y = 0; y < h; ++y) {
    std::memcpy(bgra->data() + static_cast<size_t>(y) * row_bytes,
                static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(y) * mapped.RowPitch, row_bytes);
  }
  d.context->Unmap(staging.Get(), 0);
  *width = w;
  *height = h;
  return true;
}

VideoSurfaces::VideoSurfaces() : impl_(std::make_unique<Impl>()) {}
VideoSurfaces::~VideoSurfaces() = default;

std::unique_ptr<VideoSurfaces> VideoSurfaces::Create(IDXGIAdapter* adapter) {
  std::unique_ptr<VideoSurfaces> surfaces(new VideoSurfaces());
  Impl& d = *surfaces->impl_;
  static const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1,
                                             D3D_FEATURE_LEVEL_10_0};
  const UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;
  HRESULT hr = ::D3D11CreateDevice(adapter, adapter ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
                                   levels, ARRAYSIZE(levels), D3D11_SDK_VERSION, &d.device, nullptr, &d.context);
  if (FAILED(hr) && adapter) {
    hr = ::D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags, levels, ARRAYSIZE(levels),
                             D3D11_SDK_VERSION, &d.device, nullptr, &d.context);
  }
  if (FAILED(hr)) return nullptr;
  // Media Foundation's decoder uses the device from its own threads.
  ComPtr<ID3D11Multithread> multithread;
  if (SUCCEEDED(d.context.As(&multithread))) {
    multithread->SetMultithreadProtected(TRUE);
    d.multithread_protected = multithread->GetMultithreadProtected();
  }
  D3D11_QUERY_DESC query{D3D11_QUERY_EVENT, 0};
  if (FAILED(d.device.As(&d.video)) || FAILED(d.context.As(&d.video_context)) ||
      FAILED(d.device->CreateQuery(&query, &d.done))) {
    return nullptr;
  }
  return surfaces;
}

ID3D11Device* VideoSurfaces::device() const { return impl_->device.Get(); }

bool VideoSurfaces::supports_concurrent_presentation() const { return impl_->multithread_protected; }

bool VideoSurfaces::Present(const DecodedPicture& p) {
  return impl_->Present(p.texture.Get(), p.slice, p.left, p.top, p.width, p.height, p.bt709, p.full_range, p.hdr,
                        p.timing, p.serial);
}

ID3D11Texture2D* VideoSurfaces::Upload(const uint8_t* nv12, int stride, int rows, int right, int bottom) {
  return impl_->Upload(nv12, stride, rows, right, bottom);
}

bool VideoSurfaces::Acquire(void** handle, int* width, int* height, int* slot, std::optional<FrameLatencyAnchor>* timing,
                            bool* more, uint32_t* serial) {
  auto& d = *impl_;
  std::lock_guard<std::mutex> lock(d.mutex);
  if (more) *more = false;
  if (d.fifo) {
    if (!d.pending.empty()) {
      d.showing = d.pending.front();
      d.pending.pop_front();
      d.backlog = d.pending.empty() ? 0 : d.backlog + 1;
      if (d.backlog > 30) {
        d.pending.pop_front();
        d.backlog = 0;
      }
      if (more) *more = !d.pending.empty();
    }
    if (d.showing < 0) return false;
  } else {
    if (d.latest < 0) return false;
    d.showing = d.latest;
  }
  if (timing) {
    *timing = d.slots[d.showing].timing;
    d.slots[d.showing].timing.reset();
  }
  if (slot) *slot = d.showing;
  if (serial) *serial = d.slots[d.showing].serial;
  *handle = d.slots[d.showing].handle;
  *width = d.sizes[d.showing].w;
  *height = d.sizes[d.showing].h;
  return *handle != nullptr;
}

void VideoSurfaces::SetSmooth(bool on) {
  std::lock_guard<std::mutex> lock(impl_->mutex);
  impl_->fifo = on;
  impl_->pending.clear();
  impl_->backlog = 0;
}

}  // namespace openremote_native
