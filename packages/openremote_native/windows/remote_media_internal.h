// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Internal helpers and host-side media classes shared across Windows media
// translation units.
#ifndef OPENREMOTE_NATIVE_REMOTE_MEDIA_INTERNAL_H_
#define OPENREMOTE_NATIVE_REMOTE_MEDIA_INTERNAL_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <codecapi.h>
#include <d3d11.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <strmif.h>
#include <wrl/client.h>

#include "capture_backend_policy.h"
#include "encoder_guard.h"
#include "h264.h"
#include "remote_media.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace openremote_native {
namespace media_internal {

inline std::string Failure(const char* stage, HRESULT hr) {
  char text[160];
  std::snprintf(text, sizeof(text), "%s failed (0x%08lx)", stage, static_cast<unsigned long>(hr));
  return text;
}

// COM + Media Foundation for the current thread.
class Foundation {
 public:
  Foundation() {
    com_ = SUCCEEDED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED));
    mf_ = SUCCEEDED(::MFStartup(MF_VERSION, MFSTARTUP_LITE));
  }
  ~Foundation() {
    if (mf_) ::MFShutdown();
    if (com_) ::CoUninitialize();
  }
  bool ok() const { return mf_; }

 private:
  bool com_ = false;
  bool mf_ = false;
};

// Runs fn(first_row, end_row) over [0, rows) on a few threads.
template <typename Fn>
void ParallelRows(int rows, Fn fn) {
  const int threads = rows >= 720 ? 4 : 1;
  if (threads == 1) {
    fn(0, rows);
    return;
  }
  std::thread workers[3];
  const int chunk = ((rows / threads) + 1) & ~1;
  for (int t = 1; t < threads; ++t) {
    const int begin = (std::min)(rows, t * chunk);
    const int end = t == threads - 1 ? rows : (std::min)(rows, (t + 1) * chunk);
    workers[t - 1] = std::thread([=] { fn(begin, end); });
  }
  fn(0, (std::min)(rows, chunk));
  for (auto& w : workers) {
    if (w.joinable()) w.join();
  }
}

// BGRA screen texture -> NV12 at the encode size, on the GPU, into a small ring
// of textures the encoder reads from. 8-bit SDR uses a single-pass BT.709
// compute shader for exact rounding and MPEG-2 left chroma siting, falling back
// to the D3D11 video processor on creation failure or for HDR / 4:4:4.
class GpuNv12 {
 public:
  bool Init(ID3D11Device* device, int width, int height, uint8_t color = 0);
  bool uses_shader() const { return using_shader_; }
  // Converts [width]x[height] of [bgra]; null on failure.
  using Overlay = std::function<bool(ID3D11Texture2D*, ID3D11DeviceContext*)>;
  // Stable private DXGI input can bind directly when the cursor needs no drawing.
  ID3D11Texture2D* ConvertRetained(ID3D11Texture2D* bgra, int width, int height);
  ID3D11Texture2D* Convert(ID3D11Texture2D* bgra, int width, int height, const Overlay& overlay = {});

 private:
  static constexpr int kRing = 4;

  bool InitShader();
  void ResetShader();
  bool UseShaderFor(DXGI_FORMAT format) const;
  // Converts known colors and reads them back: a driver can accept the shader
  // and still write wrong values. Runs once per converter, on its own thread.
  bool ShaderAccurate();
  // (Re)builds the converter for a source of this size.
  bool Prepare(ID3D11Texture2D* bgra, int width, int height);
  ID3D11Texture2D* Blit(ID3D11VideoProcessorInputView* input);
  ID3D11Texture2D* BlitShader(ID3D11ShaderResourceView* input);
  Microsoft::WRL::ComPtr<ID3D11Texture2D> retained_;
  Microsoft::WRL::ComPtr<ID3D11VideoProcessorInputView> retained_view_;
  Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> retained_srv_;

  Microsoft::WRL::ComPtr<ID3D11Device> device_;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
  Microsoft::WRL::ComPtr<ID3D11VideoDevice> video_;
  Microsoft::WRL::ComPtr<ID3D11VideoContext> video_context_;
  Microsoft::WRL::ComPtr<ID3D11VideoProcessorEnumerator> enumerator_;
  Microsoft::WRL::ComPtr<ID3D11VideoProcessor> processor_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> input_;
  Microsoft::WRL::ComPtr<ID3D11VideoProcessorInputView> input_view_;
  Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> input_srv_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> ring_[kRing];
  Microsoft::WRL::ComPtr<ID3D11VideoProcessorOutputView> output_views_[kRing];
  Microsoft::WRL::ComPtr<ID3D11ComputeShader> cs_direct_;
  Microsoft::WRL::ComPtr<ID3D11ComputeShader> cs_scale_;
  Microsoft::WRL::ComPtr<ID3D11SamplerState> sampler_;
  Microsoft::WRL::ComPtr<ID3D11Buffer> cbuffer_;
  Microsoft::WRL::ComPtr<ID3D11UnorderedAccessView> y_uavs_[kRing];
  Microsoft::WRL::ComPtr<ID3D11UnorderedAccessView> uv_uavs_[kRing];
  D3D11_TEXTURE2D_DESC source_{};
  bool shader_ready_ = false;
  bool shader_checked_ = false;
  bool using_shader_ = false;
  uint8_t color_ = 0;
  int width_ = 0, height_ = 0, content_w_ = 0, content_h_ = 0;
  int next_ = 0;
};

class DirectEncoder;

class VideoEncoder {
 public:
  // Tries the GPU's H.264 encoder first (asynchronous MFT), then
  // Microsoft's software one; [hardware] false skips the GPU. H.265 and
  // AV1 are GPU only.
  using Send = std::function<bool(const uint8_t*, size_t)>;

  // [send] gets the access units; with the GPU encoder, from its own thread.
  // [device] (optional) lets the GPU encoder take D3D11 textures.
  VideoEncoder(int width, int height, int fps, int bitrate, bool hardware, Send send, ID3D11Device* device = nullptr,
               bool hevc = false, bool av1 = false, uint8_t color = 0, FILE* log = nullptr);
  ~VideoEncoder();

  bool ok() const { return ok_; }
  bool hardware() const { return async_ || direct_ != nullptr; }
  // Takes NV12 textures (EncodeTexture) as well as memory.
  bool gpu_input() const { return manager_ != nullptr || direct_ != nullptr; }
  bool uses_direct() const { return direct_ != nullptr; }
  const std::string& name() const { return name_; }
  EncoderBackend backend() const { return active_backend_; }
  const char* backend_name() const { return EncoderBackendName(active_backend_); }
  bool fell_back() const { return fallback_history_.fell_back(); }
  std::string fallback_reason() const { return fallback_history_.summary(); }
  const std::string& gpu_name() const { return gpu_info_.name; }
  const std::string& gpu_driver_version() const { return gpu_info_.driver_version; }
  EncoderTelemetry telemetry(bool gpu_surface = false) const {
    EncoderTelemetry t;
    t.encoder = name_ + (gpu_surface ? " (GPU)" : "");
    t.backend = EncoderBackendName(active_backend_);
    t.fallback = fallback_history_.fell_back();
    t.fallback_reason = fallback_history_.summary();
    t.gpu_name = gpu_info_.name;
    t.gpu_driver = gpu_info_.driver_version;
    return t;
  }
  const FallbackHistory& fallback_history() const { return fallback_history_; }
  // Preserves prior GPU fallback history when capture rebuilds VideoEncoder on memory/CPU.
  void InheritFallbackHistory(const FallbackHistory& prior, EncoderBackend failed_backend, std::string_view reason);
  bool high() const { return high_; }
  std::string error();

  // Suppress queued output from the previous source and wait for the new
  // source's first independently decodable access unit.
  void BeginDisplaySwitch(std::function<void()> ready);
  bool DisplaySwitchPending();
  void WaitForGpuInput(std::chrono::microseconds timeout);
  void WaitForAsyncOutput(std::chrono::microseconds timeout);
  bool EncodeTexture(ID3D11Texture2D* texture, int64_t source_us = 0);
  void RequestKeyframe();
  bool InvalidateRefFrames(uint64_t timestamp);
  bool SetBitrate(int bitrate);
  bool Encode(const std::vector<uint8_t>& nv12, int64_t source_us = 0);
  // Mean submit-to-output time since the last call (ms; 0 when none).
  double TakeEncodeAverage();

 private:
  void Reset();
  void CloseDirect();
  bool OpenFromChain(size_t start_index, int bitrate, ID3D11Device* device);
  bool OpenBackend(EncoderBackend backend, int bitrate, ID3D11Device* device, std::string* fail_reason);
  bool OpenDirectBackend(EncoderBackend backend, int bitrate, ID3D11Device* device, std::string* fail_reason);
  bool ReopenCurrentBackend(int bitrate, const char* reason);
  bool EncodeTextureDirect(ID3D11Texture2D* texture, int64_t source_us, int depth);
  bool OpenHardware(int bitrate, ID3D11Device* device);
  bool OpenSoftware(int bitrate);
  void LogEncoderEvent(const char* event, const char* detail = nullptr) const;
  bool Setup(int bitrate, bool amd = false);
  bool ApplyBitrate(int bitrate);
  void Outputs();
  bool EncodeAsync(IMFSample* sample);
  void NoteEncoded(std::chrono::steady_clock::time_point submitted);
  void RememberTiming(int64_t pts, int64_t source_us);
  bool TryProcessOutput(Microsoft::WRL::ComPtr<IMFSample>& owned, HRESULT& status);
  bool OutputOne(const Send& send);
  void Publish(IMFSample* sample, const Send& send);
  bool SendPicture(const uint8_t* frame, size_t size, int64_t source_us, int64_t pts, bool timed,
                   bool random_access, const Send& send, bool direct);
  bool SetOption(const GUID& key, uint32_t value);
  void Common(IMFMediaType* type, const GUID& codec) const;
  bool Normalize(const uint8_t* b, size_t n, const uint8_t** out, size_t* out_size);
  bool NormalizeAv1(const uint8_t* bytes, size_t size, bool clean, const uint8_t** out, size_t* out_size,
                    bool* random_access);
  bool Drain(const Send& send);

  Microsoft::WRL::ComPtr<IMFActivate> activate_;
  Microsoft::WRL::ComPtr<IMFTransform> encoder_;
  Microsoft::WRL::ComPtr<ICodecAPI> codec_;
  Microsoft::WRL::ComPtr<IMFMediaEventGenerator> events_;
  bool async_ = false;
  bool high_ = false;       // High profile (else Baseline)
  std::mutex stats_mutex_;  // Guards the three below.
  std::deque<std::chrono::steady_clock::time_point> submitted_;
  double encode_total_ = 0;
  int encode_count_ = 0;
  std::mutex timing_mutex_;
  std::map<int64_t, int64_t> timing_by_pts_;
  std::vector<uint8_t> h264_tagged_;
  Microsoft::WRL::ComPtr<IMFDXGIDeviceManager> manager_;
  Microsoft::WRL::ComPtr<ID3D11Device> hardware_device_;
  std::shared_ptr<DirectEncoder> direct_;
  std::unique_ptr<WatchdogWorker> direct_worker_;
  bool direct_keyframe_ = true;
  GpuAdapterInfo gpu_info_;
  std::vector<EncoderBackend> backend_chain_;
  size_t chain_index_ = 0;
  EncoderBackend active_backend_ = EncoderBackend::Unknown;
  FallbackHistory fallback_history_;
  EncoderHealthGuard health_guard_;
  std::mutex bitrate_guard_mutex_;
  BitrateComplianceMonitor bitrate_monitor_;
  std::atomic<bool> mft_reopen_for_bitrate_{false};
  Send send_;
  std::thread output_thread_;
  std::mutex mutex_, option_mutex_;
  std::condition_variable wake_;
  int need_input_ = 0;
  int in_flight_ = 0;
  AsyncOutputWaitGuard async_wait_guard_;
  bool failed_ = false;
  std::string name_;
  MFT_OUTPUT_STREAM_INFO info_{};
  std::vector<uint8_t> annex_;
  std::vector<uint8_t> av1_sequence_;
  int width_, height_, fps_;
  bool hevc_, av1_;
  uint8_t color_;
  FILE* encoder_log_;
  int peak_bitrate_ = 0;
  int bitrate_ = 0;
  int64_t frame_ = 0;
  std::mutex display_mutex_;
  int64_t first_display_time_ = -1;
  std::function<void()> display_ready_;
  bool ok_ = false;
  std::string error_;
};

bool ProbeHevcEncoder();

}  // namespace media_internal
}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_MEDIA_INTERNAL_H_
