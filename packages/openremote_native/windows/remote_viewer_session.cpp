// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_viewer_session.h"
#include "remote_multiscreen_windows.h"
#include "remote_window_viewer.h"
#include "remote_clipboard.h"

#include <objbase.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <map>
#include <mutex>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include "decoded_picture.h"
#include "remote_audio.h"
#include "remote_channel_internal.h"
#include "remote_json.h"
#include "remote_media.h"
#include "remote_microphone_codec.h"
#include "remote_picture_surface.h"
#include "viewer_picture_output.h"
#include "viewer_texture_notification.h"
#include "viewer_texture_lifetime.h"

namespace openremote_native {

using channel_internal::CodecsArgument;
using channel_internal::EventSink;
using channel_internal::kAudio;
using channel_internal::kCommand;
using channel_internal::kMaxFrame;
using channel_internal::kVideo;
using channel_internal::OnMain;
using channel_internal::PipeWriter;
using channel_internal::ReadExactly;
using channel_internal::RemoteLog;
using channel_internal::Spawn;
using channel_internal::TerminateLater;
using channel_internal::V;
using channel_internal::Wide;
using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

// OPENREMOTE_WIN_SYNC_PRESENT=1: the decoder's thread converts for Flutter, and
// there is no picture window.
bool UseAsyncPresentation(VideoSurfaces* surfaces) {
  wchar_t sync[2]{};
  return surfaces && surfaces->supports_concurrent_presentation() &&
         !(::GetEnvironmentVariableW(L"OPENREMOTE_WIN_SYNC_PRESENT", sync, 2) == 1 && sync[0] == L'1');
}

// One-shot platform-thread microphone setup timers.
std::map<UINT_PTR, std::function<void(UINT_PTR)>> mic_timers;

void CALLBACK MicrophoneTimerCallback(HWND, UINT, UINT_PTR timer, DWORD) {
  if (auto it = mic_timers.find(timer); it != mic_timers.end()) {
    auto action = std::move(it->second);
    mic_timers.erase(it);
    ::KillTimer(nullptr, timer);
    action(timer);
  }
}

uint32_t ReadEpoch(const EncodableMap& event) {
  const auto* value = json::Field(event, "epoch");
  if (!value) return 0;
  const auto* int32 = std::get_if<int32_t>(value);
  const auto* int64 = std::get_if<int64_t>(value);
  const int64_t number = int32 ? *int32 : int64 ? *int64 : 0;
  return (number > 0 && number <= UINT32_MAX) ? static_cast<uint32_t>(number) : 0;
}

}  // namespace

// The latest decoded frame for Flutter's Texture widget: a shared D3D11
// texture when there is a usable GPU, else a pixel buffer Flutter uploads.
class VideoTexture {
 public:
  VideoTexture(flutter::TextureRegistrar* registrar, IDXGIAdapter* adapter, bool gpu = true) : registrar_(registrar) {
    if (gpu) surfaces_ = VideoSurfaces::Create(adapter);
    if (surfaces_) {
      variant_ = std::make_unique<flutter::TextureVariant>(flutter::GpuSurfaceTexture(
          kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle,
          [this](size_t, size_t) -> const FlutterDesktopGpuSurfaceDescriptor* { return Describe(); }));
    } else {
      variant_ = std::make_unique<flutter::TextureVariant>(flutter::PixelBufferTexture(
          [this](size_t, size_t) -> const FlutterDesktopPixelBuffer* { return Copy(); }));
    }
    id_ = registrar_->RegisterTexture(variant_.get());
  }

  int64_t id() const { return id_; }

  // Null on the pixel buffer path.
  VideoSurfaces* surfaces() const { return surfaces_.get(); }

  // GPU path: [picture] was converted. [copy]: the picture window shows it, and
  // this only fills in around it.
  void Converted(const DecodedPicture& picture, bool copy, std::function<void()> color_shown) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!active_) return;
    copy_ = copy;
    published_at_ = picture.decoded_at;
    counted_ = copy;
    color_shown_ = std::move(color_shown);
    NotifyLocked();
  }

  // GPU path: the picture window took [picture].
  void InWindow(const DecodedPicture& picture) {
    std::lock_guard<std::mutex> lock(mutex_);
    RecordFrameLatencyLocked(picture.timing);
    published_at_ = picture.decoded_at;
    counted_ = false;
    NoteShownLocked();
  }

  // A free buffer from the pool (decoder thread).
  std::shared_ptr<RgbaFrame> Take(int width, int height) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!active_) return nullptr;
    for (auto& frame : pool_) {
      if (frame.use_count() == 1) return frame;
    }
    if (pool_.size() >= 4) return nullptr;  // Drop this frame.
    pool_.push_back(std::make_shared<RgbaFrame>());
    return pool_.back();
  }

  // Returns true when the size changed.
  bool Publish(std::shared_ptr<RgbaFrame> frame, std::optional<FrameLatencyAnchor> timing = std::nullopt,
               std::function<void()> color_shown = {}) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!active_) return false;
    const bool resized = frame->width != width_ || frame->height != height_;
    width_ = frame->width;
    height_ = frame->height;
    latest_ = std::move(frame);
    frame_timing_ = timing;
    published_at_ = std::chrono::steady_clock::now();
    counted_ = false;
    color_shown_ = std::move(color_shown);
    NotifyLocked();
    return resized;
  }

  // Platform thread. [self] keeps this alive until Flutter lets go.
  static void Dispose(std::shared_ptr<VideoTexture> self) {
    {
      std::lock_guard<std::mutex> lock(self->mutex_);
      if (!self->active_) return;
      self->active_ = false;
    }
    self->registrar_->UnregisterTexture(self->id_, [self] {});
  }

  struct DisplayStats { double average_ms; int count; int gaps; int gaps50; double max_gap_ms; };
  DisplayStats TakeDisplayStats() {
    std::lock_guard<std::mutex> lock(mutex_);
    const double average = display_count_ ? display_total_ / display_count_ : 0;
    DisplayStats result{average, display_count_, output_gaps_, output_gaps50_, max_gap_ms_};
    display_total_ = max_gap_ms_ = 0;
    display_count_ = output_gaps_ = output_gaps50_ = 0;
    return result;
  }

  struct FrameLatencyStats { double ms; double error_ms; std::string source; };
  std::optional<FrameLatencyStats> TakeFrameLatencyAverage() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!frame_latency_count_) return std::nullopt;
    FrameLatencyStats result{frame_latency_total_ / frame_latency_count_, frame_latency_error_us_ / 1000.0,
                             std::string(1, frame_latency_source_)};
    frame_latency_total_ = 0;
    frame_latency_count_ = 0;
    frame_latency_error_us_ = 0;
    frame_latency_source_ = 0;
    return result;
  }

  // Copies the latest decoded frame into tightly packed pixels and encodes PNG.
  bool SnapshotPng(std::vector<uint8_t>* png, int* width, int* height) {
    std::vector<uint8_t> pixels;
    int w = 0, h = 0;
    bool bgra = true;
    if (surfaces_) {
      if (!surfaces_->ReadFrame(&pixels, &w, &h)) return false;
      bgra = true;
    } else {
      std::shared_ptr<RgbaFrame> frame;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!active_ || !latest_) return false;
        frame = latest_;
      }
      if (!frame || frame->width <= 0 || frame->height <= 0 ||
          frame->pixels.size() < static_cast<size_t>(frame->width) * static_cast<size_t>(frame->height) * 4) {
        return false;
      }
      w = frame->width;
      h = frame->height;
      pixels = frame->pixels;
      bgra = false;
    }
    const HRESULT com_hr = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    const bool com_init = SUCCEEDED(com_hr);
    bool ok = false;
    {
      using Microsoft::WRL::ComPtr;
      ComPtr<IWICImagingFactory> factory;
      ComPtr<IStream> stream;
      ComPtr<IWICBitmapEncoder> encoder;
      ComPtr<IWICBitmapFrameEncode> frame_encode;
      WICPixelFormatGUID format = bgra ? GUID_WICPixelFormat32bppBGRA : GUID_WICPixelFormat32bppRGBA;
      if (SUCCEEDED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                                       IID_PPV_ARGS(&factory))) &&
          SUCCEEDED(::CreateStreamOnHGlobal(nullptr, TRUE, &stream)) &&
          SUCCEEDED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder)) &&
          SUCCEEDED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) &&
          SUCCEEDED(encoder->CreateNewFrame(&frame_encode, nullptr)) &&
          SUCCEEDED(frame_encode->Initialize(nullptr)) &&
          SUCCEEDED(frame_encode->SetSize(static_cast<UINT>(w), static_cast<UINT>(h))) &&
          SUCCEEDED(frame_encode->SetPixelFormat(&format))) {
        const UINT stride = static_cast<UINT>(w) * 4;
        const UINT size = stride * static_cast<UINT>(h);
        // Convert RGBA to BGRA if WIC chose BGRA for PNG encoding.
        if (!bgra && IsEqualGUID(format, GUID_WICPixelFormat32bppBGRA)) {
          for (size_t i = 0; i + 3 < pixels.size(); i += 4) std::swap(pixels[i], pixels[i + 2]);
        }
        if (SUCCEEDED(frame_encode->WritePixels(static_cast<UINT>(h), stride, size, pixels.data())) &&
            SUCCEEDED(frame_encode->Commit()) && SUCCEEDED(encoder->Commit())) {
          STATSTG stat{};
          HGLOBAL hmem = nullptr;
          if (SUCCEEDED(stream->Stat(&stat, STATFLAG_NONAME)) &&
              stat.cbSize.QuadPart > 0 && stat.cbSize.QuadPart <= (64ULL << 20) &&
              SUCCEEDED(::GetHGlobalFromStream(stream.Get(), &hmem)) && hmem) {
            const size_t bytes = static_cast<size_t>(stat.cbSize.QuadPart);
            if (const void* ptr = ::GlobalLock(hmem)) {
              png->assign(static_cast<const uint8_t*>(ptr), static_cast<const uint8_t*>(ptr) + bytes);
              ::GlobalUnlock(hmem);
              *width = w;
              *height = h;
              ok = !png->empty();
            }
          }
        }
      }
    }
    if (com_init) ::CoUninitialize();
    return ok;
  }

 private:
  void NotifyLocked() {
    if (!active_) return;
    // strategy: W11
    notification_.Publish([this] { return registrar_->MarkTextureFrameAvailable(id_); });
  }

  // Raster thread.
  const FlutterDesktopGpuSurfaceDescriptor* Describe() {
    void* handle = nullptr;
    int w = 0, h = 0;
    std::optional<FrameLatencyAnchor> timing;
    bool more = false;
    {
      // Before Acquire: a picture presented from here on asks for its own wake.
      std::lock_guard<std::mutex> lock(mutex_);
      notification_.BeginTake();
    }
    if (!surfaces_->Acquire(&handle, &w, &h, nullptr, &timing, &more)) return nullptr;
    if (more) {
      std::lock_guard<std::mutex> lock(mutex_);
      NotifyLocked();
    }
    NoteTaken(timing);
    surface_ = {};
    surface_.struct_size = sizeof(surface_);
    surface_.handle = handle;
    surface_.width = surface_.visible_width = static_cast<size_t>(w);
    surface_.height = surface_.visible_height = static_cast<size_t>(h);
    surface_.format = kFlutterDesktopPixelFormatBGRA8888;
    return &surface_;
  }

  const FlutterDesktopPixelBuffer* Copy() {
    std::lock_guard<std::mutex> lock(mutex_);
    notification_.BeginTake();
    if (!latest_) return nullptr;
    showing_ = latest_;
    RecordFrameLatencyLocked(std::exchange(frame_timing_, std::nullopt));
    NoteShownLocked();
    buffer_.buffer = showing_->pixels.data();
    buffer_.width = static_cast<size_t>(showing_->width);
    buffer_.height = static_cast<size_t>(showing_->height);
    buffer_.release_callback = nullptr;
    buffer_.release_context = nullptr;
    return &buffer_;
  }

  // False: a copy of what the picture window shows, which counts it.
  bool NoteTaken(std::optional<FrameLatencyAnchor> timing) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (copy_) return false;
    RecordFrameLatencyLocked(timing);
    NoteShownLocked();
    return true;
  }
  void RecordFrameLatencyLocked(const std::optional<FrameLatencyAnchor>& timing) {
    if (!timing) return;
    const auto ms = timing->Milliseconds(std::chrono::steady_clock::now());
    if (!ms) return;
    if (frame_latency_count_ > 0 && frame_latency_source_ != timing->source) {
      frame_latency_total_ = 0;
      frame_latency_count_ = 0;
      frame_latency_error_us_ = 0;
    }
    frame_latency_total_ += *ms;
    ++frame_latency_count_;
    frame_latency_error_us_ = (std::max)(frame_latency_error_us_, timing->error_us);
    frame_latency_source_ = timing->source;
  }
  void NoteShownLocked() {
    if (color_shown_) OnMain(std::exchange(color_shown_, {}));
    if (counted_) return;
    counted_ = true;
    const auto now = std::chrono::steady_clock::now();
    if (last_output_) {
      const auto gap = now - *last_output_;
      if (gap > std::chrono::milliseconds(50)) ++output_gaps50_;
      if (gap > std::chrono::milliseconds(100)) ++output_gaps_;
      max_gap_ms_ = (std::max)(max_gap_ms_, std::chrono::duration<double, std::milli>(gap).count());
    }
    last_output_ = now;
    display_total_ += std::chrono::duration<double, std::milli>(now - published_at_).count();
    ++display_count_;
  }

  flutter::TextureRegistrar* registrar_;
  std::unique_ptr<flutter::TextureVariant> variant_;
  int64_t id_ = -1;
  std::mutex mutex_;
  bool active_ = true;
  ViewerTextureNotification notification_{/*coalesce=*/true};
  std::vector<std::shared_ptr<RgbaFrame>> pool_;
  std::shared_ptr<RgbaFrame> latest_;
  std::shared_ptr<RgbaFrame> showing_;
  FlutterDesktopPixelBuffer buffer_{};
  std::unique_ptr<VideoSurfaces> surfaces_;
  FlutterDesktopGpuSurfaceDescriptor surface_{};
  // Decoded-to-taken-by-Flutter wait since the last TakeDisplayStats.
  std::chrono::steady_clock::time_point published_at_{};
  bool counted_ = true;
  bool copy_ = false;
  std::function<void()> color_shown_;
  double display_total_ = 0;
  int display_count_ = 0;
  int output_gaps_ = 0, output_gaps50_ = 0;
  double max_gap_ms_ = 0;
  std::optional<std::chrono::steady_clock::time_point> last_output_;
  std::optional<FrameLatencyAnchor> frame_timing_;
  double frame_latency_total_ = 0;
  int frame_latency_count_ = 0;
  uint32_t frame_latency_error_us_ = 0;
  char frame_latency_source_ = 0;
  int width_ = 0, height_ = 0;
};

struct ViewerSession::Screen {
  std::shared_ptr<VideoTexture> texture;
  // Null without a usable GPU: decoded to memory and painted by GDI.
  std::shared_ptr<PictureSurface> surface;
  std::shared_ptr<PictureOutput> output;
};

// The reader thread opens and closes them; the platform thread gives them a
// place.
struct ViewerSession::Screens {
  ViewerTextureLifetime<VideoTexture> registrations;
  std::shared_ptr<Screen> Get(int slot) {
    std::lock_guard<std::mutex> lock(mutex);
    return list[slot - 1];
  }
  // Returns the one to retire.
  std::shared_ptr<Screen> Put(int slot, std::shared_ptr<Screen> screen) {
    std::lock_guard<std::mutex> lock(mutex);
    if (closed) return screen;
    return std::exchange(list[slot - 1], std::move(screen));
  }
  std::mutex mutex;
  std::array<std::shared_ptr<Screen>, 3> list;
  bool closed = false;
};

ViewerSession::ViewerSession(flutter::TextureRegistrar* textures, IDXGIAdapter* adapter, HWND window, EventSink sink)
    : texture_(std::make_shared<VideoTexture>(textures, adapter)),
      textures_(textures), adapter_(adapter), screens_(std::make_shared<Screens>()),
      multiscreen_windows_(std::make_shared<MultiScreenWindows>()),
      window_viewer_(std::make_shared<WindowRemoteViewer>()), sink_(std::move(sink)), window_(window) {}

ViewerSession::~ViewerSession() {
  CancelMicrophoneTimer();
  microphone_.reset();
  if (process_.process) ::CloseHandle(process_.process);
}

int64_t ViewerSession::texture_id() const { return texture_->id(); }

bool ViewerSession::Start(const std::string& server, const EncodableMap& connect) {
  auto* surfaces = texture_->surfaces();
  auto codecs = CodecsArgument(VideoDecoder::CanDecodeHevc(surfaces), VideoDecoder::CanDecodeAv1(surfaces));
  if (VideoDecoder::CanDecodeHevcColor(surfaces, 1)) codecs += L",h265-444";
  OpenPictureOutput();
  if (output_ && output_->has_window() && PictureSurface::HasHDROutput() &&
      VideoDecoder::CanDecodeHevcColor(surfaces, 2)) codecs += L",h265-hdr";
  if (!Spawn(L"viewer -server \"" + Wide(server) + L"\" -codecs " + codecs, &process_)) {
    if (surface_) surface_->Close();
    VideoTexture::Dispose(texture_);
    return false;
  }
  writer_ = std::make_unique<PipeWriter>(process_.input);
  // The token goes only through the private pipe, never argv.
  auto viewer_connect = connect;
  viewer_connect[V("receiveTiming")] = EncodableValue(true);
  viewer_connect[V("multiscreen")] = EncodableValue(true);
  viewer_connect[V("windowRemote")] = EncodableValue(true);
  writer_->Line(viewer_connect);
  std::weak_ptr<ViewerSession> weak = shared_from_this();
  window_viewer_->SetMainWindow(window_);
  window_viewer_->create_texture = [registrar = textures_, adapter = adapter_](bool gpu) {
    auto texture = std::make_shared<VideoTexture>(registrar, adapter.Get(), gpu);
    WindowRemoteViewer::ViewTexture view;
    view.id = texture->id();
    if (auto surfaces = texture->surfaces()) {
      view.surfaces = std::shared_ptr<VideoSurfaces>(texture, surfaces);
      view.converted = [texture](const DecodedPicture& picture, bool copy, std::function<void()> taken) {
        texture->Converted(picture, copy, std::move(taken));
      };
    } else {
      view.publish = [texture](std::shared_ptr<RgbaFrame> frame) { texture->Publish(std::move(frame)); };
    }
    view.dispose = [texture] { VideoTexture::Dispose(texture); };
    return view;
  };
  window_viewer_->SetCallbacks(
      [weak](const EncodableMap& input) { if (auto self = weak.lock()) self->Input(input); },
      [weak](const EncodableMap& cmd) { if (auto self = weak.lock(); self && !self->closed_) self->writer_->Line(cmd); },
      [weak](EncodableMap ev) { if (auto self = weak.lock()) self->Emit(std::move(ev)); });
  auto texture = texture_;
  HANDLE output = process_.output;
  std::thread([weak, texture, pictures = output_, output, muted = muted_, screens = screens_,
               window_viewer = window_viewer_] {
    ReadLoop(weak, texture, pictures, output, muted, screens, window_viewer);
  }).detach();
  return true;
}

void ViewerSession::Input(const EncodableMap& input) {
  if (!closed_) writer_->Line({{V("kind"), V("input")}, {V("input"), EncodableValue(input)}});
}

void ViewerSession::Clipboard(const EncodableMap& clip) {
  if (!closed_) writer_->Line({{V("kind"), V(json::Str(clip, "id").empty() ? "clipboard" : "clipboard-v2")},
                               {V("clip"), EncodableValue(clip)}});
}

void ViewerSession::SetSmooth(bool on) {
  smooth_.store(on);
  if (auto* surfaces = texture_->surfaces()) surfaces->SetSmooth(on);
  if (screens_) {
    for (int slot = 1; slot <= 3; ++slot) {
      if (auto screen = screens_->Get(slot); screen && screen->texture) {
        if (auto* surfaces = screen->texture->surfaces()) surfaces->SetSmooth(on);
      }
    }
  }
  if (window_viewer_) window_viewer_->SetSmooth(on);
}

void ViewerSession::LaunchApp(const std::string& request, const std::string& app_id) {
  if (!closed_) {
    writer_->Line({{V("kind"), V("launch-app")},
                   {V("id"), EncodableValue(request)}, {V("appId"), EncodableValue(app_id)}});
  }
}

bool ViewerSession::native_video() const {
  return output_ && output_->has_window() && PictureOutput::SdrWindowEnabled();
}

void ViewerSession::OpenPictureOutput() {
  auto* surfaces = texture_->surfaces();
  if (!surfaces) return;
  const std::weak_ptr<ViewerSession> weak = shared_from_this();
  // strategy: W9
  const bool threaded = UseAsyncPresentation(surfaces);
  if (threaded && window_) {
    surface_ = std::make_shared<PictureSurface>(window_, [weak] {
      if (auto self = weak.lock(); self && self->output_) self->output_->Wake();
    });
  }
  PictureOutput::Events events;
  // [texture] keeps [surfaces] alive.
  events.texture = [texture = texture_, surfaces](const DecodedPicture& picture, bool copy,
                                                 std::function<void()> taken) {
    if (!surfaces->Present(picture)) return false;
    texture->Converted(picture, copy, std::move(taken));
    return true;
  };
  events.presented = [texture = texture_](const DecodedPicture& picture) {
    texture->InWindow(picture);
  };
  events.resized = [weak](int width, int height) {
    OnMain([weak, width, height] {
      if (auto self = weak.lock()) {
        self->Emit({{V("kind"), V("video-size")}, {V("width"), EncodableValue(width)},
                    {V("height"), EncodableValue(height)}});
      }
    });
  };
  events.window_unavailable = [weak] {
    RemoteLog("viewer: no picture window, Flutter shows the picture");
    OnMain([weak] {
      if (auto self = weak.lock()) self->Emit({{V("kind"), V("native-display-unavailable")}});
    });
  };
  events.device_lost = [weak] {
    RemoteLog("viewer: graphics device lost");
    OnMain([weak] {
      if (auto self = weak.lock()) self->Emit({{V("kind"), V("error")}, {V("error"), V("Video decoder failed")}});
    });
  };
  output_ = std::make_shared<PictureOutput>(surface_, threaded, std::move(events));
}

// Reader thread. Its picture window opens with a split window to go in.
std::shared_ptr<ViewerSession::Screen> ViewerSession::OpenScreen(int slot) {
  auto screen = std::make_shared<Screen>();
  auto texture = screen->texture = screens_->registrations.Register([this] {
    return std::make_shared<VideoTexture>(textures_, adapter_.Get());
  });
  if (!texture) return nullptr;
  auto* surfaces = texture->surfaces();
  if (!surfaces) return screen;
  surfaces->SetSmooth(smooth_.load());
  const std::weak_ptr<Screen> weak_screen = screen;
  const bool threaded = UseAsyncPresentation(surfaces);
  if (threaded) {
    screen->surface = std::make_shared<PictureSurface>(nullptr, [weak_screen] {
      if (auto self = weak_screen.lock(); self && self->output) self->output->Wake();
    });
  }
  const std::weak_ptr<ViewerSession> weak = shared_from_this();
  PictureOutput::Events events;
  events.texture = [texture, surfaces](const DecodedPicture& picture, bool copy,
                                                                             std::function<void()> taken) {
    if (!surfaces->Present(picture)) return false;
    texture->Converted(picture, copy, std::move(taken));
    return true;
  };
  events.resized = [](int, int) {};
  events.window_unavailable = [slot] { RemoteLog(("viewer: no picture window for display " + std::to_string(slot)).c_str()); };
  events.device_lost = [weak] { ScreenFailed(weak); };
  screen->output = std::make_shared<PictureOutput>(screen->surface, threaded, std::move(events));
  return screen;
}

// Any thread but the platform one, after its decoder is gone.
void ViewerSession::Retire(std::shared_ptr<Screen> screen) {
  if (!screen) return;
  if (screen->output) screen->output->Stop();
  OnMain([screen = std::move(screen)] {
    if (screen->surface) screen->surface->Close();
    VideoTexture::Dispose(screen->texture);
  });
}

void ViewerSession::Host(int slot, HWND window, const RECT& picture) {
  auto surface = surface_;
  if (slot > 0) {
    const auto screen = screens_->Get(slot);
    surface = screen ? screen->surface : nullptr;
  }
  if (surface) surface->SetHost(window, picture);
}

void ViewerSession::ScreenFailed(std::weak_ptr<ViewerSession> weak) {
  OnMain([weak] {
    if (auto self = weak.lock(); self && !self->closed_) {
      self->writer_->Line({{V("kind"), V("multiscreen-set")}, {V("enabled"), EncodableValue(false)}});
      self->Emit({{V("kind"), V("multiscreen-window-closed")}, {V("error"), V("Auxiliary decoder failed")}});
    }
  });
}

void ViewerSession::StartColorTrack(std::weak_ptr<ViewerSession> weak, PictureOutput& pictures,
                                    const std::string& codec, const std::string& request) {
  pictures.StartTrack(
      [weak, codec, request] {
        OnMain([weak, codec, request] {
          auto self = weak.lock();
          if (!self || self->closed_) return;
          self->writer_->Line({{V("kind"), V("video-color-rendered")}, {V("codec"), EncodableValue(codec)},
                               {V("id"), EncodableValue(request)}});
          self->Emit({{V("kind"), V("decoder")},
                      {V("decoder"), V(codec == "h265-hdr" ? "H.265 Main 10 \xC2\xB7 D3D11 (GPU)"
                                                           : "H.265 4:4:4 \xC2\xB7 D3D11 (GPU)")}});
        });
      },
      [weak, codec] {
        OnMain([weak, codec] {
          if (auto self = weak.lock(); self && !self->closed_) {
            self->writer_->Line({{V("kind"), V("video-color-lost")}, {V("codec"), EncodableValue(codec)}});
          }
        });
      });
}

void ViewerSession::PictureViewport(const RECT& bounds, const std::vector<RECT>& exclusions) {
  if (surface_ && !closed_) surface_->SetBounds(bounds, exclusions);
}

void ViewerSession::Quality(EncodableMap command) {
  if (closed_) return;
  const std::string kind = json::Str(command, "kind");
  if (kind == "desktop-window-info") {
    multiscreen_windows_->session.Configure(window_,command);
    multiscreen_windows_->session.mount = [weak = weak_from_this()](HWND host) {
      if (auto self = weak.lock()) {
        self->Emit({{V("kind"), V("desktop-viewport-created")},
                    {V("host"), EncodableValue(reinterpret_cast<int64_t>(host))}});
      }
    };
    window_viewer_->session=multiscreen_windows_->session;
    return;
  }
  if (kind == "desktop-window-stats") {
    multiscreen_windows_->Stats(command);
    window_viewer_->session.rtt=multiscreen_windows_->session.rtt;
    return;
  }
  if (kind == "multiscreen-presentation") {
    writer_->Line(command);
    Input({{V("kind"),V("release")}});
    if (json::Bool(command, "enabled")) {
      std::weak_ptr<ViewerSession> weak = shared_from_this();
      multiscreen_windows_->Show(multiscreen_state_, can_control_,
        [weak](const EncodableMap& input) { if (const auto self = weak.lock()) self->Input(input); },
        [weak](int slot,uint32_t epoch) { if (const auto self = weak.lock())
          self->Emit({{V("kind"),V("multiscreen-window-closed")},{V("slot"),EncodableValue(slot)},
                      {V("epoch"),EncodableValue(static_cast<int64_t>(epoch))}}); },
        [weak](const EncodableMap& event) { if (const auto self = weak.lock()) self->Emit(event); },
        [weak](int slot, HWND window, const RECT& picture) {
          if (const auto self = weak.lock()) self->Host(slot, window, picture);
        }, command);
      writer_->Line({{V("kind"), V("request-keyframe")}});
    } else {
      multiscreen_windows_->Close();
    }
    return;
  }
  if (kind == "window-resize-local") {
    window_viewer_->ResizeFromCtl(
        static_cast<int>(json::Num(command, "slot")),
        static_cast<int>(json::Num(command, "width")),
        static_cast<int>(json::Num(command, "height")));
    return;
  }
  if (kind == "window-focus-main") {
    if (window_viewer_) window_viewer_->FocusMainWindow();
    return;
  }
  if (kind == "cursor-stream") {
    local_cursor_stream_ = json::Bool(command, "enabled");
    if (!local_cursor_stream_) {
      if (multiscreen_windows_ && multiscreen_windows_->session.active_cursor) {
        multiscreen_windows_->session.active_cursor->store(nullptr);
      }
      if (window_viewer_ && window_viewer_->session.active_cursor) {
        window_viewer_->session.active_cursor->store(nullptr);
      }
    }
    writer_->Line(command);
    return;
  }
  if (kind != "multiscreen-set" && kind != "quality-set" && kind != "video-format-set" && kind != "video-codec-set" && kind != "display-mode-set" && kind != "session-set" &&
      kind != "display-set" && kind != "display-add" && kind != "display-remove" && kind != "display-config" &&
      kind != "display-primary" &&
      kind != "display-confirm" && kind != "display-retry" && kind != "unlock-request" &&
      kind != "cursor-stream" &&
      kind != "window-list-request" && kind != "window-open" && kind != "window-close" &&
      kind != "window-resize" && kind != "window-focus" && kind != "window-keyframe" &&
      kind != "window-main-pause") {
    return;
  }
  // Windows' decoder stops at 4K: "original" becomes the 4K box.
  const bool portrait = json::Num(command, "limitHeight") > json::Num(command, "limitWidth");
  if (kind == "video-format-set" && json::Num(command, portrait ? "limitHeight" : "limitWidth") > 3840) {
    command[V("limitWidth")] = EncodableValue(portrait ? 2400 : 3840);
    command[V("limitHeight")] = EncodableValue(portrait ? 3840 : 2400);
  }
  writer_->Line(command);
}

void ViewerSession::SetMicrophone(bool enabled, const std::string& input_uid, bool install_driver) {
  if (closed_) return;
  if (!enabled) {
    StopMicrophone();
    return;
  }
  if (mic_epoch_ != 0) {
    if (mic_input_uid_ == input_uid) return;
    StopMicrophone("", false);
  }
  if (!mic_available_) {
    Emit({{V("kind"), V("microphone-state")}, {V("error"), V("microphone-link-unavailable")}});
    return;
  }
  const uint32_t epoch = ++mic_sequence_;
  mic_epoch_ = epoch;
  mic_input_uid_ = input_uid;
  WaitForMicrophone(epoch, 5000, "microphone-link-unavailable");
  writer_->Line({{V("kind"), V("microphone-start")},
                 {V("epoch"), EncodableValue(static_cast<int64_t>(epoch))},
                 {V("installDriver"), EncodableValue(install_driver)}});
}

void ViewerSession::WaitForMicrophone(uint32_t epoch, UINT timeout_ms, std::string error) {
  CancelMicrophoneTimer();
  const UINT_PTR timer = ::SetTimer(nullptr, 0, timeout_ms, MicrophoneTimerCallback);
  if (!timer) return;
  mic_timer_ = timer;
  std::weak_ptr<ViewerSession> weak = shared_from_this();
  mic_timers[timer] = [weak, epoch, error = std::move(error)](UINT_PTR fired) {
    if (const auto self = weak.lock();
        self && !self->closed_ && self->mic_epoch_ == epoch && self->mic_timer_ == fired) {
      self->mic_timer_ = 0;
      self->StopMicrophone(error);
    }
  };
}

void ViewerSession::CancelMicrophoneTimer() {
  if (!mic_timer_) return;
  ::KillTimer(nullptr, mic_timer_);
  mic_timers.erase(mic_timer_);
  mic_timer_ = 0;
}

void ViewerSession::StartMicrophoneCapture(uint32_t epoch) {
  std::weak_ptr<ViewerSession> weak = shared_from_this();
  auto inflight = mic_inflight_;
  microphone_ = std::make_unique<MicrophoneCapture>(
      mic_input_uid_,
      [weak, inflight, epoch](const uint8_t* data, size_t size) {
        if (!data || size == 0 || size > kMicrophoneMaxOpusBytes) return;
        if (inflight->fetch_add(1) >= kMicrophoneMaxInflight) {
          inflight->fetch_sub(1);
          return;
        }
        const auto captured = std::chrono::steady_clock::now();
        std::string encoded = Base64Encode(data, size);
        OnMain([weak, inflight, epoch, captured, encoded = std::move(encoded)] {
          inflight->fetch_sub(1);
          const auto self = weak.lock();
          if (!self || self->closed_ || self->mic_epoch_ != epoch || !self->writer_) return;
          if (std::chrono::steady_clock::now() - captured >= std::chrono::milliseconds(kMicrophoneMaxAgeMs)) return;
          self->writer_->Line({{V("kind"), V("microphone-packet")},
                               {V("epoch"), EncodableValue(static_cast<int64_t>(epoch))},
                               {V("packet"), EncodableValue(encoded)}});
        });
      },
      [weak, epoch](MicrophoneCapture::Error err) {
        OnMain([weak, epoch, err] {
          const auto self = weak.lock();
          if (!self || self->closed_ || self->mic_epoch_ != epoch) return;
          if (err == MicrophoneCapture::Error::kNone) {
            self->Emit({{V("kind"), V("microphone-state")}, {V("enabled"), EncodableValue(true)}});
          } else {
            self->StopMicrophone(MicrophoneCapture::ErrorCode(err));
          }
        });
      },
      [weak, epoch](MicrophoneCapture::Error err) {
        OnMain([weak, epoch, err] {
          const auto self = weak.lock();
          if (!self || self->closed_ || self->mic_epoch_ != epoch) return;
          self->StopMicrophone(MicrophoneCapture::ErrorCode(err));
        });
      });
}

void ViewerSession::StopMicrophone(const std::string& error, bool notify) {
  const uint32_t epoch = mic_epoch_;
  mic_epoch_ = 0;
  CancelMicrophoneTimer();
  microphone_.reset();
  if (epoch != 0 && writer_) {
    writer_->Line({{V("kind"), V("microphone-stop")},
                   {V("epoch"), EncodableValue(static_cast<int64_t>(epoch))}});
  }
  if (notify && (epoch != 0 || !error.empty())) {
    EncodableMap event{{V("kind"), V("microphone-state")}, {V("enabled"), EncodableValue(false)}};
    if (!error.empty()) event[V("error")] = EncodableValue(error);
    Emit(std::move(event));
  }
}

void ViewerSession::ReceiveEvent(EncodableMap event) {
  if (closed_) return;
  const std::string kind = json::Str(event, "kind");
  if (kind == "color-track") {
    hdr_ = json::Str(event, "codec") == "h265-hdr";
  } else if (kind == "accepted") {
    can_control_ = json::Str(event, "mode") == "control";
    if (window_viewer_) window_viewer_->SetCanControl(can_control_);
  } else if (kind == "cursor-state") {
    HCURSOR next_cursor = nullptr;
    if (local_cursor_stream_) {
      if (const auto* cursor = json::Map(event, "cursor");
          cursor && json::Bool(*cursor, "available")) {
        const auto png = json::Str(*cursor, "png");
        if (!png.empty()) {
          const double lw = json::Num(*cursor, "logicalWidth", 0);
          const double lh = json::Num(*cursor, "logicalHeight", 0);
          const double hx = json::Num(*cursor, "hotX", 0);
          const double hy = json::Num(*cursor, "hotY", 0);
          const UINT dpi = window_ ? ::GetDpiForWindow(window_) : ::GetDpiForSystem();
          next_cursor = detached_cursors_.GetOrCreateBase64(png, lw, lh, hx, hy, dpi);
        }
      }
    }
    if (multiscreen_windows_ && multiscreen_windows_->session.active_cursor) {
      multiscreen_windows_->session.active_cursor->store(next_cursor);
    }
    if (window_viewer_ && window_viewer_->session.active_cursor) {
      window_viewer_->session.active_cursor->store(next_cursor);
    }
  } else if (kind == "window-state") {
    if (window_viewer_) window_viewer_->ConfigureState(event);
  } else if (kind == "multiscreen-state") {
    const auto* state = json::Map(event, "multiscreen");
    const auto epoch = state ? json::Num(*state, "epoch") : 0;
    if (epoch != json::Num(multiscreen_state_, "epoch") &&
        (!state || !multiscreen_windows_->UpdateLayout(*state))) {
      multiscreen_windows_->Close();
    }
    multiscreen_state_ = state ? *state : EncodableMap{};
  } else if (kind == "microphone-available") {
    mic_available_ = true;
  } else if (kind == "microphone-unavailable") {
    mic_available_ = false;
    StopMicrophone();
  } else if (kind == "state" && json::Str(event, "state") == "recovering") {
    StopMicrophone();
  } else if (kind == "microphone-setup" || kind == "microphone-ready" || kind == "microphone-error") {
    const uint32_t epoch = ReadEpoch(event);
    if (epoch == 0 || epoch != mic_epoch_) return;
    if (kind == "microphone-setup") {
      if (!mic_timer_) return;
      WaitForMicrophone(epoch, 125000, "virtual-device-install-cancelled");
      Emit({{V("kind"), V("microphone-setup")}});
    } else if (kind == "microphone-ready") {
      if (!mic_timer_) return;
      CancelMicrophoneTimer();
      StartMicrophoneCapture(epoch);
    } else {
      const std::string err = json::Str(event, "error");
      StopMicrophone(err.empty() ? "microphone-link-unavailable" : err);
    }
    return;
  }
  Emit(std::move(event));
}

void ViewerSession::Screenshot(std::function<void(std::vector<uint8_t>, int, int)> done) {
  if (closed_ || hdr_) {  // HDR does not fit in the PNG.
    done({}, 0, 0);
    return;
  }
  auto texture = texture_;
  std::thread([texture = std::move(texture), output = output_, done = std::move(done)]() mutable {
    if (output) output->RefreshTexture();
    std::vector<uint8_t> png;
    int w = 0, h = 0;
    texture->SnapshotPng(&png, &w, &h);
    OnMain([done = std::move(done), png = std::move(png), w, h]() mutable { done(std::move(png), w, h); });
  }).detach();
}

void ViewerSession::WindowScreenshot(int slot, std::function<void(std::vector<uint8_t>, int, int)> done) {
  if (closed_ || !window_viewer_) {
    done({}, 0, 0);
    return;
  }
  auto viewer = window_viewer_;
  std::thread([viewer = std::move(viewer), slot, done = std::move(done)]() mutable {
    std::vector<uint8_t> png;
    int w = 0, h = 0;
    viewer->SnapshotPng(slot, &png, &w, &h);
    OnMain([done = std::move(done), png = std::move(png), w, h]() mutable { done(std::move(png), w, h); });
  }).detach();
}

flutter::EncodableList ViewerSession::WindowFrames() {
  return window_viewer_ ? window_viewer_->WindowFrames() : flutter::EncodableList{};
}

void ViewerSession::Stop() {
  if (closed_) return;
  StopMicrophone();
  closed_ = true;
  screens_->registrations.Close();
  multiscreen_windows_->Close();
  if (window_viewer_) window_viewer_->CloseAll();
  if (surface_) surface_->Close();
  VideoTexture::Dispose(texture_);
  writer_->Line({{V("kind"), V("input")}, {V("input"), EncodableValue(EncodableMap{{V("kind"), V("release")}})}});
  writer_->Line({{V("kind"), V("stop")}});
  writer_->Close();
  TerminateLater(process_.process, 2000);
  if (waiting_for_release_) Finish();
}

void ViewerSession::ReadLoop(std::weak_ptr<ViewerSession> weak, std::shared_ptr<VideoTexture> texture,
                             std::shared_ptr<PictureOutput> pictures, HANDLE output,
                             std::shared_ptr<std::atomic<bool>> muted,
                             std::shared_ptr<Screens> screens,
                             std::shared_ptr<WindowRemoteViewer> window_viewer) {
  const bool com_ok = SUCCEEDED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED));
  {
    auto resized = [weak](int w, int h) {
      OnMain([weak, w, h] {
        if (auto self = weak.lock()) {
          self->Emit({{V("kind"), V("video-size")}, {V("width"), EncodableValue(w)}, {V("height"), EncodableValue(h)}});
        }
      });
    };
    bool displayed_picture = false;
    uint32_t picture_serial = 0;  // Of the last one given to [pictures].
    std::unique_ptr<VideoDecoder> made;
    const auto submit = [&](DecodedPicture&& picture) {
      displayed_picture = true;
      picture_serial = pictures->Submit(std::move(picture));
    };
    if (pictures) {
      made = std::make_unique<VideoDecoder>(texture->surfaces(), submit);
    } else {
      made = std::make_unique<VideoDecoder>([texture](int w, int h) { return texture->Take(w, h); },
                                            [texture, resized, &displayed_picture](std::shared_ptr<RgbaFrame> frame,
                                                                                  std::optional<FrameLatencyAnchor> timing) {
                                              displayed_picture = true;
                                              const int w = frame->width, h = frame->height;
                                              if (texture->Publish(std::move(frame), timing)) resized(w, h);
                                            });
    }
    VideoDecoder& decoder = *made;
    double receive_total = 0;
    int receive_count = 0;
    auto received = [&](double ms) { receive_total += ms; ++receive_count; };
    decoder.SetReceiveInterval(received);
    // What decodes, for the stats panel (again when the codec is known).
    std::string decoder_name;
    auto report_decoder = [&] {
      const std::string name = std::string(decoder.av1() ? "AV1 \xC2\xB7 " : decoder.hevc() ? "H.265 \xC2\xB7 " : "H.264 \xC2\xB7 ") +
                               (texture->surfaces() ? (decoder.hardware() ? "D3D11 (GPU)" : "CPU \xE2\x86\x92 GPU") : "CPU");
      if (name == decoder_name) return;
      decoder_name = name;
      OnMain([weak, name] {
        if (auto self = weak.lock()) self->Emit({{V("kind"), V("decoder")}, {V("decoder"), EncodableValue(name)}});
      });
    };
    std::vector<uint8_t> body;
    std::unique_ptr<VideoDecoder> color_decoder;
    std::string color_codec;
    uint8_t header[5];
    bool decoding = true;
    // The remote's system sound, from its first packet on.
    std::unique_ptr<RemoteAudioPlayer> player;
    std::array<std::unique_ptr<VideoDecoder>, 3> decoders;
    uint32_t multi_epoch = 0;
    std::array<std::string, 3> auxiliary_ids;
    int last_multiscreen_picture = 0;
    // Per-frame decode time, reported once a second with the display wait.
    double decode_total = 0;
    int decode_count = 0;
    auto stats_at = std::chrono::steady_clock::now();
    while (ReadExactly(output, header, 5)) {
      const size_t size = (size_t{header[1]} << 24) | (size_t{header[2]} << 16) | (size_t{header[3]} << 8) | header[4];
      const size_t limit = header[0] == channel_internal::kClipboardRich ? remote_clipboard::kFrameLimit
                         : header[0] == channel_internal::kWindowControl ? channel_internal::kWindowControlMax
                         : kMaxFrame;
      if (size == 0 || size > limit) break;
      body.resize(size);
      if (!ReadExactly(output, body.data(), size)) break;
      if (header[0] == kVideo || header[0] == channel_internal::kVideoAV1 ||
          header[0] == channel_internal::kVideoTimed || header[0] == channel_internal::kVideoAV1Timed) {
        const bool timed = header[0] == channel_internal::kVideoTimed || header[0] == channel_internal::kVideoAV1Timed;
        if (timed && size <= 8) continue;
        uint64_t receive_start = 0;
        if (timed) for (size_t i = 0; i < 8; ++i) receive_start = (receive_start << 8) | body[i];
        const uint8_t* video = body.data() + (timed ? 8 : 0);
        const size_t video_size = size - (timed ? 8 : 0);
        const bool av1 = header[0] == channel_internal::kVideoAV1 || header[0] == channel_internal::kVideoAV1Timed;
        const auto started = std::chrono::steady_clock::now();
        displayed_picture = false;
        const bool decoded = !decoding || (color_decoder ? color_decoder->Decode(video, video_size, false, receive_start) :
                            decoder.Decode(video, video_size, av1, receive_start));
        const auto finished = std::chrono::steady_clock::now();
        if (decoding && decoded && !color_decoder) report_decoder();
        decode_total += std::chrono::duration<double, std::milli>(finished - started).count();
        ++decode_count;
        if (finished - stats_at >= std::chrono::seconds(1)) {
          const double seconds = std::chrono::duration<double>(finished - stats_at).count();
          stats_at = finished;
          EncodableMap stats{{V("kind"), V("local-frame-stats")},
                             {V("decodeMs"), EncodableValue(decode_total / (std::max)(decode_count, 1))}};
          if (receive_count > 0) stats[V("receiveIntervalMs")] = EncodableValue(receive_total / receive_count);
          receive_total = 0;
          receive_count = 0;
          const auto display = texture->TakeDisplayStats();
          if (display.average_ms > 0) stats[V("displayMs")] = EncodableValue(display.average_ms);
          stats[V("outputFps")] = EncodableValue(display.count / seconds);
          stats[V("outputGapsOver50Ms")] = EncodableValue(display.gaps50);
          stats[V("outputGapsOver100Ms")] = EncodableValue(display.gaps);
          if (display.max_gap_ms > 0) stats[V("largestOutputGapMs")] = EncodableValue(display.max_gap_ms);
          if (const auto latency = texture->TakeFrameLatencyAverage()) {
            stats[V("frameLatencyMs")] = EncodableValue(latency->ms);
            stats[V("frameLatencyErrorMs")] = EncodableValue(latency->error_ms);
            stats[V("frameLatencySource")] = EncodableValue(latency->source);
          }
          decode_total = 0;
          decode_count = 0;
          OnMain([weak, stats] {
            if (auto self = weak.lock()) self->Emit(stats);
          });
        }
        if (decoding && !decoded) {
          decoding = false;
          OnMain([weak, codec = color_codec] {
            if (auto self = weak.lock()) {
              if (!codec.empty()) {
                self->writer_->Line({{V("kind"), V("video-color-lost")}, {V("codec"), EncodableValue(codec)}});
              } else {
                self->Emit({{V("kind"), V("error")}, {V("error"), V("Video decoder failed")}});
              }
            }
          });
        }
      } else if (header[0] == channel_internal::kVideoMultiScreen && size > 5) {
        const int slot = body[0];
        const uint32_t epoch = (uint32_t{body[1]} << 24) | (uint32_t{body[2]} << 16) |
                               (uint32_t{body[3]} << 8) | body[4];
        last_multiscreen_picture = 0;
        if (!epoch || epoch != multi_epoch || slot < 1 || slot > 3) continue;
        auto& auxiliary_decoder = decoders[slot-1];
        if (!auxiliary_decoder) {
          const auto screen = screens->Get(slot);
          if (!screen) continue;
          if (screen->output) {
            auxiliary_decoder = std::make_unique<VideoDecoder>(screen->texture->surfaces(),
              [pictures = screen->output, slot, &last_multiscreen_picture](DecodedPicture&& picture) {
                last_multiscreen_picture = slot;
                pictures->Submit(std::move(picture));
              });
          } else {
            auxiliary_decoder = std::make_unique<VideoDecoder>(
              [texture = screen->texture](int w, int h) { return texture->Take(w, h); },
              [texture = screen->texture, slot, &last_multiscreen_picture](std::shared_ptr<RgbaFrame> frame,
                                                                                   std::optional<FrameLatencyAnchor>) {
                last_multiscreen_picture = slot;
                texture->Publish(std::move(frame));
              });
          }
        }
        if (!auxiliary_decoder->Decode(body.data()+5, size-5)) {
          auxiliary_decoder.reset();
          ScreenFailed(weak);
        }
      } else if (header[0] == channel_internal::kVideoWindow && size > 5) {
        if (window_viewer) {
          window_viewer->ReplayPendingIfReady();
          window_viewer->Decode(body.data(), size);
        }
      } else if (header[0] == kCommand || header[0] == channel_internal::kClipboardRich ||
                 header[0] == channel_internal::kWindowControl) {
        auto value = json::Parse(std::string_view(reinterpret_cast<const char*>(body.data()), size));
        if (!value) continue;
        auto* event = std::get_if<EncodableMap>(&*value);
        if (!event || json::Str(*event, "kind").empty()) continue;
        if (json::Str(*event, "kind") == "display-multiscreen-frame") {
          if (last_multiscreen_picture == 0 || json::Num(*event, "slot") != last_multiscreen_picture) continue;
          last_multiscreen_picture = 0;
        }
        if (json::Str(*event, "kind") == "multiscreen-state") {
          const auto* state = json::Map(*event, "multiscreen");
          const auto epoch = state ? static_cast<uint32_t>(json::Num(*state, "epoch")) : 0;
          if (epoch != multi_epoch) {
            multi_epoch = epoch;
            const auto* tiles_field = state ? json::Field(*state, "tiles") : nullptr;
            const auto* tiles = epoch && tiles_field ? std::get_if<flutter::EncodableList>(tiles_field) : nullptr;
            for (size_t i = 0; i < decoders.size(); ++i) {
              const auto* tile = tiles && i+1 < tiles->size() ? std::get_if<EncodableMap>(&(*tiles)[i+1]) : nullptr;
              const auto id = tile ? json::Str(*tile, "id") : std::string{};
              decoders[i].reset();
              // Keep the last picture for the same screen until its new decoder produces one.
              if (id == auxiliary_ids[i]) {
                // A picture still waiting has the old size.
                const auto screen = screens->Get(static_cast<int>(i) + 1);
                if (screen && screen->output) screen->output->StartTrack({}, {});
                continue;
              }
              auxiliary_ids[i] = id;
              std::shared_ptr<Screen> screen;
              if (!id.empty()) if (auto self = weak.lock()) screen = self->OpenScreen(static_cast<int>(i) + 1);
              Retire(screens->Put(static_cast<int>(i) + 1, std::move(screen)));
            }
          }
          EncodableMap ids;
          for (int slot = 1; slot <= static_cast<int>(decoders.size()); ++slot)
            if (const auto screen = screens->Get(slot))
              ids[EncodableValue(std::to_string(slot))] = EncodableValue(screen->texture->id());
          (*event)[V("textures")] = EncodableValue(std::move(ids));
        }
        const bool changed_track = json::Str(*event, "kind") == "color-track";
        if (changed_track) {
          displayed_picture = false;
          const auto codec = json::Str(*event, "codec");
          const auto mode = codec == "h265-444" ? 1 : codec == "h265-hdr" ? 2 : 0;
          color_codec = mode ? codec : std::string{};
          color_decoder.reset();
          decoder_name.clear();
          decoding = true;
          if (pictures) {
            if (!mode) {
              pictures->StartTrack({}, {});
            } else {
              StartColorTrack(weak, *pictures, codec, json::Str(*event, "id"));
              color_decoder = std::make_unique<VideoDecoder>(texture->surfaces(), submit, static_cast<uint8_t>(mode));
              color_decoder->SetReceiveInterval(received);
            }
          }
        }
        if (json::Str(*event, "kind") == "display-frame") {
          if (!displayed_picture) continue;
          if (pictures) {
            pictures->WhenShown(picture_serial, [weak, event = *event] {
              OnMain([weak, event] {
                if (auto self = weak.lock()) self->Emit(event);
              });
            });
            continue;
          }
        }
        if (json::Str(*event, "kind") == "accepted") {
          RemoteLog((std::string("viewer accepted, audio ") + (json::Bool(*event, "audio") ? "on" : "off")).c_str());
        }
        OnMain([weak, event = *event] {
          if (auto self = weak.lock()) self->ReceiveEvent(event);
        });
      } else if (header[0] == kAudio) {
        if (!player) {
          RemoteLog("viewer audio: first packet");
          player = std::make_unique<RemoteAudioPlayer>();
        }
        player->SetMuted(*muted);
        player->Decode(body.data(), size);
      }
    }
    // The decoders go first, then what they fed.
    if (window_viewer) window_viewer->ReleaseDecoders();
  }
  if (pictures) pictures->Stop();
  pictures.reset();
  {
    std::array<std::shared_ptr<Screen>, 3> last;
    {
      std::lock_guard<std::mutex> lock(screens->mutex);
      screens->closed = true;
      last.swap(screens->list);
    }
    for (auto& screen : last) Retire(std::move(screen));
  }
  ::CloseHandle(output);
  if (com_ok) ::CoUninitialize();
  OnMain([weak] {
    if (auto self = weak.lock()) self->Finish();
  });
}

void ViewerSession::Emit(EncodableMap event) {
  if (closed_ && json::Str(event, "kind") != "ended") return;
  if (json::Str(event, "kind") == "error") {
    const auto code = json::Str(event, "errorCode");
    retain_picture_ = code == "session_rejoin" || code == "network_unavailable";
  }
  sink_(std::move(event));
}

void ViewerSession::Finish() {
  // Preserve the registered texture through EOF until Flutter calls Stop.
  if (retain_picture_ && !closed_) {
    retain_picture_ = false;
    StopMicrophone();
    waiting_for_release_ = true;
    std::thread([weak = weak_from_this()] {
      std::this_thread::sleep_for(std::chrono::seconds(65));
      OnMain([weak] { if (auto self = weak.lock()) self->Finish(); });
    }).detach();
    return;
  }
  waiting_for_release_ = false;
  Stop();
  if (ended_) return;
  ended_ = true;
  sink_({{V("kind"), V("ended")}});
}

}  // namespace openremote_native
