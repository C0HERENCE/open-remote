// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_media.h"
#include "remote_media_internal.h"
#include "frame_timing.h"
#include "h264_color.h"
#include "remote_amd_amf.h"
#include "remote_ffmpeg.h"
#include "remote_nvenc.h"

#include <dxgi.h>
#include <mferror.h>
#include <share.h>
#include <wmcodecdsp.h>
#include <d3d11_1.h>

#include "gpu_nv12_shader.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <optional>
#include <string_view>
#include <thread>
#include <utility>

namespace openremote_native {

using Microsoft::WRL::ComPtr;

namespace media_internal {

namespace {
bool IsAnnexB(const uint8_t* b, size_t n) { return n >= 4 && !b[0] && !b[1] && (b[2] == 1 || (!b[2] && b[3] == 1)); }
bool HasRandomAccessPicture(const uint8_t* data, size_t size, bool hevc) {
  for (size_t i = 0; i + 4 < size; ++i) {
    if (data[i] || data[i + 1] || data[i + 2] || data[i + 3] != 1) continue;
    const int type = hevc ? (data[i + 4] >> 1) & 63 : data[i + 4] & 31;
    if (hevc ? type >= 16 && type <= 21 : type == 5) return true;
  }
  return false;
}

constexpr auto kDirectOpenWatchdog = std::chrono::milliseconds(3000);
constexpr auto kDirectEncodeWatchdog = std::chrono::milliseconds(300);
constexpr auto kDirectControlWatchdog = std::chrono::milliseconds(300);

std::string WideToUtf8Local(const wchar_t* text) {
  if (!text || !text[0]) return {};
  const int needed = ::WideCharToMultiByte(CP_UTF8, 0, text, -1, nullptr, 0, nullptr, nullptr);
  if (needed <= 1) return {};
  std::string out(static_cast<size_t>(needed - 1), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, text, -1, out.data(), needed, nullptr, nullptr);
  while (!out.empty() && (out.back() == ' ' || out.back() == '\t')) out.pop_back();
  return out;
}

std::string FormatDriverVersion(LARGE_INTEGER umd_version) {
  if (umd_version.QuadPart == 0) return {};
  char buf[64];
  std::snprintf(buf, sizeof(buf), "%u.%u.%u.%u",
                static_cast<unsigned>(HIWORD(umd_version.HighPart)),
                static_cast<unsigned>(LOWORD(umd_version.HighPart)),
                static_cast<unsigned>(HIWORD(umd_version.LowPart)),
                static_cast<unsigned>(LOWORD(umd_version.LowPart)));
  return buf;
}

bool DirectRuntimePresent(EncoderBackend backend) {
  if (backend == EncoderBackend::Amf) {
    HMODULE mod = ::LoadLibraryExW(L"amfrt64.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!mod) return false;
    ::FreeLibrary(mod);
    return true;
  }
  if (backend == EncoderBackend::NvencSdk) {
    HMODULE mod = ::LoadLibraryExW(L"nvEncodeAPI64.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!mod) mod = ::LoadLibraryW(L"nvEncodeAPI64.dll");
    if (!mod) return false;
    ::FreeLibrary(mod);
    return true;
  }
  if (IsFfmpegBackend(backend)) {
    return FfmpegEncoder::Available();
  }
  return false;
}
}  // namespace

// MARK: - GPU BGRA to NV12

void GpuNv12::ResetShader() {
  shader_ready_ = false;
  shader_checked_ = false;
  using_shader_ = false;
  cs_direct_.Reset();
  cs_scale_.Reset();
  sampler_.Reset();
  cbuffer_.Reset();
  input_srv_.Reset();
  retained_srv_.Reset();
  for (auto& view : y_uavs_) view.Reset();
  for (auto& view : uv_uavs_) view.Reset();
}

bool GpuNv12::UseShaderFor(DXGI_FORMAT format) const {
  return shader_ready_ && color_ == 0 &&
         (format == DXGI_FORMAT_B8G8R8A8_UNORM || format == DXGI_FORMAT_R8G8B8A8_UNORM);
}

bool GpuNv12::InitShader() {
  ResetShader();
  if (color_ != 0 || width_ <= 0 || height_ <= 0 || (width_ & 1) || (height_ & 1)) return false;
  if (device_->GetFeatureLevel() < D3D_FEATURE_LEVEL_11_0) return false;
  if (FAILED(device_->CreateComputeShader(kGpuNv12CsDirect, sizeof(kGpuNv12CsDirect), nullptr, &cs_direct_)) ||
      FAILED(device_->CreateComputeShader(kGpuNv12CsScale, sizeof(kGpuNv12CsScale), nullptr, &cs_scale_))) {
    ResetShader();
    return false;
  }
  D3D11_SAMPLER_DESC sdesc{};
  sdesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
  sdesc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
  sdesc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
  sdesc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
  sdesc.ComparisonFunc = D3D11_COMPARISON_NEVER;
  sdesc.MaxLOD = D3D11_FLOAT32_MAX;
  if (FAILED(device_->CreateSamplerState(&sdesc, &sampler_))) {
    ResetShader();
    return false;
  }
  D3D11_BUFFER_DESC cdesc{};
  cdesc.ByteWidth = sizeof(uint32_t) * 8;
  cdesc.Usage = D3D11_USAGE_DEFAULT;
  cdesc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
  if (FAILED(device_->CreateBuffer(&cdesc, nullptr, &cbuffer_))) {
    ResetShader();
    return false;
  }
  for (int i = 0; i < kRing; ++i) {
    D3D11_TEXTURE2D_DESC td{};
    ring_[i]->GetDesc(&td);
    if ((td.BindFlags & D3D11_BIND_UNORDERED_ACCESS) == 0) {
      ResetShader();
      return false;
    }
    D3D11_UNORDERED_ACCESS_VIEW_DESC y_desc{};
    y_desc.Format = DXGI_FORMAT_R8_UNORM;
    y_desc.ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D;
    D3D11_UNORDERED_ACCESS_VIEW_DESC uv_desc{};
    uv_desc.Format = DXGI_FORMAT_R8G8_UNORM;
    uv_desc.ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D;
    if (FAILED(device_->CreateUnorderedAccessView(ring_[i].Get(), &y_desc, &y_uavs_[i])) ||
        FAILED(device_->CreateUnorderedAccessView(ring_[i].Get(), &uv_desc, &uv_uavs_[i]))) {
      ResetShader();
      return false;
    }
  }
  shader_ready_ = true;
  return true;
}

bool GpuNv12::ShaderAccurate() {
  // 8x8 blocks, so samples in a block's middle never mix two colors.
  static constexpr uint8_t kColors[16][3] = {
      {0, 0, 0},     {255, 255, 255}, {255, 0, 0},   {0, 255, 0},   {0, 0, 255},     {255, 255, 0},
      {0, 255, 255}, {255, 0, 255},   {16, 16, 16},  {64, 64, 64},  {128, 128, 128}, {200, 200, 200},
      {200, 80, 40}, {40, 120, 200},  {90, 160, 70}, {240, 200, 170}};
  constexpr UINT kSide = 32, kBlock = 8;
  std::vector<uint8_t> pixels(kSide * kSide * 4);
  for (UINT y = 0; y < kSide; ++y) {
    for (UINT x = 0; x < kSide; ++x) {
      const uint8_t* rgb = kColors[(y / kBlock) * 4 + x / kBlock];
      uint8_t* p = &pixels[(y * kSide + x) * 4];
      p[0] = rgb[2], p[1] = rgb[1], p[2] = rgb[0], p[3] = 255;
    }
  }
  D3D11_TEXTURE2D_DESC desc{};
  desc.Width = desc.Height = kSide;
  desc.MipLevels = desc.ArraySize = 1;
  desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  desc.SampleDesc.Count = 1;
  desc.Usage = D3D11_USAGE_IMMUTABLE;
  desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
  const D3D11_SUBRESOURCE_DATA data{pixels.data(), kSide * 4, 0};
  ComPtr<ID3D11Texture2D> source;
  ComPtr<ID3D11ShaderResourceView> view;
  if (FAILED(device_->CreateTexture2D(&desc, &data, &source)) ||
      FAILED(device_->CreateShaderResourceView(source.Get(), nullptr, &view))) {
    return false;
  }
  // 1:1 through CsDirect, then doubled through CsScale.
  for (const UINT scale : {1u, 2u}) {
    const UINT side = kSide * scale;
    D3D11_TEXTURE2D_DESC out{};
    ring_[0]->GetDesc(&out);  // Same bind flags as the real output.
    out.Width = out.Height = side;
    ComPtr<ID3D11Texture2D> target, staging;
    ComPtr<ID3D11UnorderedAccessView> y_view, uv_view;
    D3D11_UNORDERED_ACCESS_VIEW_DESC uav{};
    uav.ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D;
    uav.Format = DXGI_FORMAT_R8_UNORM;
    if (FAILED(device_->CreateTexture2D(&out, nullptr, &target)) ||
        FAILED(device_->CreateUnorderedAccessView(target.Get(), &uav, &y_view))) {
      return false;
    }
    uav.Format = DXGI_FORMAT_R8G8_UNORM;
    if (FAILED(device_->CreateUnorderedAccessView(target.Get(), &uav, &uv_view))) return false;
    out.Usage = D3D11_USAGE_STAGING;
    out.BindFlags = 0;
    out.MiscFlags = 0;
    out.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(device_->CreateTexture2D(&out, nullptr, &staging))) return false;

    const uint32_t params[8] = {kSide, kSide, kSide, kSide, side, side, 0, 0};
    context_->UpdateSubresource(cbuffer_.Get(), 0, nullptr, params, 0, 0);
    ID3D11Buffer* cb = cbuffer_.Get();
    ID3D11SamplerState* samp = sampler_.Get();
    ID3D11ShaderResourceView* srv = view.Get();
    ID3D11UnorderedAccessView* uavs[2] = {y_view.Get(), uv_view.Get()};
    context_->CSSetShader(scale == 1 ? cs_direct_.Get() : cs_scale_.Get(), nullptr, 0);
    context_->CSSetConstantBuffers(0, 1, &cb);
    context_->CSSetSamplers(0, 1, &samp);
    context_->CSSetShaderResources(0, 1, &srv);
    context_->CSSetUnorderedAccessViews(0, 2, uavs, nullptr);
    context_->Dispatch((side / 2 + 15) / 16, (side / 2 + 15) / 16, 1);
    ID3D11UnorderedAccessView* null_uavs[2] = {nullptr, nullptr};
    ID3D11ShaderResourceView* null_srv = nullptr;
    context_->CSSetUnorderedAccessViews(0, 2, null_uavs, nullptr);
    context_->CSSetShaderResources(0, 1, &null_srv);
    context_->CopyResource(staging.Get(), target.Get());

    D3D11_MAPPED_SUBRESOURCE map{};
    if (FAILED(context_->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &map))) return false;
    const uint8_t* luma = static_cast<const uint8_t*>(map.pData);
    const uint8_t* chroma = luma + static_cast<size_t>(map.RowPitch) * side;
    bool accurate = true;
    for (UINT i = 0; i < 16; ++i) {
      const double r = kColors[i][0] / 255.0, g = kColors[i][1] / 255.0, b = kColors[i][2] / 255.0;
      const double y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      const double want[3] = {16 + 219 * y, 128 + 224 * (b - y) / 1.8556, 128 + 224 * (r - y) / 1.5748};
      const UINT cx = (i % 4 * kBlock + kBlock / 2) * scale, cy = (i / 4 * kBlock + kBlock / 2) * scale;
      const uint8_t* uv = chroma + static_cast<size_t>(map.RowPitch) * (cy / 2) + cx / 2 * 2;
      const uint8_t got[3] = {luma[static_cast<size_t>(map.RowPitch) * cy + cx], uv[0], uv[1]};
      for (int k = 0; k < 3; ++k) accurate &= got[k] >= want[k] - 1.5 && got[k] <= want[k] + 1.5;
    }
    context_->Unmap(staging.Get(), 0);
    if (!accurate) return false;
  }
  return true;
}

bool GpuNv12::Init(ID3D11Device* device, int width, int height, uint8_t color) {
  ResetShader();
  processor_.Reset();
  enumerator_.Reset();
  input_.Reset();
  input_view_.Reset();
  retained_.Reset();
  retained_view_.Reset();
  for (auto& view : output_views_) view.Reset();
  source_ = {};
  content_w_ = 0;
  content_h_ = 0;
  next_ = 0;
  device_ = device;
  color_ = color;
  width_ = width;
  height_ = height;
  device_->GetImmediateContext(&context_);
  const bool have_video = SUCCEEDED(device_.As(&video_)) && SUCCEEDED(context_.As(&video_context_));
  if (color_ != 0 && !have_video) return false;
  for (auto& texture : ring_) {
    D3D11_TEXTURE2D_DESC desc{};
    desc.Width = width;
    desc.Height = height;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = color == 1 ? DXGI_FORMAT_AYUV : color == 2 ? DXGI_FORMAT_P010 : DXGI_FORMAT_NV12;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    HRESULT hr = E_FAIL;
    if (color == 0) {
      const UINT attempts[] = {
          D3D11_BIND_UNORDERED_ACCESS | D3D11_BIND_RENDER_TARGET | D3D11_BIND_VIDEO_ENCODER,
          D3D11_BIND_UNORDERED_ACCESS | D3D11_BIND_RENDER_TARGET,
          D3D11_BIND_RENDER_TARGET | D3D11_BIND_VIDEO_ENCODER,
          D3D11_BIND_RENDER_TARGET,
      };
      for (UINT flags : attempts) {
        desc.BindFlags = flags;
        hr = device_->CreateTexture2D(&desc, nullptr, &texture);
        if (SUCCEEDED(hr)) break;
      }
    } else {
      desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_VIDEO_ENCODER;
      hr = device_->CreateTexture2D(&desc, nullptr, &texture);
      if (FAILED(hr)) {
        desc.BindFlags = D3D11_BIND_RENDER_TARGET;
        hr = device_->CreateTexture2D(&desc, nullptr, &texture);
      }
    }
    if (FAILED(hr)) return false;
  }
  if (color_ == 0) InitShader();
  return shader_ready_ || have_video;
}

ID3D11Texture2D* GpuNv12::Convert(ID3D11Texture2D* bgra, int width, int height, const Overlay& overlay) {
  if (!Prepare(bgra, width, height)) return nullptr;
  context_->CopySubresourceRegion(input_.Get(), 0, 0, 0, 0, bgra, 0, nullptr);
  if (overlay && !overlay(input_.Get(), context_.Get())) return nullptr;
  return using_shader_ ? BlitShader(input_srv_.Get()) : Blit(input_view_.Get());
}

ID3D11Texture2D* GpuNv12::ConvertRetained(ID3D11Texture2D* bgra, int width, int height) {
  if (!Prepare(bgra, width, height)) return nullptr;
  if (using_shader_) {
    if (retained_.Get() != bgra) {
      retained_ = bgra;
      retained_srv_.Reset();
      D3D11_TEXTURE2D_DESC desc{};
      bgra->GetDesc(&desc);
      if ((desc.BindFlags & D3D11_BIND_SHADER_RESOURCE) != 0) {
        D3D11_SHADER_RESOURCE_VIEW_DESC srv{};
        srv.Format = desc.Format;
        srv.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
        srv.Texture2D.MipLevels = 1;
        device_->CreateShaderResourceView(bgra, &srv, &retained_srv_);
      }
    }
    if (retained_srv_) return BlitShader(retained_srv_.Get());
    return Convert(bgra, width, height);
  }
  if (retained_.Get() != bgra) {
    retained_ = bgra;
    retained_view_.Reset();
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC desc{};
    desc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    video_->CreateVideoProcessorInputView(bgra, enumerator_.Get(), &desc, &retained_view_);
  }
  if (retained_view_) {
    if (auto* result = Blit(retained_view_.Get())) return result;
    retained_view_.Reset();
  }
  return Convert(bgra, width, height);
}

ID3D11Texture2D* GpuNv12::BlitShader(ID3D11ShaderResourceView* input) {
  if (!input) return nullptr;
  next_ = (next_ + 1) % kRing;
  const bool direct = content_w_ == width_ && content_h_ == height_;
  ID3D11Buffer* cb = cbuffer_.Get();
  ID3D11SamplerState* samp = sampler_.Get();
  ID3D11UnorderedAccessView* uavs[2] = {y_uavs_[next_].Get(), uv_uavs_[next_].Get()};
  context_->CSSetShader(direct ? cs_direct_.Get() : cs_scale_.Get(), nullptr, 0);
  context_->CSSetConstantBuffers(0, 1, &cb);
  if (!direct) context_->CSSetSamplers(0, 1, &samp);
  context_->CSSetShaderResources(0, 1, &input);
  context_->CSSetUnorderedAccessViews(0, 2, uavs, nullptr);
  context_->Dispatch(static_cast<UINT>((width_ / 2 + 15) / 16), static_cast<UINT>((height_ / 2 + 15) / 16), 1);

  ID3D11UnorderedAccessView* null_uavs[2] = {nullptr, nullptr};
  ID3D11ShaderResourceView* null_srv = nullptr;
  context_->CSSetUnorderedAccessViews(0, 2, null_uavs, nullptr);
  context_->CSSetShaderResources(0, 1, &null_srv);
  return ring_[next_].Get();
}

ID3D11Texture2D* GpuNv12::Blit(ID3D11VideoProcessorInputView* input) {
  next_ = (next_ + 1) % kRing;
  D3D11_VIDEO_PROCESSOR_STREAM stream{};
  stream.Enable = TRUE;
  stream.pInputSurface = input;
  if (FAILED(video_context_->VideoProcessorBlt(processor_.Get(), output_views_[next_].Get(), 0, 1, &stream))) {
    return nullptr;
  }
  return ring_[next_].Get();
}

bool GpuNv12::Prepare(ID3D11Texture2D* bgra, int width, int height) {
  D3D11_TEXTURE2D_DESC source{};
  bgra->GetDesc(&source);
  if (UseShaderFor(source.Format) && !shader_checked_) {
    // Without the video processor there is nothing better to fall back to.
    const bool accurate = ShaderAccurate();
    shader_checked_ = true;
    if (!accurate && video_ && video_context_) shader_ready_ = false;
  }
  const bool want_shader = UseShaderFor(source.Format);
  if ((want_shader ? using_shader_ : (processor_ != nullptr && !using_shader_)) &&
      source.Width == source_.Width && source.Height == source_.Height &&
      source.Format == source_.Format && width == content_w_ && height == content_h_) {
    return true;
  }
  processor_.Reset();
  using_shader_ = false;
  input_.Reset();
  input_view_.Reset();
  input_srv_.Reset();
  retained_.Reset();
  retained_view_.Reset();
  retained_srv_.Reset();
  for (auto& view : output_views_) view.Reset();
  source_ = source;
  content_w_ = width;
  content_h_ = height;
  D3D11_TEXTURE2D_DESC desc = source;
  desc.Usage = D3D11_USAGE_DEFAULT;
  desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
  desc.CPUAccessFlags = 0;
  desc.MiscFlags = 0;
  desc.MipLevels = 1;
  desc.ArraySize = 1;
  if (FAILED(device_->CreateTexture2D(&desc, nullptr, &input_))) return false;
  if (want_shader) {
    D3D11_SHADER_RESOURCE_VIEW_DESC srv{};
    srv.Format = desc.Format;
    srv.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    srv.Texture2D.MipLevels = 1;
    if (SUCCEEDED(device_->CreateShaderResourceView(input_.Get(), &srv, &input_srv_))) {
      const uint32_t sw = (std::max)(source.Width, 1u);
      const uint32_t sh = (std::max)(source.Height, 1u);
      const uint32_t cw = static_cast<uint32_t>(std::clamp(width, 1, static_cast<int>(sw)));
      const uint32_t ch = static_cast<uint32_t>(std::clamp(height, 1, static_cast<int>(sh)));
      const uint32_t params[8] = {sw, sh, cw, ch, static_cast<uint32_t>(width_), static_cast<uint32_t>(height_), 0, 0};
      context_->UpdateSubresource(cbuffer_.Get(), 0, nullptr, params, 0, 0);
      using_shader_ = true;
      return true;
    }
  }
  if (!video_ || !video_context_) return false;
  D3D11_VIDEO_PROCESSOR_CONTENT_DESC content{};
  content.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
  content.InputWidth = source.Width;
  content.InputHeight = source.Height;
  content.OutputWidth = width_;
  content.OutputHeight = height_;
  content.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;
  if (FAILED(video_->CreateVideoProcessorEnumerator(&content, &enumerator_)) ||
      FAILED(video_->CreateVideoProcessor(enumerator_.Get(), 0, &processor_))) {
    processor_.Reset();
    return false;
  }
  D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC in{};
  in.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
  if (FAILED(video_->CreateVideoProcessorInputView(input_.Get(), enumerator_.Get(), &in, &input_view_))) {
    processor_.Reset();
    return false;
  }
  for (int i = 0; i < kRing; ++i) {
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC out{};
    out.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    if (FAILED(video_->CreateVideoProcessorOutputView(ring_[i].Get(), enumerator_.Get(), &out, &output_views_[i]))) {
      processor_.Reset();
      return false;
    }
  }
  // Full-range RGB in, BT.709 limited-range YUV out (what the CPU path
  // and the viewers assume).
  D3D11_VIDEO_PROCESSOR_COLOR_SPACE rgb{};
  rgb.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
  D3D11_VIDEO_PROCESSOR_COLOR_SPACE yuv{};
  yuv.YCbCr_Matrix = 1;
  yuv.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
  video_context_->VideoProcessorSetStreamColorSpace(processor_.Get(), 0, &rgb);
  video_context_->VideoProcessorSetOutputColorSpace(processor_.Get(), &yuv);
  if (color_) {
    ComPtr<ID3D11VideoProcessorEnumerator1> formats;
    ComPtr<ID3D11VideoContext1> color_context;
    BOOL supported = FALSE;
    const auto in_space = color_ == 2 ? DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709 : DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
    const auto out = color_ == 2 ? DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_LEFT_P2020 :
                                   DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709;
    const auto format = color_ == 2 ? DXGI_FORMAT_P010 : DXGI_FORMAT_AYUV;
    if (FAILED(enumerator_.As(&formats)) || FAILED(video_context_.As(&color_context)) ||
        FAILED(formats->CheckVideoProcessorFormatConversion(source.Format, in_space, format, out, &supported)) || !supported) {
      processor_.Reset();
      return false;
    }
    color_context->VideoProcessorSetStreamColorSpace1(processor_.Get(), 0, in_space);
    color_context->VideoProcessorSetOutputColorSpace1(processor_.Get(), out);
  }
  const RECT from{0, 0, width, height};
  const RECT to{0, 0, width_, height_};
  video_context_->VideoProcessorSetStreamSourceRect(processor_.Get(), 0, TRUE, &from);
  video_context_->VideoProcessorSetStreamDestRect(processor_.Get(), 0, TRUE, &to);
  video_context_->VideoProcessorSetOutputTargetRect(processor_.Get(), TRUE, &to);
  video_context_->VideoProcessorSetStreamFrameFormat(processor_.Get(), 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
  video_context_->VideoProcessorSetStreamAutoProcessingMode(processor_.Get(), 0, FALSE);
  return true;
}

// MARK: - Video encoder

VideoEncoder::VideoEncoder(int width, int height, int fps, int bitrate, bool hardware, Send send, ID3D11Device* device,
                           bool hevc, bool av1, uint8_t color, FILE* log)
    : width_(width), height_(height), fps_(fps), hevc_(hevc), av1_(av1), color_(color), encoder_log_(log), send_(std::move(send)) {
  gpu_info_ = QueryGpuAdapterInfo(device);
  hardware_device_ = device;
  bitrate_ = bitrate;
  backend_chain_ = PlanEncoderBackends(GpuVendorFromId(gpu_info_.vendor_id), hevc_, av1_, color_,
                                       hardware, device != nullptr);
  fallback_history_.Reset(backend_chain_.empty() ? EncoderBackend::Unknown : backend_chain_.front());
  OpenFromChain(0, bitrate, device);
}

void VideoEncoder::InheritFallbackHistory(const FallbackHistory& prior, EncoderBackend failed_backend,
                                          std::string_view reason) {
  fallback_history_ = prior;
  if (failed_backend != EncoderBackend::Unknown && !reason.empty()) {
    fallback_history_.RecordFailure(failed_backend, reason);
  }
  fallback_history_.RecordActive(active_backend_);
}

void VideoEncoder::LogEncoderEvent(const char* event, const char* detail) const {
  if (!encoder_log_) return;
  SYSTEMTIME st{};
  ::GetLocalTime(&st);
  std::fprintf(encoder_log_, "%02u:%02u:%02u.%03u [encoder] %s backend=%s name=%s fallback=%d reason=%s gpu=%s drv=%s%s%s\n",
               st.wHour, st.wMinute, st.wSecond, st.wMilliseconds, event,
               EncoderBackendName(active_backend_), name_.c_str(), fallback_history_.fell_back() ? 1 : 0,
               fallback_history_.summary().c_str(), gpu_info_.name.c_str(), gpu_info_.driver_version.c_str(),
               detail && detail[0] ? " detail=" : "", detail && detail[0] ? detail : "");
  std::fflush(encoder_log_);
}

void VideoEncoder::CloseDirect() {
  direct_.reset();
  if (direct_worker_) {
    direct_worker_->Stop(std::chrono::milliseconds(500));
    direct_worker_.reset();
  }
}

bool VideoEncoder::OpenFromChain(size_t start_index, int bitrate, ID3D11Device* device) {
  for (size_t i = start_index; i < backend_chain_.size(); ++i) {
    // strategy: W4
    const EncoderBackend candidate = backend_chain_[i];
    // strategy: W5
    std::string fail_reason;
    if (OpenBackend(candidate, bitrate, device, &fail_reason)) {
      chain_index_ = i;
      active_backend_ = candidate;
      fallback_history_.RecordActive(candidate);
      health_guard_.ResetForBackend();
      {
        std::lock_guard<std::mutex> lock(bitrate_guard_mutex_);
        bitrate_monitor_.Reset(bitrate, BitrateComplianceMonitor::Clock::now());
      }
      mft_reopen_for_bitrate_.store(false, std::memory_order_relaxed);
      LogEncoderEvent("active");
      return true;
    }
    fallback_history_.RecordFailure(candidate, fail_reason.empty() ? "open_failed" : fail_reason);
    LogEncoderEvent("open_failed", (std::string(EncoderBackendName(candidate)) + ":" +
                                    (fail_reason.empty() ? "open_failed" : fail_reason)).c_str());
  }
  ok_ = false;
  return false;
}

bool VideoEncoder::OpenBackend(EncoderBackend backend, int bitrate, ID3D11Device* device, std::string* fail_reason) {
  if (IsDirectBackend(backend)) {
    return OpenDirectBackend(backend, bitrate, device, fail_reason);
  }
  if (backend == EncoderBackend::Mft) {
    if (OpenHardware(bitrate, device)) {
      active_backend_ = EncoderBackend::Mft;
      return true;
    }
    if (fail_reason) *fail_reason = "mft_open_failed";
    return false;
  }
  if (backend == EncoderBackend::Software) {
    if (OpenSoftware(bitrate)) {
      active_backend_ = EncoderBackend::Software;
      return true;
    }
    if (fail_reason) *fail_reason = "sw_open_failed";
    return false;
  }
  if (fail_reason) *fail_reason = "unknown_backend";
  return false;
}

bool VideoEncoder::OpenDirectBackend(EncoderBackend backend, int bitrate, ID3D11Device* device,
                                     std::string* fail_reason) {
  if (!device) {
    if (fail_reason) *fail_reason = "no_d3d_device";
    return false;
  }
  Reset();
  auto worker = std::make_unique<WatchdogWorker>();
  ComPtr<ID3D11Device> held_device = device;
  struct OpenResult {
    std::shared_ptr<DirectEncoder> encoder;
    std::string label;
    std::string reason;
  };
  auto result = std::make_shared<OpenResult>();
  const char* codec = hevc_ ? "H.265 Main" : "H.264 High";
  const int w = width_;
  const int h = height_;
  const int fps = fps_;
  const bool hevc = hevc_;
  FILE* log = encoder_log_;

  const auto st = worker->Run([backend, held_device, w, h, fps, bitrate, hevc, log, codec, result]() -> bool {
    if (backend == EncoderBackend::NvencSdk) {
      auto enc = NvencEncoder::Open(held_device.Get(), w, h, fps, bitrate, hevc, log);
      if (!enc) {
        result->reason = "open_failed";
        return false;
      }
      result->encoder = std::shared_ptr<DirectEncoder>(std::move(enc));
      result->label = std::string(codec) + " \xC2\xB7 NVIDIA NVENC";
      return true;
    }
    if (backend == EncoderBackend::Amf) {
      auto enc = AmdAmfEncoder::Open(held_device.Get(), w, h, fps, bitrate, hevc, log);
      if (!enc) {
        result->reason = "open_failed";
        return false;
      }
      result->encoder = std::shared_ptr<DirectEncoder>(std::move(enc));
      result->label = std::string(codec) + " \xC2\xB7 AMD AMF";
      return true;
    }
    if (IsFfmpegBackend(backend)) {
      std::string ff_reason;
      auto enc = FfmpegEncoder::Open(held_device.Get(), w, h, fps, bitrate, hevc, &ff_reason);
      if (!enc) {
        result->reason = ff_reason.empty() ? "open_failed" : ff_reason;
        return false;
      }
      result->label = std::string(codec) + " \xC2\xB7 " + enc->name();
      result->encoder = std::shared_ptr<DirectEncoder>(std::move(enc));
      return true;
    }
    result->reason = "unsupported";
    return false;
  }, kDirectOpenWatchdog);

  if (st != WatchdogWorker::Status::Ok || !result->encoder) {
    if (fail_reason) {
      if (st == WatchdogWorker::Status::Timeout) *fail_reason = "open_timeout";
      else *fail_reason = result->reason.empty() ? "open_failed" : result->reason;
    }
    return false;
  }

  worker->HoldOwner(result->encoder);
  direct_ = std::move(result->encoder);
  direct_worker_ = std::move(worker);
  name_ = std::move(result->label);
  active_backend_ = backend;
  hardware_device_ = device;
  direct_keyframe_ = true;
  high_ = !hevc_;
  bitrate_ = bitrate;
  ok_ = true;
  return true;
}

bool VideoEncoder::ReopenCurrentBackend(int bitrate, const char* reason) {
  LogEncoderEvent("reopen", reason);
  std::string err;
  const EncoderBackend current = active_backend_;
  if (OpenBackend(current, bitrate, hardware_device_.Get(), &err)) {
    active_backend_ = current;
    fallback_history_.RecordActive(current);
    RequestKeyframe();
    {
      std::lock_guard<std::mutex> lock(bitrate_guard_mutex_);
      bitrate_monitor_.OnReopened(bitrate, BitrateComplianceMonitor::Clock::now());
    }
    mft_reopen_for_bitrate_.store(false, std::memory_order_relaxed);
    return true;
  }
  fallback_history_.RecordFailure(current, std::string(reason) + "_" + (err.empty() ? "reopen_failed" : err));
  if (OpenFromChain(chain_index_ + 1, bitrate, hardware_device_.Get())) {
    RequestKeyframe();
    return true;
  }
  return false;
}

bool VideoEncoder::OpenSoftware(int bitrate) {
  Reset();
  ok_ = false;
  if (hevc_ || av1_) {
    if (error_.empty()) error_ = av1_ ? "No GPU AV1 encoder" : "No GPU H.265 encoder";
    return false;
  }
  HRESULT hr = ::CoCreateInstance(CLSID_CMSH264EncoderMFT, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&encoder_));
  if (FAILED(hr)) {
    error_ = Failure("Windows H.264 encoder", hr);
    return false;
  }
  ok_ = Setup(bitrate);
  name_ = std::string(high_ ? "H.264 High" : "H.264") + " \xC2\xB7 CPU";
  return ok_;
}

VideoEncoder::~VideoEncoder() { Reset(); }

std::string VideoEncoder::error() {
  std::lock_guard<std::mutex> lock(mutex_);
  return error_;
}

// The producer checks readiness before selecting the most recent desktop frame.
void VideoEncoder::WaitForGpuInput(std::chrono::microseconds timeout) {
  if (direct_) return;
  std::unique_lock<std::mutex> lock(mutex_);
  wake_.wait_for(lock, timeout, [this] { return failed_ || need_input_ > 0; });
}

// Lets an async MFT finish its in-flight GPU encode before DXGI calls
// AcquireNextFrame(wait_ms) on the shared D3D11 device (which can hold the
// D3D11 multithread lock for the whole timeout and stall MFT output by 10-40 ms).
void VideoEncoder::WaitForAsyncOutput(std::chrono::microseconds timeout) {
  // strategy: W8
  if (direct_ || !async_ || timeout <= std::chrono::microseconds::zero()) return;
  std::unique_lock<std::mutex> lock(mutex_);
  if (failed_ || in_flight_ <= 0 || !async_wait_guard_.ShouldWait()) return;
  const bool drained = wake_.wait_for(lock, timeout, [this] { return failed_ || in_flight_ <= 0; });
  if (!failed_) async_wait_guard_.RecordResult(drained);
}

bool VideoEncoder::EncodeTextureDirect(ID3D11Texture2D* texture, int64_t source_us, int depth) {
  if (!direct_ || !direct_worker_) return false;
  const int64_t pts = frame_ * 10000000 / fps_;
  const int64_t duration = (++frame_) * 10000000 / fps_ - pts;
  const auto submitted = std::chrono::steady_clock::now();
  const bool force = std::exchange(direct_keyframe_, false);
  struct EncodeJob {
    ComPtr<ID3D11Texture2D> texture;
    std::vector<uint8_t> output;
  };
  auto job = std::make_shared<EncodeJob>();
  job->texture = texture;
  auto enc = direct_;

  const auto status = direct_worker_->Run([enc, job, pts, duration, force]() -> bool {
    bool got = false;
    const bool ok = enc->Encode(job->texture.Get(), pts, duration, force, [&](const uint8_t* data, size_t length) {
      if (data && length > 0) {
        job->output.assign(data, data + length);
        got = true;
      }
    });
    return ok && got;
  }, kDirectEncodeWatchdog);

  const auto now = std::chrono::steady_clock::now();
  if (status == WatchdogWorker::Status::Ok && !job->output.empty()) {
    NoteEncoded(submitted);
    const uint8_t* frame = nullptr;
    size_t size = 0;
    if (Normalize(job->output.data(), job->output.size(), &frame, &size) && size) {
      bool is_key = false;
      if (hevc_) {
        is_key = HasRandomAccessPicture(frame, size, true);
      } else {
        const unsigned nal = H264NalFlags(frame, size);
        is_key = (nal & 1) != 0;
        if (nal & 2) {
          TagH264Bt709(frame, size, h264_tagged_);
          if (!h264_tagged_.empty()) {
            frame = h264_tagged_.data();
            size = h264_tagged_.size();
          }
        }
        if (force && nal != 7) {
          // Forced keyframe lacked SPS/PPS/IDR; fall through to recovery.
          goto recover;
        }
      }
      health_guard_.RecordSuccess(now);
      SendPicture(frame, size, source_us, pts, true, false, send_, true);

      BitrateAction rate_action = BitrateAction::None;
      {
        std::lock_guard<std::mutex> lock(bitrate_guard_mutex_);
        rate_action = bitrate_monitor_.OnEncodedFrame(size, is_key, now);
      }
      if (rate_action == BitrateAction::ReopenWithIdr) {
        ReopenCurrentBackend(bitrate_, "bitrate_mismatch");
      }
      return true;
    }
  }

recover:
  const bool timed_out = (status == WatchdogWorker::Status::Timeout || status == WatchdogWorker::Status::Abandoned);
  const char* reason = timed_out ? "watchdog_timeout" : "encode_failed";
  const EncoderBackend failed_backend = active_backend_;
  const auto device = hardware_device_;
  LogEncoderEvent(reason, EncoderBackendName(failed_backend));
  CloseDirect();

  const HealthAction action = health_guard_.RecordFailure(timed_out, now);
  if (action == HealthAction::RebuildSame) {
    LogEncoderEvent("watchdog_rebuild", EncoderBackendName(failed_backend));
    std::string rebuild_err;
    if (OpenBackend(failed_backend, bitrate_, device.Get(), &rebuild_err)) {
      active_backend_ = failed_backend;
      direct_keyframe_ = true;
      if (depth < 2) return EncodeTextureDirect(texture, source_us, depth + 1);
      return true;
    }
  }

  fallback_history_.RecordFailure(failed_backend, reason);
  if (OpenFromChain(chain_index_ + 1, bitrate_, device.Get())) {
    if (direct_) {
      direct_keyframe_ = true;
      if (depth < 2) return EncodeTextureDirect(texture, source_us, depth + 1);
      return true;
    }
    if (gpu_input()) {
      RequestKeyframe();
      if (depth < 2) return EncodeTexture(texture, source_us);
      return true;
    }
  }
  // Capture restarts on the memory path if the fallback cannot ingest this texture.
  return false;
}

bool VideoEncoder::EncodeTexture(ID3D11Texture2D* texture, int64_t source_us) {
  if (direct_) return EncodeTextureDirect(texture, source_us, 0);
  if (mft_reopen_for_bitrate_.exchange(false, std::memory_order_relaxed)) {
    if (!ReopenCurrentBackend(bitrate_, "bitrate_mismatch") || !gpu_input()) return false;
  }
  ComPtr<IMFSample> sample;
  ComPtr<IMFMediaBuffer> buffer;
  if (FAILED(::MFCreateSample(&sample)) ||
      FAILED(::MFCreateDXGISurfaceBuffer(__uuidof(ID3D11Texture2D), texture, 0, FALSE, &buffer))) {
    return true;
  }
  ComPtr<IMF2DBuffer> plane;
  DWORD length = 0;
  if (SUCCEEDED(buffer.As(&plane)) && SUCCEEDED(plane->GetContiguousLength(&length))) buffer->SetCurrentLength(length);
  sample->AddBuffer(buffer.Get());
  const int64_t time = frame_ * 10000000 / fps_;
  sample->SetSampleTime(time);
  sample->SetSampleDuration((++frame_) * 10000000 / fps_ - time);
  RememberTiming(time, source_us);
  return EncodeAsync(sample.Get());
}

void VideoEncoder::BeginDisplaySwitch(std::function<void()> ready) {
  std::lock_guard<std::mutex> lock(display_mutex_);
  first_display_time_ = frame_ * 10000000 / fps_;
  display_ready_ = std::move(ready);
}

bool VideoEncoder::DisplaySwitchPending() {
  std::lock_guard<std::mutex> lock(display_mutex_);
  return static_cast<bool>(display_ready_);
}

void VideoEncoder::RequestKeyframe() {
  if (direct_) direct_keyframe_ = true;
  else {
    SetOption(CODECAPI_AVEncVideoForceKeyFrame, 1);
  }
}

bool VideoEncoder::InvalidateRefFrames(uint64_t timestamp) {
  if (!direct_ || !direct_worker_) return false;
  auto enc = direct_;
  return direct_worker_->Run([enc, timestamp] { return enc->InvalidateRefFrames(timestamp); },
                             kDirectControlWatchdog) == WatchdogWorker::Status::Ok;
}

bool VideoEncoder::SetBitrate(int bitrate) {
  if (bitrate < kMinVideoBitrate || bitrate > kMaxVideoBitrate) return false;
  const auto now = BitrateComplianceMonitor::Clock::now();
  if (direct_ && direct_worker_) {
    auto enc = direct_;
    const auto st = direct_worker_->Run([enc, bitrate] { return enc->SetBitrate(bitrate); }, kDirectControlWatchdog);
    if (st == WatchdogWorker::Status::Timeout || st == WatchdogWorker::Status::Abandoned) {
      const EncoderBackend failed = active_backend_;
      LogEncoderEvent("watchdog_timeout_bitrate", EncoderBackendName(failed));
      CloseDirect();
      fallback_history_.RecordFailure(failed, "watchdog_timeout");
      if (OpenFromChain(chain_index_ + 1, bitrate, hardware_device_.Get())) {
        bitrate_ = bitrate;
        RequestKeyframe();
        return gpu_input();
      }
      return false;
    }
    const bool driver_ok = (st == WatchdogWorker::Status::Ok);
    BitrateAction action = BitrateAction::None;
    {
      std::lock_guard<std::mutex> lock(bitrate_guard_mutex_);
      action = bitrate_monitor_.OnBitrateRequested(bitrate, driver_ok, now);
    }
    if (action == BitrateAction::ReopenWithIdr) {
      if (ReopenCurrentBackend(bitrate, "bitrate_rejected")) {
        bitrate_ = bitrate;
        return gpu_input();
      }
      return false;
    }
    if (!driver_ok) return false;
    bitrate_ = bitrate;
    return true;
  }
  const bool applied = ApplyBitrate(bitrate);
  if (async_) {
    BitrateAction action = BitrateAction::None;
    {
      std::lock_guard<std::mutex> lock(bitrate_guard_mutex_);
      action = bitrate_monitor_.OnBitrateRequested(bitrate, applied, now);
    }
    if (action == BitrateAction::ReopenWithIdr) {
      if (ReopenCurrentBackend(bitrate, "bitrate_rejected")) {
        bitrate_ = bitrate;
        return true;
      }
    }
  }
  return applied;
}

bool VideoEncoder::ApplyBitrate(int bitrate) {
  auto write = [this](const GUID& option, int& applied, int value) {
    if (applied != value && !SetOption(option, value)) return false;
    applied = value;
    return true;
  };
  if (!peak_bitrate_) return write(CODECAPI_AVEncCommonMeanBitRate, bitrate_, bitrate);

  // Raise the peak before the mean, lower the mean before the peak. Retain
  // driver-acknowledged values even if rolling back a partial change fails.
  const bool raise_peak = bitrate > peak_bitrate_;
  const GUID& first = raise_peak ? CODECAPI_AVEncCommonMaxBitRate : CODECAPI_AVEncCommonMeanBitRate;
  const GUID& second = raise_peak ? CODECAPI_AVEncCommonMeanBitRate : CODECAPI_AVEncCommonMaxBitRate;
  int& first_value = raise_peak ? peak_bitrate_ : bitrate_;
  int& second_value = raise_peak ? bitrate_ : peak_bitrate_;
  const int previous = first_value;
  if (!write(first, first_value, bitrate)) return false;
  if (write(second, second_value, bitrate)) return true;
  write(first, first_value, previous);
  return false;
}

bool VideoEncoder::Encode(const std::vector<uint8_t>& nv12, int64_t source_us) {
  if (async_ && mft_reopen_for_bitrate_.exchange(false, std::memory_order_relaxed)) {
    if (!ReopenCurrentBackend(bitrate_, "bitrate_mismatch")) return false;
  }
  const Send& send = send_;
  ComPtr<IMFSample> sample;
  ComPtr<IMFMediaBuffer> buffer;
  if (FAILED(::MFCreateSample(&sample)) ||
      FAILED(::MFCreateMemoryBuffer(static_cast<DWORD>(nv12.size()), &buffer))) {
    return true;
  }
  BYTE* dst = nullptr;
  if (FAILED(buffer->Lock(&dst, nullptr, nullptr))) return true;
  std::memcpy(dst, nv12.data(), nv12.size());
  buffer->Unlock();
  buffer->SetCurrentLength(static_cast<DWORD>(nv12.size()));
  sample->AddBuffer(buffer.Get());
  const int64_t time = frame_ * 10000000 / fps_;
  sample->SetSampleTime(time);
  sample->SetSampleDuration((++frame_) * 10000000 / fps_ - time);
  RememberTiming(time, source_us);
  if (async_) return EncodeAsync(sample.Get());
  const auto submitted = std::chrono::steady_clock::now();
  struct Timed {
    VideoEncoder* self;
    std::chrono::steady_clock::time_point at;
    ~Timed() { self->NoteEncoded(at); }
  } timed{this, submitted};
  HRESULT status = encoder_->ProcessInput(0, sample.Get(), 0);
  if (status == MF_E_NOTACCEPTING) {
    if (!Drain(send)) return false;
    status = encoder_->ProcessInput(0, sample.Get(), 0);
  }
  if (FAILED(status)) {
    error_ = Failure("H.264 encode", status);
    return false;
  }
  return Drain(send);
}

double VideoEncoder::TakeEncodeAverage() {
  std::lock_guard<std::mutex> lock(stats_mutex_);
  const double average = encode_count_ ? encode_total_ / encode_count_ : 0;
  encode_total_ = 0;
  encode_count_ = 0;
  return average;
}

void VideoEncoder::Reset() {
  CloseDirect();
  if (encoder_) {
    encoder_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
    if (async_) encoder_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
    // Ends the output thread's wait for events.
    ComPtr<IMFShutdown> shutdown;
    if (SUCCEEDED(encoder_.As(&shutdown))) shutdown->Shutdown();
  }
  if (activate_) activate_->ShutdownObject();
  if (output_thread_.joinable()) output_thread_.join();
  failed_ = false;
  events_.Reset();
  codec_.Reset();
  encoder_.Reset();
  manager_.Reset();
  activate_.Reset();
  async_ = false;
  high_ = false;
  need_input_ = 0;
  in_flight_ = 0;
  async_wait_guard_.Reset();
}

bool VideoEncoder::OpenHardware(int bitrate, ID3D11Device* device) {
  MFT_REGISTER_TYPE_INFO output{MFMediaType_Video, av1_ ? MFVideoFormat_AV1 : hevc_ ? MFVideoFormat_HEVC : MFVideoFormat_H264};
  IMFActivate** list = nullptr;
  UINT32 count = 0;
  if (FAILED(::MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER, nullptr,
                         &output, &list, &count))) {
    return false;
  }
  bool opened = false;
  for (UINT32 i = 0; i < count; ++i) {
    if (!opened) {
      Reset();
      activate_ = list[i];
      if (SUCCEEDED(activate_->ActivateObject(IID_PPV_ARGS(&encoder_)))) {
        wchar_t* friendly = nullptr;
        UINT32 length = 0;
        std::string vendor = "GPU";
        if (SUCCEEDED(activate_->GetAllocatedString(MFT_FRIENDLY_NAME_Attribute, &friendly, &length))) {
          const std::wstring text(friendly, length);
          ::CoTaskMemFree(friendly);
          if (text.find(L"AMD") != std::wstring::npos) vendor = "AMD";
          else if (text.find(L"NVIDIA") != std::wstring::npos) vendor = "NVIDIA";
          else if (text.find(L"Intel") != std::wstring::npos) vendor = "Intel";
        }
        ComPtr<IMFAttributes> attributes;
        if (SUCCEEDED(encoder_->GetAttributes(&attributes))) {
          attributes->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE);
          attributes->SetUINT32(MF_LOW_LATENCY, TRUE);
        }
        async_ = true;
        if (device && attributes && MFGetAttributeUINT32(attributes.Get(), MF_SA_D3D11_AWARE, FALSE)) {
          UINT token = 0;
          if (SUCCEEDED(::MFCreateDXGIDeviceManager(&token, &manager_)) &&
              (FAILED(manager_->ResetDevice(device, token)) ||
               FAILED(encoder_->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER,
                                               reinterpret_cast<ULONG_PTR>(manager_.Get()))))) {
            manager_.Reset();
          }
        }
        if ((!color_ || manager_) && SUCCEEDED(encoder_.As(&events_)) && Setup(bitrate, vendor == "AMD")) {
          const char* codec = color_ == 1 ? "H.265 4:4:4" : color_ == 2 ? "H.265 Main 10" :
                              av1_ ? "AV1 Main" : hevc_ ? "H.265 Main" : high_ ? "H.264 High" : "H.264";
          name_ = std::string(codec) + " \xC2\xB7 " + vendor;
          opened = true;
          output_thread_ = std::thread([this] { Outputs(); });
        }
      }
      if (!opened) Reset();
    }
    list[i]->Release();
  }
  ::CoTaskMemFree(list);
  ok_ = opened;
  return opened;
}

bool VideoEncoder::Setup(int bitrate, bool amd) {
  encoder_->QueryInterface(IID_ICodecAPI, reinterpret_cast<void**>(codec_.ReleaseAndGetAddressOf()));
  SetOption(CODECAPI_AVEncCommonRateControlMode, eAVEncCommonRateControlMode_CBR);
  SetOption(CODECAPI_AVEncCommonMeanBitRate, bitrate);
  // Some AMD HEVC transforms acknowledge a new mean but keep emitting at the
  // old cap until explicitly given a peak. Unsupported transforms stay on the
  // existing mean-only path.
  peak_bitrate_ = amd && hevc_ && SetOption(CODECAPI_AVEncCommonMaxBitRate, bitrate) ? bitrate : 0;
  // Lost frames are repaired on request (PLI); periodic keyframes would
  // only add bursts.
  SetOption(CODECAPI_AVEncMPVGOPSize, fps_ * 60);
  SetOption(CODECAPI_AVEncMPVDefaultBPictureCount, 0);
  if (codec_) {
    VARIANT on{};
    on.vt = VT_BOOL;
    on.boolVal = VARIANT_TRUE;
    codec_->SetValue(&CODECAPI_AVLowLatencyMode, &on);
  }
  bitrate_ = bitrate;
  HRESULT hr;
  ComPtr<IMFMediaType> output, input;
  ::MFCreateMediaType(&output);
  Common(output.Get(), av1_ ? MFVideoFormat_AV1 : hevc_ ? MFVideoFormat_HEVC : MFVideoFormat_H264);
  output->SetUINT32(MF_MT_AVG_BITRATE, static_cast<UINT32>(bitrate));
  auto set_color = [this](IMFMediaType* type) {
    if (!color_) return;
    type->SetUINT32(MF_MT_VIDEO_PRIMARIES, color_ == 2 ? MFVideoPrimaries_BT2020 : MFVideoPrimaries_BT709);
    type->SetUINT32(MF_MT_TRANSFER_FUNCTION, color_ == 2 ? MFVideoTransFunc_2084 : MFVideoTransFunc_709);
    type->SetUINT32(MF_MT_YUV_MATRIX, color_ == 2 ? MFVideoTransferMatrix_BT2020_10 : MFVideoTransferMatrix_BT709);
    type->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
  };
  set_color(output.Get());
  if (av1_) {
    output->SetUINT32(MF_MT_MPEG2_PROFILE, 0);  // AV1 Main, NV12 input.
    if (FAILED(hr = encoder_->SetOutputType(0, output.Get(), 0))) {
      error_ = Failure("AV1 output type", hr);
      return false;
    }
  } else if (hevc_) {
    const auto profile = color_ == 1 ? eAVEncH265VProfile_Main_444_8 :
                         color_ == 2 ? eAVEncH265VProfile_Main_420_10 : eAVEncH265VProfile_Main_420_8;
    output->SetUINT32(MF_MT_MPEG2_PROFILE, profile);
    hr = encoder_->SetOutputType(0, output.Get(), 0);
    if (FAILED(hr)) {
      const int64_t pixels = int64_t(width_) * height_;
      auto level = pixels > 1920 * 1088 ? eAVEncH265VLevel5_1 : eAVEncH265VLevel4_1;
      int fallback_max_bitrate = kDefaultVideoBitrate;
      if (pixels >= 3840LL * 2160 && fps_ >= 120) {
        // HEVC Annex A luma samples/s and Main-tier bitrates. Level 5.1
        // covers UHD60; UHD120 needs 5.2, and larger/faster modes need 6.x.
        const int64_t samples_per_second = pixels * fps_;
        if (samples_per_second <= 1069547520LL) {
          level = eAVEncH265VLevel5_2;
          fallback_max_bitrate = 60000000;
        } else if (samples_per_second <= 2139095040LL) {
          level = eAVEncH265VLevel6_1;
          fallback_max_bitrate = 120000000;
        } else {
          level = eAVEncH265VLevel6_2;
          fallback_max_bitrate = 240000000;
        }
      }
      if (bitrate <= fallback_max_bitrate) {
        output->SetUINT32(MF_MT_MPEG2_LEVEL, level);
        hr = encoder_->SetOutputType(0, output.Get(), 0);
      }
    }
    if (FAILED(hr)) {
      error_ = Failure("H.265 output type", hr);
      return false;
    }
  } else {
    // High (CABAC, 8x8 transforms: sharper text for the bits); Baseline
    // where the encoder has no High.
    output->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_High);
    hr = encoder_->SetOutputType(0, output.Get(), 0);
    if (FAILED(hr) && bitrate <= kDefaultVideoBitrate) {
      output->SetUINT32(MF_MT_MPEG2_LEVEL, width_ * height_ > 1920 * 1088 ? eAVEncH264VLevel5_2 : eAVEncH264VLevel4_2);
      hr = encoder_->SetOutputType(0, output.Get(), 0);
    }
    if (FAILED(hr)) {
      output->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base);
      hr = encoder_->SetOutputType(0, output.Get(), 0);
    } else {
      high_ = true;
    }
    if (FAILED(hr)) {
      error_ = Failure("H.264 output type", hr);
      return false;
    }
  }
  ::MFCreateMediaType(&input);
  Common(input.Get(), color_ == 1 ? MFVideoFormat_AYUV : color_ == 2 ? MFVideoFormat_P010 : MFVideoFormat_NV12);
  set_color(input.Get());
  input->SetUINT32(MF_MT_DEFAULT_STRIDE, static_cast<UINT32>(width_ * (color_ == 1 ? 4 : color_ == 2 ? 2 : 1)));
  if (FAILED(hr = encoder_->SetInputType(0, input.Get(), 0))) {
    error_ = Failure("NV12 input type", hr);
    return false;
  }
  encoder_->GetOutputStreamInfo(0, &info_);
  if (FAILED(hr = encoder_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)) ||
      FAILED(hr = encoder_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0))) {
    error_ = Failure("Video encoder start", hr);
    return false;
  }
  return true;
}

void VideoEncoder::Outputs() {
  while (true) {
    ComPtr<IMFMediaEvent> event;
    HRESULT hr = events_->GetEvent(0, &event);
    MediaEventType type = MEUnknown;
    if (SUCCEEDED(hr)) event->GetType(&type);
    if (SUCCEEDED(hr) && type == MEError) event->GetStatus(&hr);
    if (FAILED(hr)) {
      std::lock_guard<std::mutex> lock(mutex_);
      if (!failed_) error_ = Failure("GPU video encoder", hr);
      failed_ = true;
      wake_.notify_all();
      return;
    }
    if (type == METransformNeedInput) {
      std::lock_guard<std::mutex> lock(mutex_);
      ++need_input_;
      wake_.notify_all();
    } else if (type == METransformHaveOutput && !OutputOne(send_)) {
      std::lock_guard<std::mutex> lock(mutex_);
      failed_ = true;
      wake_.notify_all();
      return;
    }
  }
}

bool VideoEncoder::EncodeAsync(IMFSample* sample) {
  {
    // Busy encoder (rare): drop this picture rather than queue it.
    std::unique_lock<std::mutex> lock(mutex_);
    if (!wake_.wait_for(lock, std::chrono::milliseconds(30), [this] { return failed_ || need_input_ > 0; })) return true;
    if (failed_) return false;
    --need_input_;
  }
  const auto submitted = std::chrono::steady_clock::now();
  const HRESULT status = encoder_->ProcessInput(0, sample, 0);
  if (FAILED(status)) {
    std::lock_guard<std::mutex> lock(mutex_);
    error_ = Failure("GPU video encode", status);
    return false;
  }
  {
    std::lock_guard<std::mutex> lock(mutex_);
    ++in_flight_;
  }
  std::lock_guard<std::mutex> lock(stats_mutex_);
  if (submitted_.size() < 16) submitted_.push_back(submitted);
  return true;
}

void VideoEncoder::NoteEncoded(std::chrono::steady_clock::time_point submitted) {
  std::lock_guard<std::mutex> lock(stats_mutex_);
  encode_total_ += std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - submitted).count();
  ++encode_count_;
}

void VideoEncoder::RememberTiming(int64_t pts, int64_t source_us) {
  if (source_us <= 0 || av1_ || color_) return;
  std::lock_guard<std::mutex> lock(timing_mutex_);
  timing_by_pts_[pts] = source_us;
  while (timing_by_pts_.size() > 64) timing_by_pts_.erase(timing_by_pts_.begin());
}

// Returns false if no output sample could be prepared for ProcessOutput.
bool VideoEncoder::TryProcessOutput(ComPtr<IMFSample>& owned, HRESULT& status) {
  MFT_OUTPUT_DATA_BUFFER result{};
  if (!(info_.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES)) {
    ComPtr<IMFMediaBuffer> buffer;
    if (FAILED(::MFCreateMemoryBuffer((std::max)(info_.cbSize, static_cast<DWORD>(1u << 21)), &buffer)) ||
        FAILED(::MFCreateSample(&owned))) {
      return false;
    }
    owned->AddBuffer(buffer.Get());
    result.pSample = owned.Get();
  }
  DWORD flags = 0;
  status = encoder_->ProcessOutput(0, 1, &result, &flags);
  if (result.pEvents) result.pEvents->Release();
  if (result.pSample && result.pSample != owned.Get()) owned.Attach(result.pSample);
  return true;
}

bool VideoEncoder::OutputOne(const Send& send) {
  ComPtr<IMFSample> owned;
  HRESULT status;
  if (!TryProcessOutput(owned, status)) return true;
  if (status == MF_E_TRANSFORM_STREAM_CHANGE) {
    ComPtr<IMFMediaType> change;
    GUID subtype{};
    if (FAILED(encoder_->GetOutputAvailableType(0, 0, &change)) ||
        (av1_ && (FAILED(change->GetGUID(MF_MT_SUBTYPE, &subtype)) || subtype != MFVideoFormat_AV1)) ||
        FAILED(encoder_->SetOutputType(0, change.Get(), 0))) {
      error_ = "GPU video stream change";
      return false;
    }
    encoder_->GetOutputStreamInfo(0, &info_);
    return true;
  }
  if (status == MF_E_TRANSFORM_NEED_MORE_INPUT) return true;
  if (FAILED(status)) {
    error_ = Failure("GPU video output", status);
    return false;
  }
  if (owned) Publish(owned.Get(), send);
  return true;
}

void VideoEncoder::Publish(IMFSample* sample, const Send& send) {
  int64_t source_us = 0;
  LONGLONG pts = 0;
  const bool timed = SUCCEEDED(sample->GetSampleTime(&pts));
  if (timed) {
    std::lock_guard<std::mutex> lock(timing_mutex_);
    const auto found = timing_by_pts_.find(pts);
    if (found != timing_by_pts_.end()) {
      source_us = found->second;
      timing_by_pts_.erase(found);
    }
  }
  if (async_) {
    std::chrono::steady_clock::time_point submitted{};
    {
      std::lock_guard<std::mutex> lock(stats_mutex_);
      if (!submitted_.empty()) {
        submitted = submitted_.front();
        submitted_.pop_front();
      }
    }
    if (submitted.time_since_epoch().count()) NoteEncoded(submitted);
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (in_flight_ > 0) --in_flight_;
      wake_.notify_all();
    }
  }
  ComPtr<IMFMediaBuffer> buffer;
  if (FAILED(sample->ConvertToContiguousBuffer(&buffer))) return;
  BYTE* bytes = nullptr;
  DWORD count = 0;
  if (FAILED(buffer->Lock(&bytes, nullptr, &count))) return;
  const uint8_t* frame = nullptr;
  size_t size = 0;
  bool random_access = false;
  const bool normalized = av1_ ?
      NormalizeAv1(bytes, count, MFGetAttributeUINT32(sample, MFSampleExtension_CleanPoint, FALSE) != 0,
                   &frame, &size, &random_access) :
      Normalize(bytes, count, &frame, &size);
  if (normalized && size > 0) {
    const bool queued = SendPicture(frame, size, source_us, pts, timed, random_access, send, false);
    if (async_ && queued) {
      const bool is_key = av1_ ? random_access
                               : (hevc_ ? HasRandomAccessPicture(frame, size, true)
                                        : ((H264NalFlags(frame, size) & 1) != 0));
      std::lock_guard<std::mutex> lock(bitrate_guard_mutex_);
      if (bitrate_monitor_.OnEncodedFrame(size, is_key, BitrateComplianceMonitor::Clock::now()) ==
          BitrateAction::ReopenWithIdr) {
        mft_reopen_for_bitrate_.store(true, std::memory_order_relaxed);
      }
    }
  }
  buffer->Unlock();
}

bool VideoEncoder::SendPicture(const uint8_t* frame, size_t size, int64_t source_us, int64_t pts, bool timed,
                               bool random_access, const Send& send, bool direct) {
  std::function<void()> ready;
  {
    std::lock_guard<std::mutex> lock(display_mutex_);
    if (first_display_time_ >= 0 && (!timed || pts < first_display_time_)) return false;
    if (display_ready_) {
      const bool keyframe = av1_ ? random_access
                                 : (!hevc_ ? (H264NalFlags(frame, size) & 1) != 0
                                           : HasRandomAccessPicture(frame, size, true));
      if (!keyframe) return false;
      ready = std::move(display_ready_);
    }
  }
  // The switch event and the new keyframe reach the pipe after all old output.
  if (ready) ready();
  bool queued;
  if (source_us > 0) {
    const auto marked = MarkFrameTiming(frame, size, hevc_, source_us);
    queued = send(marked.data(), marked.size());
  } else {
    queued = send(frame, size);
  }
  if (!queued) {
    if (direct) direct_keyframe_ = true;
    else SetOption(CODECAPI_AVEncVideoForceKeyFrame, 1);
  }
  return queued;
}

bool VideoEncoder::SetOption(const GUID& key, uint32_t value) {
  if (!codec_) return false;
  std::lock_guard<std::mutex> lock(option_mutex_);
  VARIANT v{};
  v.vt = VT_UI4;
  v.ulVal = value;
  return SUCCEEDED(codec_->SetValue(&key, &v));
}

void VideoEncoder::Common(IMFMediaType* type, const GUID& codec) const {
  type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
  type->SetGUID(MF_MT_SUBTYPE, codec);
  ::MFSetAttributeSize(type, MF_MT_FRAME_SIZE, width_, height_);
  ::MFSetAttributeRatio(type, MF_MT_FRAME_RATE, fps_, 1);
  ::MFSetAttributeRatio(type, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
  type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
  type->SetUINT32(MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709);
  type->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
}

bool VideoEncoder::Normalize(const uint8_t* b, size_t n, const uint8_t** out, size_t* out_size) {
  if (IsAnnexB(b, n)) {
    *out = b;
    *out_size = n;
    return true;
  }
  annex_.clear();
  size_t i = 0;
  while (i + 4 <= n) {
    const uint32_t length = (uint32_t{b[i]} << 24) | (uint32_t{b[i + 1]} << 16) | (uint32_t{b[i + 2]} << 8) | b[i + 3];
    i += 4;
    if (!length || length > n - i) return false;
    const uint8_t code[4] = {0, 0, 0, 1};
    annex_.insert(annex_.end(), code, code + 4);
    annex_.insert(annex_.end(), b + i, b + i + length);
    i += length;
  }
  *out = annex_.data();
  *out_size = annex_.size();
  return i == n;
}

bool VideoEncoder::NormalizeAv1(const uint8_t* bytes, size_t size, bool clean,
                                const uint8_t** output, size_t* output_size, bool* random_access) {
  constexpr size_t limit = (4u << 20) - 8;
  if (size > limit) return false;
  bool sequence = false, picture = false;
  size_t offset = 0, delimiter = 0;
  size_t sequence_begin = 0, sequence_end = 0;
  while (offset < size) {
    const size_t begin = offset;
    const uint8_t header = bytes[offset++];
    if ((header & 0x83) != 2) return false;
    if ((header & 4) && (offset == size || (bytes[offset++] & 7) != 0)) return false;
    size_t length = 0;
    bool sized = false;
    for (int shift = 0; shift < 28 && offset < size; shift += 7) {
      const uint8_t value = bytes[offset++];
      length |= size_t(value & 0x7f) << shift;
      if (!(value & 0x80)) {
        sized = true;
        break;
      }
    }
    if (!sized || length > size - offset) return false;
    const int type = (header >> 3) & 15;
    if (type == 1) {
      if (!length || (bytes[offset] >> 5) != 0) return false;  // Main profile.
      sequence = true;
      sequence_begin = begin;
      sequence_end = offset + length;
    }
    if ((type == 3 || type == 6) && length) picture = true;
    if (type == 2 && begin == 0) delimiter = offset + length;
    offset += length;
  }
  if (sequence) av1_sequence_.assign(bytes + sequence_begin, bytes + sequence_end);
  if (!picture || av1_sequence_.empty()) return false;
  *random_access = clean || sequence;
  if (clean && !sequence) {
    if (av1_sequence_.size() > limit - size) return false;
    annex_.assign(bytes, bytes + delimiter);
    annex_.insert(annex_.end(), av1_sequence_.begin(), av1_sequence_.end());
    annex_.insert(annex_.end(), bytes + delimiter, bytes + size);
    bytes = annex_.data();
    size = annex_.size();
  }
  *output = bytes;
  *output_size = size;
  return true;
}

bool VideoEncoder::Drain(const Send& send) {
  while (true) {
    ComPtr<IMFSample> owned;
    HRESULT status;
    if (!TryProcessOutput(owned, status)) return true;
    if (status == MF_E_TRANSFORM_NEED_MORE_INPUT) return true;
    if (status == MF_E_TRANSFORM_STREAM_CHANGE) {
      ComPtr<IMFMediaType> change;
      if (FAILED(encoder_->GetOutputAvailableType(0, 0, &change)) ||
          FAILED(encoder_->SetOutputType(0, change.Get(), 0))) {
        return false;
      }
      encoder_->GetOutputStreamInfo(0, &info_);
      continue;
    }
    if (FAILED(status)) {
      error_ = Failure("H.264 output", status);
      return false;
    }
    if (owned) Publish(owned.Get(), send);
  }
}

bool ProbeHevcEncoder() {
  Foundation foundation;
  if (!foundation.ok()) return false;
  ComPtr<ID3D11Device> device;
  ::D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                      D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                      nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, nullptr);
  if (device) {
    VideoEncoder encoder(1280, 720, 30, 2000000, true, [](const uint8_t*, size_t) { return true; }, device.Get(), true);
    if (encoder.ok()) return true;
  }
  VideoEncoder encoder(1280, 720, 30, 2000000, true, [](const uint8_t*, size_t) { return true; }, nullptr, true);
  return encoder.ok();
}

}  // namespace media_internal

GpuAdapterInfo QueryGpuAdapterInfo(ID3D11Device* device) {
  GpuAdapterInfo info;
  ComPtr<IDXGIAdapter> adapter;
  if (device) {
    ComPtr<IDXGIDevice> dxgi;
    if (SUCCEEDED(device->QueryInterface(IID_PPV_ARGS(&dxgi)))) {
      dxgi->GetAdapter(&adapter);
    }
  }
  if (!adapter) {
    ComPtr<IDXGIFactory1> factory;
    if (SUCCEEDED(::CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) {
      ComPtr<IDXGIAdapter1> fallback;
      for (UINT i = 0;; ++i) {
        ComPtr<IDXGIAdapter1> cand;
        if (FAILED(factory->EnumAdapters1(i, &cand))) break;
        DXGI_ADAPTER_DESC1 desc1{};
        if (FAILED(cand->GetDesc1(&desc1))) continue;
        if (!fallback) fallback = cand;
        if ((desc1.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) == 0) {
          adapter = cand;
          break;
        }
      }
      if (!adapter) adapter = fallback;
    }
  }
  if (!adapter) return info;
  DXGI_ADAPTER_DESC desc{};
  if (SUCCEEDED(adapter->GetDesc(&desc))) {
    info.name = media_internal::WideToUtf8Local(desc.Description);
    info.vendor_id = desc.VendorId;
  }
  LARGE_INTEGER umd_version{};
  if (SUCCEEDED(adapter->CheckInterfaceSupport(__uuidof(IDXGIDevice), &umd_version))) {
    info.driver_version = media_internal::FormatDriverVersion(umd_version);
  }
  return info;
}

bool CanEncodeH264() {
  // Only success is kept: a failed probe (see CanEncodeHevc) is tried again.
  static std::atomic<bool> supported{false};
  if (supported) return true;
  bool hardware = false;
  std::thread([&hardware] {
    media_internal::Foundation foundation;
    if (!foundation.ok()) return;
    ComPtr<ID3D11Device> device;
    ::D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                        D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                        nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, nullptr);
    if (device) {
      media_internal::VideoEncoder encoder(1280, 720, 30, 2000000, true,
                                          [](const uint8_t*, size_t) { return true; }, device.Get());
      if (encoder.ok() && encoder.hardware()) {
        hardware = true;
        return;
      }
    }
    media_internal::VideoEncoder encoder(1280, 720, 30, 2000000, true,
                                        [](const uint8_t*, size_t) { return true; });
    hardware = encoder.ok() && encoder.hardware();
  }).join();
  if (hardware) supported = true;
  return hardware;
}

bool ListsGpuEncoder(bool hevc) {
  static std::mutex cache_mutex;
  static std::optional<bool> cached_h264;
  static std::optional<bool> cached_hevc;
  auto& slot = hevc ? cached_hevc : cached_h264;
  {
    std::lock_guard<std::mutex> lock(cache_mutex);
    if (slot.has_value()) return *slot;
  }
  bool listed = false;
  std::thread([&listed, hevc] {
    media_internal::Foundation foundation;
    if (!foundation.ok()) return;
    MFT_REGISTER_TYPE_INFO output{MFMediaType_Video, hevc ? MFVideoFormat_HEVC : MFVideoFormat_H264};
    IMFActivate** list = nullptr;
    UINT32 count = 0;
    if (SUCCEEDED(::MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER, nullptr,
                              &output, &list, &count))) {
      for (UINT32 i = 0; i < count; ++i) list[i]->Release();
      ::CoTaskMemFree(list);
      listed = count > 0;
    }
    if (!listed) {
      const auto gpu = QueryGpuAdapterInfo();
      const auto chain = media_internal::PlanEncoderBackends(
          media_internal::GpuVendorFromId(gpu.vendor_id), hevc, false, 0, true, true);
      for (const auto backend : chain) {
        if (media_internal::IsDirectBackend(backend) && media_internal::DirectRuntimePresent(backend)) {
          listed = true;
          break;
        }
      }
    }
  }).join();
  std::lock_guard<std::mutex> lock(cache_mutex);
  slot = listed;
  return listed;
}

namespace {
std::atomic<bool> g_hevc_opened{false};
std::atomic<bool> g_desk_hevc{false};
}  // namespace

bool CanEncodeHevc() {
  if (g_hevc_opened || g_desk_hevc) return true;
  bool opened = false;
  std::thread([&opened] { opened = media_internal::ProbeHevcEncoder(); }).join();
  if (opened) g_hevc_opened = true;
  return opened;
}

void NoteDeskHevc(bool supported) { g_desk_hevc = supported; }

bool CanEncodeHevcColor(uint8_t color) {
  static std::mutex cache_mutex;
  static std::map<uint8_t, bool> cache;
  {
    std::lock_guard<std::mutex> lock(cache_mutex);
    if (auto it = cache.find(color); it != cache.end()) return it->second;
  }
  bool supported = false;
  std::thread([&] {
    media_internal::Foundation foundation;
    if (!foundation.ok()) return;
    ComPtr<ID3D11Device> device;
    if (FAILED(::D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                                  D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                                  nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, nullptr))) return;
    media_internal::VideoEncoder encoder(640, 480, 30, 2'000'000, true,
        [](const uint8_t*, size_t) { return true; }, device.Get(), true, false, color);
    supported = encoder.ok() && encoder.hardware() && encoder.gpu_input();
  }).join();
  std::lock_guard<std::mutex> lock(cache_mutex);
  cache[color] = supported;
  return supported;
}

bool CanEncodeAv1() {
  static const bool supported = [] {
    bool encoded = false;
    std::thread([&encoded] {
      media_internal::Foundation foundation;
      if (!foundation.ok()) return;
      std::atomic<bool> picture{false};
      auto send = [&picture](const uint8_t*, size_t) { picture = true; return true; };
      constexpr int width = 1280, height = 720;
      constexpr UINT flags = D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT;
      ComPtr<ID3D11Device> device;
      ::D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags, nullptr, 0, D3D11_SDK_VERSION,
                         &device, nullptr, nullptr);
      const std::vector<uint8_t> frame(width * height * 3 / 2, 128);
      {
        media_internal::VideoEncoder encoder(width, height, 30, 2000000, true, send, device.Get(), false, true);
        ComPtr<ID3D11Texture2D> texture;
        if (encoder.ok() && device && encoder.gpu_input()) {
          D3D11_TEXTURE2D_DESC desc{};
          desc.Width = width;
          desc.Height = height;
          desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
          desc.Format = DXGI_FORMAT_NV12;
          desc.BindFlags = D3D11_BIND_VIDEO_ENCODER;
          D3D11_SUBRESOURCE_DATA data{frame.data(), width, 0};
          device->CreateTexture2D(&desc, &data, &texture);
        }
        for (int i = 0; encoder.ok() && i < 16 && !picture; ++i) {
          if (!(texture ? encoder.EncodeTexture(texture.Get()) : encoder.Encode(frame))) break;
          std::this_thread::sleep_for(std::chrono::milliseconds(12));
        }
      }
      if (!picture && device) {
        media_internal::VideoEncoder encoder(width, height, 30, 2000000, true, send, nullptr, false, true);
        for (int i = 0; encoder.ok() && i < 16 && !picture; ++i) {
          if (!encoder.Encode(frame)) break;
          std::this_thread::sleep_for(std::chrono::milliseconds(12));
        }
      }
      encoded = picture.load();
    }).join();
    return encoded;
  }();
  return supported;
}

}  // namespace openremote_native
