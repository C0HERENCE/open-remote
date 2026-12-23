// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_amd_amf.h"

#include "amf_session.h"
#include "h264.h"

#include <components/ColorSpace.h>

#include <core/Buffer.h>

#include <chrono>
#include <cstdlib>
#include <string_view>
#include <thread>
#include <utility>

namespace openremote_native::media_internal {

namespace {
constexpr int kVbrVbvMs = 100;
constexpr auto kCbr = AMF_VIDEO_ENCODER_HEVC_RATE_CONTROL_METHOD_CBR;
constexpr auto kPeakVbr = AMF_VIDEO_ENCODER_HEVC_RATE_CONTROL_METHOD_PEAK_CONSTRAINED_VBR;
constexpr auto kVbv = AMF_VIDEO_ENCODER_HEVC_VBV_BUFFER_SIZE;
constexpr auto kTarget = AMF_VIDEO_ENCODER_HEVC_TARGET_BITRATE;
constexpr auto kPeak = AMF_VIDEO_ENCODER_HEVC_PEAK_BITRATE;

bool PropertyMatches(amf::AMFComponent* component, const wchar_t* key, amf_int64 value) {
  amf_int64 read = -1;
  return component->GetProperty(key, &read) == AMF_OK && read == value;
}

bool SetChecked(amf::AMFComponent* component, const wchar_t* key, amf_int64 value) {
  return component->SetProperty(key, value) == AMF_OK && PropertyMatches(component, key, value);
}

void CloseComponent(amf::AMFComponentPtr& component) {
  if (component) component->Terminate();
  component.Release();
}

}  // namespace

struct AmdAmfEncoder::Impl {
  explicit Impl(bool hevc) : properties(AmfProperties(hevc)), hevc(hevc) {}

  const AmfCodec& properties;
  bool hevc;
  AmfSession session;
  amf::AMFComponentPtr encoder;
  AmfRate h264_rate;

  int width = 0, height = 0, fps = 0;
  int target = 0;
  int vbv_ms = kVbrVbvMs;
  amf_int64 vbv_bits = -1;
  AMF_VIDEO_ENCODER_HEVC_RATE_CONTROL_METHOD_ENUM mode = kCbr;
  bool vbv_runtime = false;
  FILE* log = nullptr;

  ~Impl() { CloseComponent(encoder); }

  amf_int64 VbvBits(int rate) const {
    return static_cast<amf_int64>(rate) * vbv_ms / 1000;
  }

  static bool SetRates(amf::AMFComponent* component, int rate, int previous) {
    // Maintain peak >= target throughout the update.
    return rate >= previous ? SetChecked(component, kPeak, rate) && SetChecked(component, kTarget, rate)
                            : SetChecked(component, kTarget, rate) && SetChecked(component, kPeak, rate);
  }

  void LogRate(const char* action, bool cbr_fallback, int requested) {
    if (!log) return;
    const double effective_ms = vbv_bits >= 0 && target > 0 ? 1000.0 * vbv_bits / target : -1.0;
    std::fprintf(log, "AMD AMF rate_control=%s vbv_buffer_bits=%lld cbr_fallback=%d "
                      "action=%s target_bps=%d requested_bps=%d vbv_runtime=%d vbv_effective_ms=%.2f\n",
                 mode == kCbr ? "CBR" : "PEAK_CONSTRAINED_VBR", static_cast<long long>(vbv_bits),
                 cbr_fallback, action, target, requested, vbv_runtime, effective_ms);
    std::fflush(log);
  }

  bool Configure(amf::AMFComponent* component, int rate,
                 AMF_VIDEO_ENCODER_HEVC_RATE_CONTROL_METHOD_ENUM rate_control) {
    if (component->SetProperty(AMF_VIDEO_ENCODER_HEVC_USAGE, AMF_VIDEO_ENCODER_HEVC_USAGE_ULTRA_LOW_LATENCY) != AMF_OK ||
        component->SetProperty(AMF_VIDEO_ENCODER_HEVC_QUALITY_PRESET, AMF_VIDEO_ENCODER_HEVC_QUALITY_PRESET_SPEED) != AMF_OK ||
        component->SetProperty(AMF_VIDEO_ENCODER_HEVC_RATE_CONTROL_METHOD, rate_control) != AMF_OK ||
        component->SetProperty(AMF_VIDEO_ENCODER_HEVC_FRAMESIZE, AMFConstructSize(width, height)) != AMF_OK ||
        component->SetProperty(AMF_VIDEO_ENCODER_HEVC_FRAMERATE, AMFConstructRate(fps, 1)) != AMF_OK ||
        !SetRates(component, rate, 0)) return false;
    if (rate_control == kPeakVbr && !SetChecked(component, kVbv, VbvBits(rate))) return false;

    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_PRE_ANALYSIS_ENABLE, false);
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_PREENCODE_ENABLE, false);
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_LOWLATENCY_MODE, true);
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_OUTPUT_MODE, AMF_VIDEO_ENCODER_HEVC_OUTPUT_MODE_FRAME);
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_MAX_NUM_REFRAMES, static_cast<amf_int64>(1));
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_GOP_SIZE, static_cast<amf_int64>(fps * 60));
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_FILLER_DATA_ENABLE, false);
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_RATE_CONTROL_SKIP_FRAME_ENABLE, false);
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_QUERY_TIMEOUT, static_cast<amf_int64>(20));
    // The pictures are BT.709 limited range (GpuNv12). Left alone, the driver
    // tags them BT.601, and every viewer that follows the tags shows wrong colours.
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_OUTPUT_COLOR_PROFILE, static_cast<amf_int64>(AMF_VIDEO_CONVERTER_COLOR_PROFILE_709));
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_OUTPUT_TRANSFER_CHARACTERISTIC, static_cast<amf_int64>(AMF_COLOR_TRANSFER_CHARACTERISTIC_BT709));
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_OUTPUT_COLOR_PRIMARIES, static_cast<amf_int64>(AMF_COLOR_PRIMARIES_BT709));
    component->SetProperty(AMF_VIDEO_ENCODER_HEVC_NOMINAL_RANGE, static_cast<amf_int64>(AMF_VIDEO_ENCODER_HEVC_NOMINAL_RANGE_STUDIO));
    return component->Init(amf::AMF_SURFACE_NV12, width, height) == AMF_OK &&
           PropertyMatches(component, AMF_VIDEO_ENCODER_HEVC_USAGE, AMF_VIDEO_ENCODER_HEVC_USAGE_ULTRA_LOW_LATENCY) &&
           PropertyMatches(component, AMF_VIDEO_ENCODER_HEVC_QUALITY_PRESET, AMF_VIDEO_ENCODER_HEVC_QUALITY_PRESET_SPEED) &&
           PropertyMatches(component, AMF_VIDEO_ENCODER_HEVC_RATE_CONTROL_METHOD, rate_control) &&
           (rate_control == kCbr || (PropertyMatches(component, kTarget, rate) &&
                                    PropertyMatches(component, kPeak, rate) &&
                                    PropertyMatches(component, kVbv, VbvBits(rate))));
  }

  bool OpenComponent(amf::AMFFactory* factory, int rate,
                     AMF_VIDEO_ENCODER_HEVC_RATE_CONTROL_METHOD_ENUM rate_control, bool fallback) {
    // strategy: W6
    CloseComponent(encoder);
    mode = rate_control;
    if (factory->CreateComponent(session.context, AMFVideoEncoder_HEVC, &encoder) != AMF_OK || !encoder ||
        !Configure(encoder, rate, rate_control)) {
      LogRate("open-rejected", fallback, rate);
      return false;
    }

    const amf::AMFPropertyInfo* vbv_info = nullptr;
    vbv_runtime = encoder->GetPropertyInfo(kVbv, &vbv_info) == AMF_OK &&
                  vbv_info && vbv_info->AllowedChangeInRuntime();
    vbv_bits = rate_control == kPeakVbr ? VbvBits(rate) : -1;
    if (rate_control == kCbr) encoder->GetProperty(kVbv, &vbv_bits);
    target = rate;
    LogRate("open", fallback, rate);
    return true;
  }

  bool SetRate(int rate) {
    if (!encoder) return false;
    if (rate == target) return true;

    // VBV is static unless this driver explicitly advertises runtime writes.
    // Keep the opening buffer on static drivers until a normal format change.
    const bool resize_vbv = mode == kPeakVbr && vbv_runtime;
    const auto bits = VbvBits(rate);
    const bool rates_set = SetRates(encoder, rate, target);
    if (rates_set && (!resize_vbv || SetChecked(encoder, kVbv, bits))) {
      target = rate;
      if (resize_vbv) vbv_bits = bits;
      if (mode == kPeakVbr) LogRate(resize_vbv ? "rate" : "rate-retained-vbv", false, rate);
      return true;
    }

    LogRate(rates_set ? "vbv-rejected" : "rate-rejected", false, rate);
    const bool rates_restored = SetRates(encoder, target, rate);
    const bool vbv_restored = !rates_set || PropertyMatches(encoder, kVbv, vbv_bits) ||
                              SetChecked(encoder, kVbv, vbv_bits);
    // A partially configured AMF encoder cannot take further input. The
    // caller's existing encode-failure path falls back to Media Foundation.
    if (!rates_restored || !vbv_restored) CloseComponent(encoder);
    return false;
  }
};

std::unique_ptr<AmdAmfEncoder> AmdAmfEncoder::Open(ID3D11Device* device, int width, int height, int fps, int bitrate, bool hevc, FILE* log) {
  auto state = std::make_unique<Impl>(hevc);
  const auto& p = state->properties;
  if (!state->session.Open(device)) return nullptr;
  if (hevc) {
    state->width = width;
    state->height = height;
    state->fps = fps;
    state->vbv_ms = kVbrVbvMs;
    state->log = log;
    if (!state->OpenComponent(state->session.factory, bitrate, kPeakVbr, false) &&
        !state->OpenComponent(state->session.factory, bitrate, kCbr, true)) return nullptr;
    return std::unique_ptr<AmdAmfEncoder>(new AmdAmfEncoder(std::move(state)));
  }
  if (state->session.factory->CreateComponent(state->session.context, p.component, &state->encoder) != AMF_OK ||
      !state->encoder) return nullptr;
  auto& e = state->encoder;
  if (e->SetProperty(p.usage, p.ull) != AMF_OK || e->SetProperty(p.quality, p.speed) != AMF_OK ||
      e->SetProperty(p.control, p.cbr) != AMF_OK ||
      e->SetProperty(p.size, AMFConstructSize(width, height)) != AMF_OK ||
      e->SetProperty(p.fps, AMFConstructRate(fps, 1)) != AMF_OK || !state->h264_rate.Set(e, p, bitrate)) return nullptr;
  e->SetProperty(p.analysis, false);
  e->SetProperty(p.preencode, false);
  e->SetProperty(p.latency, true);
  e->SetProperty(p.output, p.whole_frame);
  e->SetProperty(p.refs, amf_int64{1});
  e->SetProperty(p.gop, amf_int64{fps} * 60);
  e->SetProperty(p.filler, false);
  e->SetProperty(p.skip, false);
  e->SetProperty(p.timeout, amf_int64{20});
  {
    e->SetProperty(AMF_VIDEO_ENCODER_PROFILE, AMF_VIDEO_ENCODER_PROFILE_HIGH);
    e->SetProperty(AMF_VIDEO_ENCODER_PROFILE_LEVEL, H264Level(width, height, fps, bitrate));
    e->SetProperty(AMF_VIDEO_ENCODER_B_PIC_PATTERN, amf_int64{0});
    e->SetProperty(AMF_VIDEO_ENCODER_HEADER_INSERTION_SPACING, amf_int64{0});
    e->SetProperty(AMF_VIDEO_ENCODER_FULL_RANGE_COLOR, false);
    e->SetProperty(AMF_VIDEO_ENCODER_OUTPUT_COLOR_PROFILE, AMF_VIDEO_CONVERTER_COLOR_PROFILE_709);
    e->SetProperty(AMF_VIDEO_ENCODER_OUTPUT_TRANSFER_CHARACTERISTIC, AMF_COLOR_TRANSFER_CHARACTERISTIC_BT709);
    e->SetProperty(AMF_VIDEO_ENCODER_OUTPUT_COLOR_PRIMARIES, AMF_COLOR_PRIMARIES_BT709);
  }
  if (e->Init(amf::AMF_SURFACE_NV12, width, height) != AMF_OK ||
      !CheckH264Amf(e, fps, bitrate)) return nullptr;
  return std::unique_ptr<AmdAmfEncoder>(new AmdAmfEncoder(std::move(state)));
}

bool AmdAmfEncoder::Encode(ID3D11Texture2D* texture, int64_t pts, int64_t duration, bool idr, const Output& output) {
  if (!impl_->encoder) return false;
  amf::AMFSurfacePtr input;
  AMF_RESULT result = impl_->session.context->CreateSurfaceFromDX11Native(texture, &input, nullptr);
  if (result != AMF_OK) return false;
  input->SetPts(pts);
  input->SetDuration(duration);
  const auto& p = impl_->properties;
  if (idr && (input->SetProperty(p.force, p.idr) != AMF_OK || input->SetProperty(p.header, true) != AMF_OK ||
              (p.pps && input->SetProperty(p.pps, true) != AMF_OK))) return false;
  result = impl_->encoder->SubmitInput(input);
  if (result != AMF_OK) return false;
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(120);
  do {
    amf::AMFDataPtr data;
    // strategy: W7
    result = impl_->encoder->QueryOutput(&data);
    if (result == AMF_OK && data) {
      amf::AMFBufferPtr buffer(data);
      if (!buffer || !buffer->GetNative() || !buffer->GetSize() || data->GetPts() != pts) return false;
      output(static_cast<const uint8_t*>(buffer->GetNative()), buffer->GetSize());
      return true;
    }
    if (result != AMF_OK && result != AMF_REPEAT && result != AMF_NEED_MORE_INPUT) break;
    std::this_thread::sleep_for(std::chrono::microseconds(200));
  } while (std::chrono::steady_clock::now() < deadline);
  return false;
}

bool AmdAmfEncoder::SetBitrate(int bitrate) {
  if (impl_->hevc) return impl_->SetRate(bitrate);
  return impl_->h264_rate.Set(impl_->encoder, impl_->properties, bitrate);
}

bool CheckH264Amf(amf::AMFComponent* e, int fps, int bitrate) {
  const auto& p = AmfProperties(false);
  const auto b = ReadAmf(e, AMF_VIDEO_ENCODER_B_PIC_PATTERN);
  const auto profile = ReadAmf(e, AMF_VIDEO_ENCODER_PROFILE);
  const auto matrix = ReadAmf(e, AMF_VIDEO_ENCODER_OUTPUT_COLOR_PROFILE);
  const auto transfer = ReadAmf(e, AMF_VIDEO_ENCODER_OUTPUT_TRANSFER_CHARACTERISTIC);
  const auto primaries = ReadAmf(e, AMF_VIDEO_ENCODER_OUTPUT_COLOR_PRIMARIES);
  const auto full = ReadAmf(e, AMF_VIDEO_ENCODER_FULL_RANGE_COLOR);
  const auto latency = ReadAmf(e, p.latency);
  const auto gop = ReadAmf(e, p.gop);
  const auto refs = ReadAmf(e, p.refs);
  const auto analysis = ReadAmf(e, p.analysis);
  const auto preencode = ReadAmf(e, p.preencode);
  const auto filler = ReadAmf(e, p.filler);
  const auto skip = ReadAmf(e, p.skip);
  const auto output = ReadAmf(e, p.output);
  const auto headers = ReadAmf(e, AMF_VIDEO_ENCODER_HEADER_INSERTION_SPACING);
  const bool ok = CheckAmfPreset(e, p) && latency == 1 && b == 0 && profile == AMF_VIDEO_ENCODER_PROFILE_HIGH &&
                  gop == fps * 60 && refs == 1 && filler == 0 && skip == 0 && headers == 0 &&
                  (analysis == 0 || analysis == -1) && (preencode == 0 || preencode == -1) &&
                  (output == p.whole_frame || output == -1) && matrix == AMF_VIDEO_CONVERTER_COLOR_PROFILE_709 &&
                  transfer == AMF_COLOR_TRANSFER_CHARACTERISTIC_BT709 && primaries == AMF_COLOR_PRIMARIES_BT709 &&
                  full == 0 && ReadAmf(e, p.target) == bitrate && ReadAmf(e, p.peak) == bitrate;
  return ok;
}

AmdAmfEncoder::AmdAmfEncoder(std::unique_ptr<Impl> impl) : impl_(std::move(impl)) {}
AmdAmfEncoder::~AmdAmfEncoder() = default;

}  // namespace openremote_native::media_internal
