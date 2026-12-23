// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_window_capture.h"

#include <d3d11.h>
#include <d3dcompiler.h>
#include <dwmapi.h>
#include <psapi.h>
#include <shellapi.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <map>
#include <set>
#include <string>
#include <string_view>
#include <vector>

#include "remote_channel_internal.h"
#include "remote_json.h"
#include "remote_media.h"
#include "remote_media_internal.h"
#include "remote_wgc.h"

namespace openremote_native {

using channel_internal::Utf8;
using channel_internal::V;
using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;
using media_internal::Foundation;
using media_internal::GpuNv12;
using media_internal::ParallelRows;
using media_internal::VideoEncoder;
using Microsoft::WRL::ComPtr;

namespace {

std::string Base64Encode(const uint8_t* data, size_t len) {
  static constexpr char kTable[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  out.reserve(((len + 2) / 3) * 4);
  for (size_t i = 0; i < len; i += 3) {
    const uint32_t a = data[i];
    const uint32_t b = (i + 1 < len) ? data[i + 1] : 0;
    const uint32_t c = (i + 2 < len) ? data[i + 2] : 0;
    const uint32_t triple = (a << 16) | (b << 8) | c;
    out.push_back(kTable[(triple >> 18) & 0x3F]);
    out.push_back(kTable[(triple >> 12) & 0x3F]);
    out.push_back((i + 1 < len) ? kTable[(triple >> 6) & 0x3F] : '=');
    out.push_back((i + 2 < len) ? kTable[triple & 0x3F] : '=');
  }
  return out;
}

bool IsWindowCloaked(HWND hwnd) {
  DWORD cloaked = 0;
  return SUCCEEDED(::DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) && cloaked != 0;
}

bool VisibleBounds(HWND hwnd, RECT* out) {
  if (!hwnd || !::IsWindow(hwnd)) return false;
  if (SUCCEEDED(::DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, out, sizeof(RECT))) &&
      out->right > out->left && out->bottom > out->top) {
    return true;
  }
  return ::GetWindowRect(hwnd, out) != FALSE && out->right > out->left && out->bottom > out->top;
}

double DpiScale(HWND hwnd) {
  const UINT dpi = ::GetDpiForWindow(hwnd);
  return dpi >= 96 ? static_cast<double>(dpi) / 96.0 : 1.0;
}

std::wstring WindowClassName(HWND hwnd) {
  wchar_t cls[128] = {};
  const int n = ::GetClassNameW(hwnd, cls, 128);
  return n > 0 ? std::wstring(cls, static_cast<size_t>(n)) : std::wstring();
}

std::wstring WindowTitleText(HWND hwnd) {
  const int len = ::GetWindowTextLengthW(hwnd);
  if (len <= 0 || len > 512) return {};
  std::wstring text(static_cast<size_t>(len + 1), L'\0');
  const int got = ::GetWindowTextW(hwnd, text.data(), len + 1);
  if (got <= 0) return {};
  text.resize(static_cast<size_t>(got));
  return text;
}

DWORD EffectiveWindowPid(HWND hwnd) {
  DWORD pid = 0;
  ::GetWindowThreadProcessId(hwnd, &pid);
  if (WindowClassName(hwnd) == L"ApplicationFrameWindow") {
    HWND core = ::FindWindowExW(hwnd, nullptr, L"Windows.UI.Core.CoreWindow", nullptr);
    if (core) {
      DWORD core_pid = 0;
      ::GetWindowThreadProcessId(core, &core_pid);
      if (core_pid != 0) return core_pid;
    }
  }
  return pid;
}

std::wstring ProcessExePath(DWORD pid) {
  HANDLE proc = ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!proc) return {};
  wchar_t path[MAX_PATH * 2] = {};
  DWORD size = static_cast<DWORD>(std::size(path));
  std::wstring result;
  if (::QueryFullProcessImageNameW(proc, 0, path, &size) && size > 0) {
    result.assign(path, size);
  }
  ::CloseHandle(proc);
  return result;
}

std::string FileDescriptionOrStem(const std::wstring& exe_path) {
  if (exe_path.empty()) return {};
  DWORD dummy = 0;
  const DWORD ver_size = ::GetFileVersionInfoSizeW(exe_path.c_str(), &dummy);
  if (ver_size > 0 && ver_size < 1024 * 1024) {
    std::vector<BYTE> data(ver_size);
    if (::GetFileVersionInfoW(exe_path.c_str(), 0, ver_size, data.data())) {
      struct LangCodePage {
        WORD language;
        WORD code_page;
      };
      LangCodePage* trans = nullptr;
      UINT trans_len = 0;
      if (::VerQueryValueW(data.data(), L"\\VarFileInfo\\Translation", reinterpret_cast<void**>(&trans), &trans_len) &&
          trans && trans_len >= sizeof(LangCodePage)) {
        wchar_t subblock[128] = {};
        std::swprintf(subblock, std::size(subblock), L"\\StringFileInfo\\%04x%04x\\FileDescription",
                      trans[0].language, trans[0].code_page);
        wchar_t* desc = nullptr;
        UINT desc_len = 0;
        if (::VerQueryValueW(data.data(), subblock, reinterpret_cast<void**>(&desc), &desc_len) && desc && desc_len > 1) {
          std::string utf8 = Utf8(desc);
          while (!utf8.empty() && (utf8.back() == ' ' || utf8.back() == '\t')) utf8.pop_back();
          if (!utf8.empty()) return utf8;
        }
      }
    }
  }
  const size_t slash = exe_path.find_last_of(L"\\/");
  std::wstring file = slash == std::wstring::npos ? exe_path : exe_path.substr(slash + 1);
  const size_t dot = file.find_last_of(L'.');
  if (dot != std::wstring::npos) file.resize(dot);
  return Utf8(file);
}

std::string EncodeBgraPngBase64(const uint8_t* bgra, int width, int height) {
  ComPtr<IWICImagingFactory> factory;
  ComPtr<IStream> stream;
  ComPtr<IWICBitmapEncoder> encoder;
  ComPtr<IWICBitmapFrameEncode> frame_encode;
  WICPixelFormatGUID format = GUID_WICPixelFormat32bppBGRA;
  if (FAILED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory))) ||
      FAILED(::CreateStreamOnHGlobal(nullptr, TRUE, &stream)) ||
      FAILED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder)) ||
      FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) ||
      FAILED(encoder->CreateNewFrame(&frame_encode, nullptr)) ||
      FAILED(frame_encode->Initialize(nullptr)) ||
      FAILED(frame_encode->SetSize(static_cast<UINT>(width), static_cast<UINT>(height))) ||
      FAILED(frame_encode->SetPixelFormat(&format))) {
    return {};
  }
  const UINT stride = static_cast<UINT>(width) * 4;
  if (FAILED(frame_encode->WritePixels(static_cast<UINT>(height), stride, stride * static_cast<UINT>(height),
                                       const_cast<BYTE*>(bgra))) ||
      FAILED(frame_encode->Commit()) || FAILED(encoder->Commit())) {
    return {};
  }
  STATSTG stat{};
  HGLOBAL hmem = nullptr;
  if (FAILED(stream->Stat(&stat, STATFLAG_NONAME)) || stat.cbSize.QuadPart <= 0 || stat.cbSize.QuadPart > 8192 ||
      FAILED(::GetHGlobalFromStream(stream.Get(), &hmem)) || !hmem) {
    return {};
  }
  std::string b64;
  if (const void* ptr = ::GlobalLock(hmem)) {
    b64 = Base64Encode(static_cast<const uint8_t*>(ptr), static_cast<size_t>(stat.cbSize.QuadPart));
    ::GlobalUnlock(hmem);
  }
  return b64;
}

std::string RenderIconAtSize(HICON icon, int size) {
  BITMAPINFO bmi{};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = size;
  bmi.bmiHeader.biHeight = -size;
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;
  void* bits = nullptr;
  HDC mem_dc = ::CreateCompatibleDC(nullptr);
  HBITMAP bmp = mem_dc ? ::CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0) : nullptr;
  std::string result;
  if (mem_dc && bmp && bits) {
    std::memset(bits, 0, static_cast<size_t>(size) * size * 4);
    HGDIOBJ old = ::SelectObject(mem_dc, bmp);
    if (::DrawIconEx(mem_dc, 0, 0, icon, size, size, 0, nullptr, DI_NORMAL)) {
      ::GdiFlush();
      result = EncodeBgraPngBase64(static_cast<const uint8_t*>(bits), size, size);
    }
    ::SelectObject(mem_dc, old);
  }
  if (bmp) ::DeleteObject(bmp);
  if (mem_dc) ::DeleteDC(mem_dc);
  return result;
}

std::string ExtractIconBase64(HWND hwnd, const std::wstring& exe_path) {
  HICON icon = nullptr;
  bool owned = false;
  DWORD_PTR res = 0;
  if (::SendMessageTimeoutW(hwnd, WM_GETICON, ICON_BIG, 0, SMTO_ABORTIFHUNG, 60, &res) && res) {
    icon = reinterpret_cast<HICON>(res);
  } else if (::SendMessageTimeoutW(hwnd, WM_GETICON, ICON_SMALL2, 0, SMTO_ABORTIFHUNG, 60, &res) && res) {
    icon = reinterpret_cast<HICON>(res);
  }
  if (!icon) icon = reinterpret_cast<HICON>(::GetClassLongPtrW(hwnd, GCLP_HICON));
  if (!icon) icon = reinterpret_cast<HICON>(::GetClassLongPtrW(hwnd, GCLP_HICONSM));
  if (!icon && !exe_path.empty()) {
    HICON large_icon = nullptr;
    if (::ExtractIconExW(exe_path.c_str(), 0, &large_icon, nullptr, 1) > 0 && large_icon) {
      icon = large_icon;
      owned = true;
    }
  }
  if (!icon && !exe_path.empty()) {
    SHFILEINFOW sfi{};
    if (::SHGetFileInfoW(exe_path.c_str(), 0, &sfi, sizeof(sfi), SHGFI_ICON | SHGFI_LARGEICON) && sfi.hIcon) {
      icon = sfi.hIcon;
      owned = true;
    }
  }
  if (!icon) return {};

  std::string result = RenderIconAtSize(icon, 32);
  if (result.empty()) result = RenderIconAtSize(icon, 24);
  if (owned) ::DestroyIcon(icon);
  return result;
}

std::string CachedWindowIcon(const std::string& key, HWND hwnd, const std::wstring& exe_path) {
  static std::mutex cache_mu;
  static std::map<std::string, std::string> cache;
  static std::vector<std::string> order;
  {
    std::lock_guard<std::mutex> lock(cache_mu);
    if (auto it = cache.find(key); it != cache.end()) return it->second;
  }
  std::string b64 = ExtractIconBase64(hwnd, exe_path);
  if (b64.empty()) return {};
  std::lock_guard<std::mutex> lock(cache_mu);
  cache[key] = b64;
  order.erase(std::remove(order.begin(), order.end(), key), order.end());
  order.push_back(key);
  while (order.size() > 128) {
    cache.erase(order.front());
    order.erase(order.begin());
  }
  return b64;
}

bool IsIgnoredWindowClass(const std::wstring& cls) {
  static const std::set<std::wstring> kIgnored = {
      L"Progman", L"WorkerW", L"Shell_TrayWnd", L"Shell_SecondaryTrayWnd",
      L"DummyDWMListenerWindow", L"EdgeUiInputTopWndClass", L"NativeHWNDHost",
      L"SysShadow", L"SysDragImage", L"IME", L"MSCTFIME UI", L"tooltips_class32",
      L"OpenRemoteMultiScreen", L"OpenRemoteAppWindow",
  };
  return kIgnored.count(cls) > 0;
}

bool IsWindowResponsive(HWND hwnd) {
  // IsHungAppWindow works across UIPI (including elevated Administrator windows),
  // whereas SendMessageTimeoutW(WM_NULL) is blocked by UIPI from medium integrity.
  return hwnd != nullptr && ::IsWindow(hwnd) && !::IsHungAppWindow(hwnd);
}

bool IsInputDesktopSecure() {
  HDESK desk = ::OpenInputDesktop(0, FALSE, 0);
  if (!desk) {
    return ::GetLastError() == ERROR_ACCESS_DENIED;
  }
  wchar_t name[64] = {};
  DWORD needed = 0;
  const bool got = ::GetUserObjectInformationW(desk, UOI_NAME, name, sizeof(name), &needed) != FALSE;
  ::CloseDesktop(desk);
  return got && _wcsicmp(name, L"Default") != 0;
}

bool HasValidPremultipliedAlpha(const uint8_t* bgra, int width, int height) {
  const size_t total = static_cast<size_t>(width) * static_cast<size_t>(height);
  if (total == 0) return false;
  size_t alpha_pixels = 0;
  size_t opaque_rgb_zero_alpha = 0;
  const size_t step = (std::max)(size_t{1}, total / 4096);
  for (size_t i = 0; i < total; i += step) {
    const uint8_t* p = bgra + i * 4;
    const uint8_t a = p[3];
    if (a > 0) {
      ++alpha_pixels;
    } else if ((p[0] | p[1] | p[2]) != 0) {
      ++opaque_rgb_zero_alpha;
    }
  }
  if (alpha_pixels == 0) return false;
  // GDI controls can leave A=0 on drawn RGB pixels; only use alpha blending
  // when drawn pixels carry valid premultiplied alpha (e.g. Win11 XAML popups).
  return opaque_rgb_zero_alpha * 200 <= alpha_pixels;
}

void BlendPopupCpu(const uint8_t* src, int sw, bool has_alpha,
                   int src_x0, int src_y0, uint8_t* dst, int dw, int dst_x0, int dst_y0,
                   int copy_w, int copy_h) {
  if (!has_alpha) {
    const size_t row_bytes = static_cast<size_t>(copy_w) * 4;
    for (int y = 0; y < copy_h; ++y) {
      const uint8_t* sp = src + (static_cast<size_t>(src_y0 + y) * sw + src_x0) * 4;
      uint8_t* dp = dst + (static_cast<size_t>(dst_y0 + y) * dw + dst_x0) * 4;
      std::memcpy(dp, sp, row_bytes);
    }
    return;
  }
  for (int y = 0; y < copy_h; ++y) {
    const uint8_t* sp = src + (static_cast<size_t>(src_y0 + y) * sw + src_x0) * 4;
    uint8_t* dp = dst + (static_cast<size_t>(dst_y0 + y) * dw + dst_x0) * 4;
    for (int x = 0; x < copy_w; ++x) {
      const uint8_t* s = sp + x * 4;
      uint8_t* d = dp + x * 4;
      const uint32_t sa = s[3];
      if (sa == 0) continue;
      if (sa == 255) {
        d[0] = s[0];
        d[1] = s[1];
        d[2] = s[2];
        d[3] = 255;
      } else {
        const uint32_t inv = 255 - sa;
        d[0] = static_cast<uint8_t>((std::min)(255u, static_cast<uint32_t>(s[0]) + (d[0] * inv + 127) / 255));
        d[1] = static_cast<uint8_t>((std::min)(255u, static_cast<uint32_t>(s[1]) + (d[1] * inv + 127) / 255));
        d[2] = static_cast<uint8_t>((std::min)(255u, static_cast<uint32_t>(s[2]) + (d[2] * inv + 127) / 255));
        d[3] = 255;
      }
    }
  }
}

class GpuPopupBlender {
 public:
  bool Init(ID3D11Device* device) {
    if (device == device_.Get() && ready_) return true;
    Reset();
    if (!device) return false;
    static const auto compile_fn = []() -> pD3DCompile {
      HMODULE mod = ::LoadLibraryW(L"d3dcompiler_47.dll");
      return mod ? reinterpret_cast<pD3DCompile>(::GetProcAddress(mod, "D3DCompile")) : nullptr;
    }();
    if (!compile_fn) return false;

    static constexpr char kVs[] =
        "cbuffer P : register(b0) { float4 uvRect; float4 flags; };\n"
        "struct VOut { float4 pos : SV_POSITION; float2 uv : TEXCOORD0; };\n"
        "VOut main(uint id : SV_VertexID) {\n"
        "  float2 p = float2((id & 1u) ? 1.0 : 0.0, (id >> 1u) ? 1.0 : 0.0);\n"
        "  VOut o;\n"
        "  o.pos = float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);\n"
        "  o.uv = uvRect.xy + p * uvRect.zw;\n"
        "  return o;\n"
        "}\n";
    static constexpr char kPs[] =
        "cbuffer P : register(b0) { float4 uvRect; float4 flags; };\n"
        "Texture2D tex : register(t0);\n"
        "SamplerState smp : register(s0);\n"
        "float4 main(float4 pos : SV_POSITION, float2 uv : TEXCOORD0) : SV_TARGET {\n"
        "  float4 c = tex.Sample(smp, uv);\n"
        "  return flags.x > 0.5 ? c : float4(c.rgb, 1.0);\n"
        "}\n";

    ComPtr<ID3DBlob> vs_blob, ps_blob;
    if (FAILED(compile_fn(kVs, sizeof(kVs) - 1, nullptr, nullptr, nullptr, "main", "vs_4_0", 0, 0, &vs_blob, nullptr)) ||
        FAILED(compile_fn(kPs, sizeof(kPs) - 1, nullptr, nullptr, nullptr, "main", "ps_4_0", 0, 0, &ps_blob, nullptr))) {
      return false;
    }
    if (FAILED(device->CreateVertexShader(vs_blob->GetBufferPointer(), vs_blob->GetBufferSize(), nullptr, &vs_)) ||
        FAILED(device->CreatePixelShader(ps_blob->GetBufferPointer(), ps_blob->GetBufferSize(), nullptr, &ps_))) {
      Reset();
      return false;
    }

    D3D11_BLEND_DESC bd{};
    bd.RenderTarget[0].BlendEnable = TRUE;
    bd.RenderTarget[0].SrcBlend = D3D11_BLEND_ONE;
    bd.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
    bd.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
    bd.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
    bd.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
    bd.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    bd.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    if (FAILED(device->CreateBlendState(&bd, &blend_))) {
      Reset();
      return false;
    }

    D3D11_RASTERIZER_DESC rd{};
    rd.FillMode = D3D11_FILL_SOLID;
    rd.CullMode = D3D11_CULL_NONE;
    rd.DepthClipEnable = TRUE;
    if (FAILED(device->CreateRasterizerState(&rd, &raster_))) {
      Reset();
      return false;
    }

    D3D11_SAMPLER_DESC sd{};
    sd.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
    sd.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
    sd.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
    sd.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    if (FAILED(device->CreateSamplerState(&sd, &sampler_))) {
      Reset();
      return false;
    }

    D3D11_BUFFER_DESC cbd{};
    cbd.ByteWidth = 32;
    cbd.Usage = D3D11_USAGE_DYNAMIC;
    cbd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    cbd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    if (FAILED(device->CreateBuffer(&cbd, nullptr, &cb_))) {
      Reset();
      return false;
    }

    device_ = device;
    ready_ = true;
    return true;
  }

  void Reset() {
    ready_ = false;
    popup_srv_.Reset();
    popup_tex_.Reset();
    popup_w_ = 0;
    popup_h_ = 0;
    cb_.Reset();
    sampler_.Reset();
    raster_.Reset();
    blend_.Reset();
    ps_.Reset();
    vs_.Reset();
    device_.Reset();
  }

  bool Blend(ID3D11DeviceContext* ctx, ID3D11RenderTargetView* rtv,
             const uint8_t* bgra, int pw, int ph, bool has_alpha,
             int src_x0, int src_y0, int dst_x0, int dst_y0, int copy_w, int copy_h) {
    if (!ready_ || !ctx || !rtv || pw <= 0 || ph <= 0 || copy_w <= 0 || copy_h <= 0) return false;
    if (!popup_tex_ || popup_w_ != pw || popup_h_ != ph) {
      popup_srv_.Reset();
      popup_tex_.Reset();
      D3D11_TEXTURE2D_DESC td{};
      td.Width = static_cast<UINT>(pw);
      td.Height = static_cast<UINT>(ph);
      td.MipLevels = 1;
      td.ArraySize = 1;
      td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
      td.SampleDesc.Count = 1;
      td.Usage = D3D11_USAGE_DEFAULT;
      td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
      if (FAILED(device_->CreateTexture2D(&td, nullptr, &popup_tex_)) ||
          FAILED(device_->CreateShaderResourceView(popup_tex_.Get(), nullptr, &popup_srv_))) {
        popup_srv_.Reset();
        popup_tex_.Reset();
        return false;
      }
      popup_w_ = pw;
      popup_h_ = ph;
    }

    ctx->UpdateSubresource(popup_tex_.Get(), 0, nullptr, bgra, static_cast<UINT>(pw) * 4, 0);

    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(ctx->Map(cb_.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped))) return false;
    struct alignas(16) Params {
      float uv_x, uv_y, uv_w, uv_h;
      float alpha_flag, p0, p1, p2;
    } params{
        static_cast<float>(src_x0) / static_cast<float>(pw),
        static_cast<float>(src_y0) / static_cast<float>(ph),
        static_cast<float>(copy_w) / static_cast<float>(pw),
        static_cast<float>(copy_h) / static_cast<float>(ph),
        has_alpha ? 1.0f : 0.0f, 0.0f, 0.0f, 0.0f,
    };
    std::memcpy(mapped.pData, &params, sizeof(params));
    ctx->Unmap(cb_.Get(), 0);

    D3D11_VIEWPORT vp{};
    vp.TopLeftX = static_cast<FLOAT>(dst_x0);
    vp.TopLeftY = static_cast<FLOAT>(dst_y0);
    vp.Width = static_cast<FLOAT>(copy_w);
    vp.Height = static_cast<FLOAT>(copy_h);
    vp.MinDepth = 0.0f;
    vp.MaxDepth = 1.0f;

    ID3D11RenderTargetView* rtvs[1] = {rtv};
    ID3D11Buffer* cbs[1] = {cb_.Get()};
    ID3D11ShaderResourceView* srvs[1] = {popup_srv_.Get()};
    ID3D11SamplerState* smps[1] = {sampler_.Get()};
    const float blend_factor[4] = {0, 0, 0, 0};

    ctx->OMSetRenderTargets(1, rtvs, nullptr);
    ctx->OMSetBlendState(blend_.Get(), blend_factor, 0xFFFFFFFFu);
    ctx->RSSetState(raster_.Get());
    ctx->RSSetViewports(1, &vp);
    ctx->IASetInputLayout(nullptr);
    ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    ctx->VSSetShader(vs_.Get(), nullptr, 0);
    ctx->VSSetConstantBuffers(0, 1, cbs);
    ctx->PSSetShader(ps_.Get(), nullptr, 0);
    ctx->PSSetConstantBuffers(0, 1, cbs);
    ctx->PSSetShaderResources(0, 1, srvs);
    ctx->PSSetSamplers(0, 1, smps);
    ctx->Draw(4, 0);

    // Unbind SRV/RTV so D3D11 VideoProcessor can read work_tex cleanly.
    ID3D11ShaderResourceView* null_srv[1] = {nullptr};
    ID3D11RenderTargetView* null_rtv[1] = {nullptr};
    ctx->PSSetShaderResources(0, 1, null_srv);
    ctx->OMSetRenderTargets(1, null_rtv, nullptr);
    return true;
  }

 private:
  ComPtr<ID3D11Device> device_;
  ComPtr<ID3D11VertexShader> vs_;
  ComPtr<ID3D11PixelShader> ps_;
  ComPtr<ID3D11BlendState> blend_;
  ComPtr<ID3D11RasterizerState> raster_;
  ComPtr<ID3D11SamplerState> sampler_;
  ComPtr<ID3D11Buffer> cb_;
  ComPtr<ID3D11Texture2D> popup_tex_;
  ComPtr<ID3D11ShaderResourceView> popup_srv_;
  int popup_w_ = 0, popup_h_ = 0;
  bool ready_ = false;
};

struct PopupCapture {
  HWND hwnd = nullptr;
  RECT bounds{};
  int width = 0;
  int height = 0;
  bool has_alpha = false;
  std::vector<uint8_t> bgra;
};

RECT ComputeCanvasRect(RECT main_vis, const std::vector<PopupCapture>& popups) {
  RECT canvas = main_vis;
  if (popups.empty()) return canvas;
  const LONG vleft = ::GetSystemMetrics(SM_XVIRTUALSCREEN);
  const LONG vtop = ::GetSystemMetrics(SM_YVIRTUALSCREEN);
  const LONG vright = vleft + ::GetSystemMetrics(SM_CXVIRTUALSCREEN);
  const LONG vbottom = vtop + ::GetSystemMetrics(SM_CYVIRTUALSCREEN);
  constexpr LONG kMaxMargin = 640;
  for (const auto& pop : popups) {
    RECT r = pop.bounds;
    r.left = (std::max)(vleft, (std::max)(main_vis.left - kMaxMargin, r.left));
    r.top = (std::max)(vtop, (std::max)(main_vis.top - kMaxMargin, r.top));
    r.right = (std::min)(vright, (std::min)(main_vis.right + kMaxMargin, r.right));
    r.bottom = (std::min)(vbottom, (std::min)(main_vis.bottom + kMaxMargin, r.bottom));
    if (r.right > r.left && r.bottom > r.top) {
      canvas.left = (std::min)(canvas.left, r.left);
      canvas.top = (std::min)(canvas.top, r.top);
      canvas.right = (std::max)(canvas.right, r.right);
      canvas.bottom = (std::max)(canvas.bottom, r.bottom);
    }
  }
  if (canvas.right - canvas.left > 3840 || canvas.bottom - canvas.top > 2160) {
    return main_vis;
  }
  return canvas;
}

bool CaptureWindowBgra(HWND hwnd, RECT bounds, std::vector<uint8_t>* bgra_out, int* w_out, int* h_out, bool allow_screen_fallback) {
  const int w = bounds.right - bounds.left;
  const int h = bounds.bottom - bounds.top;
  if (w <= 0 || h <= 0 || w > 4096 || h > 4096) return false;
  RECT raw{};
  if (!::GetWindowRect(hwnd, &raw)) raw = bounds;
  const int raw_w = raw.right - raw.left;
  const int raw_h = raw.bottom - raw.top;
  if (raw_w <= 0 || raw_h <= 0) return false;

  BITMAPINFO bmi{};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = w;
  bmi.bmiHeader.biHeight = -h;
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;

  void* bits = nullptr;
  HDC dst_dc = ::CreateCompatibleDC(nullptr);
  HBITMAP dst_bmp = dst_dc ? ::CreateDIBSection(dst_dc, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0) : nullptr;
  if (!dst_dc || !dst_bmp || !bits) {
    if (dst_bmp) ::DeleteObject(dst_bmp);
    if (dst_dc) ::DeleteDC(dst_dc);
    return false;
  }
  std::memset(bits, 0, static_cast<size_t>(w) * h * 4);
  HGDIOBJ old_dst = ::SelectObject(dst_dc, dst_bmp);

  bool ok = false;
  if (IsWindowResponsive(hwnd)) {
    // Capture full window into a temporary bitmap, then crop to DWM visible bounds.
    if (raw_w == w && raw_h == h) {
      ok = ::PrintWindow(hwnd, dst_dc, PW_RENDERFULLCONTENT) != FALSE;
    } else {
      HDC src_dc = ::CreateCompatibleDC(nullptr);
      BITMAPINFO src_bmi = bmi;
      src_bmi.bmiHeader.biWidth = raw_w;
      src_bmi.bmiHeader.biHeight = -raw_h;
      void* src_bits = nullptr;
      HBITMAP src_bmp = src_dc ? ::CreateDIBSection(src_dc, &src_bmi, DIB_RGB_COLORS, &src_bits, nullptr, 0) : nullptr;
      if (src_dc && src_bmp && src_bits) {
        HGDIOBJ old_src = ::SelectObject(src_dc, src_bmp);
        if (::PrintWindow(hwnd, src_dc, PW_RENDERFULLCONTENT)) {
          const int off_x = (std::max)(0L, bounds.left - raw.left);
          const int off_y = (std::max)(0L, bounds.top - raw.top);
          ok = ::BitBlt(dst_dc, 0, 0, w, h, src_dc, off_x, off_y, SRCCOPY) != FALSE;
        }
        ::SelectObject(src_dc, old_src);
      }
      if (src_bmp) ::DeleteObject(src_bmp);
      if (src_dc) ::DeleteDC(src_dc);
    }
    ::GdiFlush();
  }

  // Verify PrintWindow produced non-blank content (Win11 XAML popups can return all-zero pixels).
  if (ok && allow_screen_fallback) {
    const auto* px = static_cast<const uint32_t*>(bits);
    const size_t total = static_cast<size_t>(w) * h;
    bool has_pixel = false;
    const size_t step = (std::max)(size_t{1}, total / 256);
    for (size_t i = 0; i < total; i += step) {
      if ((px[i] & 0x00FFFFFFu) != 0) {
        has_pixel = true;
        break;
      }
    }
    if (!has_pixel) ok = false;
  }

  if (!ok && allow_screen_fallback) {
    if (HDC screen_dc = ::GetDC(nullptr)) {
      ok = ::BitBlt(dst_dc, 0, 0, w, h, screen_dc, bounds.left, bounds.top, SRCCOPY | CAPTUREBLT) != FALSE;
      ::ReleaseDC(nullptr, screen_dc);
      ::GdiFlush();
    }
  }

  if (ok) {
    bgra_out->resize(static_cast<size_t>(w) * h * 4);
    std::memcpy(bgra_out->data(), bits, bgra_out->size());
    *w_out = w;
    *h_out = h;
  }

  ::SelectObject(dst_dc, old_dst);
  ::DeleteObject(dst_bmp);
  ::DeleteDC(dst_dc);
  return ok;
}

std::vector<PopupCapture> CaptureAffiliatedPopups(HWND target, DWORD target_pid, RECT main_bounds) {
  struct ScanCtx {
    HWND target;
    DWORD pid;
    RECT search;
    std::vector<std::pair<HWND, RECT>> found;
  };
  RECT search = main_bounds;
  ::InflateRect(&search, 120, 120);
  ScanCtx ctx{target, target_pid, search, {}};
  ::EnumWindows([](HWND h, LPARAM lp) -> BOOL {
    auto* c = reinterpret_cast<ScanCtx*>(lp);
    if (!h || h == c->target || !::IsWindowVisible(h) || IsWindowCloaked(h)) return TRUE;
    DWORD pid = 0;
    ::GetWindowThreadProcessId(h, &pid);
    const HWND owner = ::GetWindow(h, GW_OWNER);
    const HWND root_owner = ::GetAncestor(h, GA_ROOTOWNER);
    if (pid != c->pid && owner != c->target && root_owner != c->target) return TRUE;
    const std::wstring cls = WindowClassName(h);
    if (IsIgnoredWindowClass(cls)) return TRUE;
    const LONG_PTR style = ::GetWindowLongPtrW(h, GWL_STYLE);
    const LONG_PTR ex = ::GetWindowLongPtrW(h, GWL_EXSTYLE);
    const bool is_menu_class = (cls == L"#32768" || cls == L"Xaml_WindowedPopupClass" || cls == L"PopupHost");
    const bool is_owned_popup = (owner == c->target || root_owner == c->target) && ((style & WS_POPUP) != 0);
    const bool is_floating = (style & WS_POPUP) != 0 &&
                             ((ex & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST)) != 0 ||
                              WindowTitleText(h).empty());
    if (!is_menu_class && !is_owned_popup && !is_floating) return TRUE;
    RECT r{};
    if (!VisibleBounds(h, &r)) return TRUE;
    const int w = r.right - r.left, hgt = r.bottom - r.top;
    if (w < 30 || hgt < 20 || w > 2200 || hgt > 2200) return TRUE;
    RECT intersect{};
    if (!::IntersectRect(&intersect, &r, &c->search)) return TRUE;
    c->found.emplace_back(h, r);
    return TRUE;
  }, reinterpret_cast<LPARAM>(&ctx));

  // EnumWindows is front-to-back; reverse for back-to-front compositing.
  std::reverse(ctx.found.begin(), ctx.found.end());
  std::vector<PopupCapture> result;
  for (const auto& [h, r] : ctx.found) {
    PopupCapture item;
    item.hwnd = h;
    item.bounds = r;
    if (CaptureWindowBgra(h, r, &item.bgra, &item.width, &item.height, true)) {
      item.has_alpha = HasValidPremultipliedAlpha(item.bgra.data(), item.width, item.height);
      // Some XAML surfaces return opaque black padding from PrintWindow.
      // Restore only the exterior runs, leaving black glyphs inside intact.
      // Popup hosts can be anonymous. Require a dark outer frame around
      // a non-black interior instead of relying on a particular class name.
      const int w = item.width, height = item.height;
      auto dark = [&](int i) {
        const auto* px = item.bgra.data() + 4 * i;
        return (px[0] | px[1] | px[2]) < 16;
      };
      if (w >= 30 && height >= 20 && dark(w / 2) && dark(w * (height - 1) + w / 2) &&
          dark(w * (height / 2)) && dark(w * (height / 2) + w - 1)) {
        int left = w, right = 0, top = height, bottom = 0;
        for (int y = 0; y < height; ++y) {
          int begin = 0, end = w;
          while (begin < end && dark(y * w + begin)) ++begin;
          while (end > begin && dark(y * w + end - 1)) --end;
          if (begin == end) continue;
          left = (std::min)(left, begin);
          right = (std::max)(right, end);
          top = (std::min)(top, y);
          bottom = y + 1;
        }
        if (left > 0 && top > 0 && right < w && bottom < height &&
            right - left >= w / 2 && bottom - top >= height / 2) {
          // Crop the padding for both the shader and the direct-copy path.
          item.bounds.left += left;
          item.bounds.top += top;
          item.bounds.right -= w - right;
          item.bounds.bottom -= height - bottom;
          item.width = right - left;
          item.height = bottom - top;
          for (int y = 0; y < item.height; ++y) {
            auto* row = item.bgra.data() + 4 * y * item.width;
            std::memmove(row, item.bgra.data() + 4 * ((y + top) * w + left), 4 * item.width);
            if (!item.has_alpha) {
              for (int x = 0; x < item.width; ++x) row[x * 4 + 3] = 255;
            }
            for (int x = 0; x < item.width && dark(y * item.width + x); ++x)
              std::memset(row + x * 4, 0, 4);
            for (int x = item.width - 1; x >= 0 && dark(y * item.width + x); --x)
              std::memset(row + x * 4, 0, 4);
          }
          item.bgra.resize(4 * item.width * item.height);
          item.has_alpha = true;
        }
      }
      result.push_back(std::move(item));
    }
  }
  return result;
}

void BgraToNv12(const uint8_t* pixels, int width, int height, uint8_t* nv12) {
  uint8_t* luma = nv12;
  uint8_t* chroma = luma + static_cast<size_t>(width) * height;
  ParallelRows(height, [&](int begin, int end) {
    for (int y = begin; y < end; y += 2) {
      for (int x = 0; x < width; x += 2) {
        int sr = 0, sg = 0, sb = 0;
        for (int dy = 0; dy < 2; ++dy) {
          for (int dx = 0; dx < 2; ++dx) {
            const size_t idx = static_cast<size_t>(y + dy) * width + x + dx;
            const uint8_t* p = pixels + 4 * idx;
            const int b = p[0], g = p[1], r = p[2];
            luma[idx] = static_cast<uint8_t>(((11966 * r + 40254 * g + 4064 * b + 32768) >> 16) + 16);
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

void ScaleBgra(const uint8_t* src, int sw, int sh, uint8_t* dst, int dw, int dh) {
  if (sw == dw && sh == dh) {
    std::memcpy(dst, src, static_cast<size_t>(dw) * dh * 4);
    return;
  }
  ParallelRows(dh, [&](int begin, int end) {
    for (int y = begin; y < end; ++y) {
      const uint8_t* row = src + static_cast<size_t>(y) * sh / dh * sw * 4;
      uint8_t* out = dst + static_cast<size_t>(y) * dw * 4;
      for (int x = 0; x < dw; ++x) {
        std::memcpy(out + x * 4, row + static_cast<size_t>(x) * sw / dw * 4, 4);
      }
    }
  });
}

void FitEvenSize(int src_w, int src_h, int limit_w, int limit_h, int* out_w, int* out_h) {
  const bool portrait = src_h > src_w;
  const int raw_box_w = limit_w > 0 && limit_h > 0 ? (portrait ? (std::min)(limit_w, limit_h) : (std::max)(limit_w, limit_h)) : 3840;
  const int raw_box_h = limit_w > 0 && limit_h > 0 ? (portrait ? (std::max)(limit_w, limit_h) : (std::min)(limit_w, limit_h)) : 2160;
  const int cap_w = (std::max)(320, (std::min)(raw_box_w, 3840));
  const int cap_h = (std::max)(240, (std::min)(raw_box_h, portrait ? 3840 : 2160));
  const double scale = (std::min)(
      1.0, (std::min)(static_cast<double>(cap_w) / (std::max)(1, src_w),
                      static_cast<double>(cap_h) / (std::max)(1, src_h)));
  int w = static_cast<int>(src_w * scale) & ~1;
  int h = static_cast<int>(src_h * scale) & ~1;
  *out_w = (std::max)(64, w);
  *out_h = (std::max)(64, h);
}

int64_t WallUnixMicros() {
  return std::chrono::duration_cast<std::chrono::microseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

}  // namespace

struct WindowCaptureManager::Lane {
  const uint8_t slot;
  const uint32_t epoch;
  const HWND hwnd;
  const uint64_t window_id;
  std::atomic<int> limit_width;
  std::atomic<int> limit_height;
  std::atomic<int> fps;
  std::atomic<bool> prefer_hevc;
  const std::atomic<bool>* secure_desktop_flag;
  std::atomic<int> bitrate;
  std::atomic<bool> keyframe{false};
  std::atomic<bool> popup_kick{false};
  std::atomic<bool> stop{false};
  mutable std::mutex canvas_mu;
  RECT active_canvas{};
  bool has_active_canvas = false;
  SendVideo send_video;
  SendControl send_control;
  std::thread worker;

  Lane(uint8_t s, uint32_t ep, HWND h, int limit_w, int limit_h, int target_fps, int target_bps, bool want_hevc,
       const std::atomic<bool>* secure_flag, SendVideo sv, SendControl sc)
      : slot(s),
        epoch(ep),
        hwnd(h),
        window_id(static_cast<uint64_t>(reinterpret_cast<uintptr_t>(h))),
        limit_width(limit_w > 0 ? std::clamp(limit_w, 320, 7680) : 7680),
        limit_height(limit_h > 0 ? std::clamp(limit_h, 240, 7680) : 4320),
        fps(std::clamp(target_fps, 15, 240)),
        prefer_hevc(want_hevc),
        secure_desktop_flag(secure_flag),
        bitrate(std::clamp(target_bps, kMinVideoBitrate, kMaxVideoBitrate)),
        send_video(std::move(sv)),
        send_control(std::move(sc)) {
    worker = std::thread([this] { Run(); });
  }

  ~Lane() {
    stop = true;
    if (worker.joinable()) worker.join();
  }

  void SetActiveCanvas(const RECT& r, bool valid) {
    std::lock_guard<std::mutex> lock(canvas_mu);
    active_canvas = r;
    has_active_canvas = valid;
  }

  bool GetActiveCanvas(RECT* out) const {
    std::lock_guard<std::mutex> lock(canvas_mu);
    if (!has_active_canvas) return false;
    *out = active_canvas;
    return true;
  }

  void EmitWorker(EncodableMap fields) {
    fields[V("kind")] = V("window-worker");
    fields[V("slot")] = EncodableValue(static_cast<int32_t>(slot));
    fields[V("epoch")] = EncodableValue(int64_t{epoch});
    fields[V("windowId")] = EncodableValue(static_cast<int64_t>(window_id));
    send_control(fields);
  }

  bool SendPacket(const uint8_t* data, size_t size) {
    if (stop || size == 0 || size > channel_internal::kMaxFrame - 5) return false;
    std::vector<uint8_t> pkt(5 + size);
    pkt[0] = slot;
    pkt[1] = static_cast<uint8_t>(epoch >> 24);
    pkt[2] = static_cast<uint8_t>(epoch >> 16);
    pkt[3] = static_cast<uint8_t>(epoch >> 8);
    pkt[4] = static_cast<uint8_t>(epoch);
    std::memcpy(pkt.data() + 5, data, size);
    return send_video(channel_internal::kVideoWindow, pkt.data(), pkt.size());
  }

  void Run() {
    ::SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    Foundation foundation;
    if (!foundation.ok()) {
      EmitWorker({{V("event"), V("error")}, {V("error"), V("Media Foundation unavailable")}});
      return;
    }
    if (!::IsWindow(hwnd)) {
      EmitWorker({{V("event"), V("closed")}, {V("reason"), V("closed")}});
      return;
    }

    const DWORD pid = EffectiveWindowPid(hwnd);
    const std::wstring exe_path = ProcessExePath(pid);
    std::string app_name = FileDescriptionOrStem(exe_path);
    if (app_name.empty()) app_name = "Window";
    std::string last_title = Utf8(WindowTitleText(hwnd));

    WgcCapture wgc;
    bool using_wgc = false;
    ComPtr<ID3D11Texture2D> clean_tex;
    ComPtr<ID3D11Texture2D> work_tex;
    ComPtr<ID3D11RenderTargetView> work_rtv;
    int clean_w = 0, clean_h = 0;
    int work_w = 0, work_h = 0;
    GpuPopupBlender popup_blender;

    std::unique_ptr<VideoEncoder> encoder;
    GpuNv12 gpu_nv12;
    bool use_gpu = false;
    bool actual_hevc = false;
    bool applied_prefer_hevc = prefer_hevc.load();
    int applied_fps = fps.load();
    int enc_w = 0, enc_h = 0;
    int applied_bitrate = bitrate.load();
    std::vector<uint8_t> cpu_clean_bgra;
    std::vector<uint8_t> cpu_work_bgra;
    std::vector<uint8_t> cpu_scaled_bgra;
    std::vector<uint8_t> cpu_nv12;
    int cpu_w = 0, cpu_h = 0;

    bool was_minimized = false;
    bool was_secure = false;
    int last_logical_w = 0, last_logical_h = 0;
    int last_canvas_lw = 0, last_canvas_lh = 0;
    int last_content_lx = 0, last_content_ly = 0;
    double last_scale = 0.0;
    std::vector<PopupCapture> active_popups;
    bool had_popups = false;
    auto last_popup_scan = std::chrono::steady_clock::time_point{};
    auto last_timing_stamp = std::chrono::steady_clock::time_point{};
    auto stats_at = std::chrono::steady_clock::now();
    double capture_total_ms = 0.0;
    int capture_count = 0;
    int settle_frames = 0;
    bool have_frame = false;

    auto encoder_label = [&]() -> std::string {
      if (!encoder) return actual_hevc ? "H.265" : "H.264";
      return encoder->name() + (use_gpu ? " (GPU)" : "");
    };
    auto capture_label = [&]() -> std::string {
      if (using_wgc) return use_gpu ? "WGC Window (GPU)" : "WGC Window (CPU fallback)";
      return "PrintWindow (CPU fallback)";
    };

    auto emit_state = [&](int lw, int lh, int clw, int clh, int clx, int cly,
                          double sc, bool min_flag, const char* state_str) {
      EncodableMap st{
          {V("event"), V("state")},
          {V("pid"), EncodableValue(static_cast<int32_t>(pid))},
          {V("appName"), EncodableValue(app_name)},
          {V("title"), EncodableValue(last_title)},
          {V("width"), EncodableValue(lw)},
          {V("height"), EncodableValue(lh)},
          {V("canvasWidth"), EncodableValue(clw)},
          {V("canvasHeight"), EncodableValue(clh)},
          {V("contentX"), EncodableValue(clx)},
          {V("contentY"), EncodableValue(cly)},
          {V("scale"), EncodableValue(sc)},
          {V("minimized"), EncodableValue(min_flag)},
          {V("state"), V(state_str)},
          {V("codec"), V(actual_hevc ? "h265" : "h264")},
          {V("capture"), EncodableValue(capture_label())},
      };
      if (encoder) st[V("encoder")] = EncodableValue(encoder_label());
      EmitWorker(std::move(st));
    };

    auto reset_encoder = [&](int target_w, int target_h, ID3D11Device* dev) -> bool {
      encoder.reset();
      gpu_nv12 = GpuNv12{};
      use_gpu = false;
      actual_hevc = false;
      enc_w = target_w;
      enc_h = target_h;
      applied_fps = fps.load();
      applied_prefer_hevc = prefer_hevc.load();
      applied_bitrate = bitrate.load();
      auto send_fn = [this](const uint8_t* data, size_t size) { return SendPacket(data, size); };
      if (applied_prefer_hevc) {
        encoder = std::make_unique<VideoEncoder>(enc_w, enc_h, applied_fps, applied_bitrate, true, send_fn, dev, /*hevc=*/true);
        if (encoder->ok()) {
          actual_hevc = true;
        } else {
          encoder.reset();
        }
      }
      if (!encoder) {
        encoder = std::make_unique<VideoEncoder>(enc_w, enc_h, applied_fps, applied_bitrate, true, send_fn, dev, /*hevc=*/false);
        if (!encoder->ok()) {
          encoder = std::make_unique<VideoEncoder>(enc_w, enc_h, applied_fps, applied_bitrate, false, send_fn, nullptr, /*hevc=*/false);
        }
      }
      if (!encoder->ok()) return false;
      if (dev && encoder->gpu_input() && gpu_nv12.Init(dev, enc_w, enc_h)) {
        use_gpu = true;
      }
      return true;
    };

    auto ensure_clean_buffer = [&](ID3D11Device* dev, int w, int h) -> bool {
      if (clean_tex && clean_w == w && clean_h == h) return true;
      clean_tex.Reset();
      D3D11_TEXTURE2D_DESC desc{};
      desc.Width = static_cast<UINT>(w);
      desc.Height = static_cast<UINT>(h);
      desc.MipLevels = 1;
      desc.ArraySize = 1;
      desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
      desc.SampleDesc.Count = 1;
      desc.Usage = D3D11_USAGE_DEFAULT;
      desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
      if (FAILED(dev->CreateTexture2D(&desc, nullptr, &clean_tex))) {
        clean_tex.Reset();
        return false;
      }
      clean_w = w;
      clean_h = h;
      return true;
    };

    auto ensure_work_buffer = [&](ID3D11Device* dev, int w, int h) -> bool {
      if (work_tex && work_rtv && work_w == w && work_h == h) return true;
      work_rtv.Reset();
      work_tex.Reset();
      D3D11_TEXTURE2D_DESC desc{};
      desc.Width = static_cast<UINT>(w);
      desc.Height = static_cast<UINT>(h);
      desc.MipLevels = 1;
      desc.ArraySize = 1;
      desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
      desc.SampleDesc.Count = 1;
      desc.Usage = D3D11_USAGE_DEFAULT;
      desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
      if (FAILED(dev->CreateTexture2D(&desc, nullptr, &work_tex)) ||
          FAILED(dev->CreateRenderTargetView(work_tex.Get(), nullptr, &work_rtv))) {
        work_rtv.Reset();
        work_tex.Reset();
        return false;
      }
      work_w = w;
      work_h = h;
      return true;
    };

    auto next_tick = std::chrono::steady_clock::now();

    while (!stop) {
      const bool secure = (secure_desktop_flag && secure_desktop_flag->load()) || IsInputDesktopSecure();
      if (secure) {
        if (!was_secure) {
          was_secure = true;
          using_wgc = false;
          have_frame = false;
          SetActiveCanvas({}, false);
          clean_tex.Reset();
          work_rtv.Reset();
          work_tex.Reset();
          popup_blender.Reset();
          const int lw = last_logical_w > 0 ? last_logical_w : 800;
          const int lh = last_logical_h > 0 ? last_logical_h : 600;
          emit_state(lw, lh, lw, lh, 0, 0, last_scale > 0 ? last_scale : 1.0, false, "secure-desktop");
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(150));
        continue;
      }
      if (was_secure) {
        was_secure = false;
        using_wgc = false;
        have_frame = false;
        keyframe = true;
      }

      if (!::IsWindow(hwnd)) {
        EmitWorker({{V("event"), V("closed")}, {V("reason"), V("closed")}});
        return;
      }
      const bool minimized = ::IsIconic(hwnd) != FALSE;
      if (minimized) {
        if (!was_minimized) {
          was_minimized = true;
          using_wgc = false;
          have_frame = false;
          SetActiveCanvas({}, false);
          clean_tex.Reset();
          work_rtv.Reset();
          work_tex.Reset();
          popup_blender.Reset();
          const int lw = last_logical_w > 0 ? last_logical_w : 800;
          const int lh = last_logical_h > 0 ? last_logical_h : 600;
          emit_state(lw, lh, lw, lh, 0, 0, last_scale > 0 ? last_scale : 1.0, true, "minimized");
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
        continue;
      }
      if (was_minimized) {
        was_minimized = false;
        using_wgc = false;
        have_frame = false;
        keyframe = true;
      }

      RECT vis{};
      if (!VisibleBounds(hwnd, &vis)) {
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
        continue;
      }
      const int vis_w = vis.right - vis.left;
      const int vis_h = vis.bottom - vis.top;
      if (vis_w < 32 || vis_h < 32) {
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
        continue;
      }

      const auto now = std::chrono::steady_clock::now();
      bool popup_changed = false;
      const bool kick = popup_kick.exchange(false);
      if (kick || now - last_popup_scan >= std::chrono::milliseconds(80)) {
        last_popup_scan = now;
        auto scanned = CaptureAffiliatedPopups(hwnd, pid, vis);
        if (!scanned.empty() || had_popups) {
          popup_changed = true;
          had_popups = !scanned.empty();
          active_popups = std::move(scanned);
        }
      }

      const RECT canvas_rect = ComputeCanvasRect(vis, active_popups);
      const int canvas_w = canvas_rect.right - canvas_rect.left;
      const int canvas_h = canvas_rect.bottom - canvas_rect.top;
      const int pad_l = static_cast<int>(vis.left - canvas_rect.left);
      const int pad_t = static_cast<int>(vis.top - canvas_rect.top);
      SetActiveCanvas(canvas_rect, true);

      const double scale = DpiScale(hwnd);
      const int logical_w = (std::max)(120, static_cast<int>(std::lround(vis_w / scale)));
      const int logical_h = (std::max)(80, static_cast<int>(std::lround(vis_h / scale)));
      const int canvas_lw = (std::max)(logical_w, static_cast<int>(std::lround(canvas_w / scale)));
      const int canvas_lh = (std::max)(logical_h, static_cast<int>(std::lround(canvas_h / scale)));
      const int content_lx = (std::max)(0, static_cast<int>(std::lround(pad_l / scale)));
      const int content_ly = (std::max)(0, static_cast<int>(std::lround(pad_t / scale)));
      const std::string title_now = Utf8(WindowTitleText(hwnd));

      int target_enc_w = 0, target_enc_h = 0;
      FitEvenSize(canvas_w, canvas_h, limit_width.load(), limit_height.load(), &target_enc_w, &target_enc_h);

      const int wanted_fps = fps.load();
      const bool wanted_hevc = prefer_hevc.load();
      const bool need_start = !encoder || target_enc_w != enc_w || target_enc_h != enc_h ||
                              wanted_fps != applied_fps || wanted_hevc != applied_prefer_hevc;
      const bool meta_changed = logical_w != last_logical_w || logical_h != last_logical_h ||
                                canvas_lw != last_canvas_lw || canvas_lh != last_canvas_lh ||
                                content_lx != last_content_lx || content_ly != last_content_ly ||
                                std::abs(scale - last_scale) > 0.05 || title_now != last_title;
      last_title = title_now;

      if (!using_wgc && need_start) {
        using_wgc = wgc.StartWindow(hwnd, false);
        popup_blender.Reset();
      }
      if (need_start) {
        ID3D11Device* dev = using_wgc ? wgc.device() : nullptr;
        if (!reset_encoder(target_enc_w, target_enc_h, dev)) {
          EmitWorker({{V("event"), V("error")}, {V("error"), V("Window encoder unavailable")}});
          return;
        }
        if (dev && use_gpu) popup_blender.Init(dev);
        have_frame = false;
        clean_tex.Reset();
        work_rtv.Reset();
        work_tex.Reset();
        last_logical_w = logical_w;
        last_logical_h = logical_h;
        last_canvas_lw = canvas_lw;
        last_canvas_lh = canvas_lh;
        last_content_lx = content_lx;
        last_content_ly = content_ly;
        last_scale = scale;
        emit_state(logical_w, logical_h, canvas_lw, canvas_lh, content_lx, content_ly, scale, false, "streaming");
      } else if (meta_changed) {
        last_logical_w = logical_w;
        last_logical_h = logical_h;
        last_canvas_lw = canvas_lw;
        last_canvas_lh = canvas_lh;
        last_content_lx = content_lx;
        last_content_ly = content_ly;
        last_scale = scale;
        emit_state(logical_w, logical_h, canvas_lw, canvas_lh, content_lx, content_ly, scale, false, "streaming");
      }

      const int req_bps = bitrate.load();
      if (req_bps >= kMinVideoBitrate && req_bps != applied_bitrate) {
        if (encoder->SetBitrate(req_bps)) applied_bitrate = req_bps;
      }
      const bool want_key = keyframe.exchange(false);
      if (want_key) encoder->RequestKeyframe();

      const auto cap_t0 = std::chrono::steady_clock::now();
      bool fresh_frame = false;

      if (using_wgc && use_gpu) {
        bool lost = false;
        auto* dev = wgc.device();
        ComPtr<ID3D11DeviceContext> ctx;
        if (dev) dev->GetImmediateContext(&ctx);
        if (dev && ctx) {
          wgc.ReadTexture([&](ID3D11Texture2D* tex, int tw, int th) {
            RECT raw{};
            if (!::GetWindowRect(hwnd, &raw)) raw = vis;
            int crop_x = 0, crop_y = 0, cw = tw, ch = th;
            const int raw_w = raw.right - raw.left;
            const int raw_h = raw.bottom - raw.top;
            if (std::abs(tw - raw_w) <= 4 && std::abs(th - raw_h) <= 4 && vis_w <= tw && vis_h <= th) {
              crop_x = std::clamp(static_cast<int>(vis.left - raw.left), 0, (std::max)(0, tw - vis_w));
              crop_y = std::clamp(static_cast<int>(vis.top - raw.top), 0, (std::max)(0, th - vis_h));
              cw = (std::min)(vis_w, tw - crop_x);
              ch = (std::min)(vis_h, th - crop_y);
            }
            if (cw > 0 && ch > 0 && ensure_clean_buffer(dev, cw, ch)) {
              const D3D11_BOX src_box{static_cast<UINT>(crop_x), static_cast<UINT>(crop_y), 0,
                                      static_cast<UINT>(crop_x + cw), static_cast<UINT>(crop_y + ch), 1};
              ctx->CopySubresourceRegion(clean_tex.Get(), 0, 0, 0, 0, tex, 0, &src_box);
              fresh_frame = true;
              have_frame = true;
              settle_frames = 0;
            }
          }, &lost);
          if (lost) {
            using_wgc = wgc.StartWindow(hwnd, false);
            popup_blender.Reset();
            if (!using_wgc) {
              if (!reset_encoder(target_enc_w, target_enc_h, nullptr)) return;
            } else {
              if (!reset_encoder(target_enc_w, target_enc_h, wgc.device())) return;
              if (use_gpu) popup_blender.Init(wgc.device());
              clean_tex.Reset();
              work_rtv.Reset();
              work_tex.Reset();
              have_frame = false;
            }
          }
        }
        const int dst_work_w = (std::max)(clean_w + pad_l, canvas_w);
        const int dst_work_h = (std::max)(clean_h + pad_t, canvas_h);
        if (have_frame && clean_tex && ctx && dev &&
            (fresh_frame || popup_changed || want_key || settle_frames < 4) &&
            ensure_work_buffer(dev, dst_work_w, dst_work_h)) {
          if (!fresh_frame && !popup_changed && !want_key) ++settle_frames;
          if (work_w == clean_w && work_h == clean_h && pad_l == 0 && pad_t == 0) {
            ctx->CopyResource(work_tex.Get(), clean_tex.Get());
          } else {
            const float bg[4] = {0.078f, 0.078f, 0.086f, 1.0f};
            ctx->ClearRenderTargetView(work_rtv.Get(), bg);
            ctx->CopySubresourceRegion(work_tex.Get(), 0, static_cast<UINT>(pad_l), static_cast<UINT>(pad_t), 0,
                                       clean_tex.Get(), 0, nullptr);
          }
          for (const auto& pop : active_popups) {
            const int dst_x0 = (std::max)(0, static_cast<int>(pop.bounds.left - canvas_rect.left));
            const int dst_y0 = (std::max)(0, static_cast<int>(pop.bounds.top - canvas_rect.top));
            const int dst_x1 = (std::min)(work_w, static_cast<int>(pop.bounds.right - canvas_rect.left));
            const int dst_y1 = (std::min)(work_h, static_cast<int>(pop.bounds.bottom - canvas_rect.top));
            if (dst_x1 <= dst_x0 || dst_y1 <= dst_y0) continue;
            const int src_x0 = dst_x0 - static_cast<int>(pop.bounds.left - canvas_rect.left);
            const int src_y0 = dst_y0 - static_cast<int>(pop.bounds.top - canvas_rect.top);
            const int copy_w = dst_x1 - dst_x0;
            const int copy_h = dst_y1 - dst_y0;
            if (src_x0 < 0 || src_y0 < 0 || src_x0 + copy_w > pop.width || src_y0 + copy_h > pop.height) continue;
            if (!popup_blender.Blend(ctx.Get(), work_rtv.Get(), pop.bgra.data(), pop.width, pop.height, pop.has_alpha,
                                     src_x0, src_y0, dst_x0, dst_y0, copy_w, copy_h)) {
              const D3D11_BOX box{static_cast<UINT>(dst_x0), static_cast<UINT>(dst_y0), 0,
                                  static_cast<UINT>(dst_x1), static_cast<UINT>(dst_y1), 1};
              const uint8_t* ptr = pop.bgra.data() + (static_cast<size_t>(src_y0) * pop.width + src_x0) * 4;
              ctx->UpdateSubresource(work_tex.Get(), 0, &box, ptr, static_cast<UINT>(pop.width) * 4, 0);
            }
          }
          if (auto* nv12_tex = gpu_nv12.Convert(work_tex.Get(), work_w, work_h)) {
            int64_t source_us = 0;
            if (fresh_frame && now - last_timing_stamp >= std::chrono::milliseconds(250)) {
              last_timing_stamp = now;
              source_us = WallUnixMicros();
            }
            encoder->EncodeTexture(nv12_tex, source_us);
            capture_total_ms += std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - cap_t0).count();
            ++capture_count;
          }
        }
      } else {
        // CPU fallback path (WGC Read or PrintWindow fallback).
        if (using_wgc) {
          bool lost = false;
          wgc.Read([&](const uint8_t* pixels, size_t pitch, int tw, int th) {
            RECT raw{};
            if (!::GetWindowRect(hwnd, &raw)) raw = vis;
            int crop_x = 0, crop_y = 0, cw = tw, ch = th;
            if (std::abs(tw - (raw.right - raw.left)) <= 4 && std::abs(th - (raw.bottom - raw.top)) <= 4 &&
                vis_w <= tw && vis_h <= th) {
              crop_x = std::clamp(static_cast<int>(vis.left - raw.left), 0, (std::max)(0, tw - vis_w));
              crop_y = std::clamp(static_cast<int>(vis.top - raw.top), 0, (std::max)(0, th - vis_h));
              cw = (std::min)(vis_w, tw - crop_x);
              ch = (std::min)(vis_h, th - crop_y);
            }
            cpu_clean_bgra.resize(static_cast<size_t>(cw) * ch * 4);
            for (int y = 0; y < ch; ++y) {
              std::memcpy(cpu_clean_bgra.data() + static_cast<size_t>(y) * cw * 4,
                          pixels + static_cast<size_t>(crop_y + y) * pitch + static_cast<size_t>(crop_x) * 4,
                          static_cast<size_t>(cw) * 4);
            }
            cpu_w = cw;
            cpu_h = ch;
            fresh_frame = true;
            have_frame = true;
          }, &lost);
          if (lost) using_wgc = false;
        }
        if (!using_wgc) {
          if (CaptureWindowBgra(hwnd, vis, &cpu_clean_bgra, &cpu_w, &cpu_h, false)) {
            fresh_frame = true;
            have_frame = true;
          }
        }
        if (have_frame && cpu_w > 0 && cpu_h > 0 && (fresh_frame || popup_changed || want_key || settle_frames < 4)) {
          if (!fresh_frame && !popup_changed && !want_key) ++settle_frames;
          const int cw_out = (std::max)(cpu_w + pad_l, canvas_w);
          const int ch_out = (std::max)(cpu_h + pad_t, canvas_h);
          if (cw_out == cpu_w && ch_out == cpu_h && pad_l == 0 && pad_t == 0) {
            cpu_work_bgra = cpu_clean_bgra;
          } else {
            cpu_work_bgra.resize(static_cast<size_t>(cw_out) * ch_out * 4);
            const uint32_t bg_px = 0xFF161414u;  // BGRA dark neutral (#141416)
            auto* dst32 = reinterpret_cast<uint32_t*>(cpu_work_bgra.data());
            std::fill(dst32, dst32 + static_cast<size_t>(cw_out) * ch_out, bg_px);
            for (int y = 0; y < cpu_h; ++y) {
              std::memcpy(cpu_work_bgra.data() + (static_cast<size_t>(pad_t + y) * cw_out + pad_l) * 4,
                          cpu_clean_bgra.data() + static_cast<size_t>(y) * cpu_w * 4,
                          static_cast<size_t>(cpu_w) * 4);
            }
          }
          for (const auto& pop : active_popups) {
            const int dst_x0 = (std::max)(0, static_cast<int>(pop.bounds.left - canvas_rect.left));
            const int dst_y0 = (std::max)(0, static_cast<int>(pop.bounds.top - canvas_rect.top));
            const int dst_x1 = (std::min)(cw_out, static_cast<int>(pop.bounds.right - canvas_rect.left));
            const int dst_y1 = (std::min)(ch_out, static_cast<int>(pop.bounds.bottom - canvas_rect.top));
            if (dst_x1 <= dst_x0 || dst_y1 <= dst_y0) continue;
            const int src_x0 = dst_x0 - static_cast<int>(pop.bounds.left - canvas_rect.left);
            const int src_y0 = dst_y0 - static_cast<int>(pop.bounds.top - canvas_rect.top);
            const int copy_w = dst_x1 - dst_x0;
            const int copy_h = dst_y1 - dst_y0;
            if (src_x0 < 0 || src_y0 < 0 || src_x0 + copy_w > pop.width || src_y0 + copy_h > pop.height) continue;
            BlendPopupCpu(pop.bgra.data(), pop.width, pop.has_alpha,
                          src_x0, src_y0, cpu_work_bgra.data(), cw_out, dst_x0, dst_y0, copy_w, copy_h);
          }
          cpu_scaled_bgra.resize(static_cast<size_t>(enc_w) * enc_h * 4);
          ScaleBgra(cpu_work_bgra.data(), cw_out, ch_out, cpu_scaled_bgra.data(), enc_w, enc_h);
          cpu_nv12.resize(static_cast<size_t>(enc_w) * enc_h * 3 / 2);
          BgraToNv12(cpu_scaled_bgra.data(), enc_w, enc_h, cpu_nv12.data());
          int64_t source_us = 0;
          if (fresh_frame && now - last_timing_stamp >= std::chrono::milliseconds(250)) {
            last_timing_stamp = now;
            source_us = WallUnixMicros();
          }
          encoder->Encode(cpu_nv12, source_us);
          capture_total_ms += std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - cap_t0).count();
          ++capture_count;
        }
      }

      if (now - stats_at >= std::chrono::seconds(1)) {
        stats_at = now;
        const double enc_ms = encoder ? encoder->TakeEncodeAverage() : 0.0;
        const double cap_ms = capture_count > 0 ? capture_total_ms / capture_count : 0.0;
        capture_total_ms = 0.0;
        capture_count = 0;
        EmitWorker({
            {V("event"), V("stats")},
            {V("captureMs"), EncodableValue(cap_ms)},
            {V("encodeMs"), EncodableValue(enc_ms)},
            {V("codec"), V(actual_hevc ? "h265" : "h264")},
            {V("encoder"), EncodableValue(encoder_label())},
            {V("capture"), EncodableValue(capture_label())},
        });
      }

      const auto interval = std::chrono::microseconds(1000000 / (std::max)(15, fps.load()));
      next_tick += interval;
      const auto after = std::chrono::steady_clock::now();
      if (next_tick < after) {
        next_tick = after;
      } else {
        const auto wait_ms = std::chrono::duration_cast<std::chrono::milliseconds>(next_tick - after).count();
        if (HANDLE ev = using_wgc ? wgc.frame_event() : nullptr; ev && wait_ms > 0) {
          ::WaitForSingleObject(ev, static_cast<DWORD>(wait_ms));
        } else if (wait_ms > 0) {
          std::this_thread::sleep_for(std::chrono::milliseconds(wait_ms));
        }
      }
    }
  }
};

WindowCaptureManager::WindowCaptureManager() = default;
WindowCaptureManager::~WindowCaptureManager() { StopAll(); }

void WindowCaptureManager::StopAll() {
  std::array<std::unique_ptr<Lane>, kMaxWindowSlots> old;
  {
    std::lock_guard<std::mutex> lock(lanes_mu_);
    old.swap(lanes_);
  }
  for (auto& lane : old) lane.reset();
}

void WindowCaptureManager::NotifyInteraction(uint64_t window_id) {
  std::lock_guard<std::mutex> lock(lanes_mu_);
  for (auto& lane : lanes_) {
    if (lane && lane->window_id == window_id) {
      lane->popup_kick = true;
    }
  }
}

bool WindowCaptureManager::GetActiveCanvasRect(uint64_t window_id, RECT* out) const {
  if (!out || window_id == 0) return false;
  std::lock_guard<std::mutex> lock(lanes_mu_);
  for (const auto& lane : lanes_) {
    if (lane && lane->window_id == window_id) {
      return lane->GetActiveCanvas(out);
    }
  }
  return false;
}

void WindowCaptureManager::SetSecureDesktop(bool secure) {
  secure_desktop_.store(secure);
}

void WindowCaptureManager::Enumerate(EncodableList* windows_out, EncodableMap* icons_out,
                                     const std::set<std::string>& known_icons) {
  const HRESULT com_hr = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  const bool com_init = SUCCEEDED(com_hr);
  struct EnumCtx {
    DWORD own_pid;
    EncodableList* windows;
    EncodableMap* icons;
    const std::set<std::string>* known_icons;
    std::map<DWORD, std::string> app_cache;
    std::set<std::string> icon_seen;
  } ctx{::GetCurrentProcessId(), windows_out, icons_out, &known_icons, {}, {}};

  ::EnumWindows([](HWND hwnd, LPARAM lp) -> BOOL {
    auto* c = reinterpret_cast<EnumCtx*>(lp);
    if (!hwnd || !::IsWindowVisible(hwnd) || IsWindowCloaked(hwnd)) return TRUE;
    DWORD raw_pid = 0;
    ::GetWindowThreadProcessId(hwnd, &raw_pid);
    if (raw_pid == 0 || raw_pid == c->own_pid) return TRUE;
    const LONG_PTR style = ::GetWindowLongPtrW(hwnd, GWL_STYLE);
    const LONG_PTR ex = ::GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
    if ((style & WS_CHILD) != 0) return TRUE;
    if ((ex & WS_EX_TOOLWINDOW) != 0 && (ex & WS_EX_APPWINDOW) == 0) return TRUE;
    const std::wstring cls = WindowClassName(hwnd);
    if (IsIgnoredWindowClass(cls)) return TRUE;
    const std::wstring title_w = WindowTitleText(hwnd);
    if (title_w.empty()) return TRUE;

    const bool minimized = ::IsIconic(hwnd) != FALSE;
    const double scale = DpiScale(hwnd);
    int lw = 0, lh = 0;
    if (minimized) {
      WINDOWPLACEMENT wp{sizeof(WINDOWPLACEMENT)};
      if (::GetWindowPlacement(hwnd, &wp)) {
        lw = static_cast<int>(std::lround((wp.rcNormalPosition.right - wp.rcNormalPosition.left) / scale));
        lh = static_cast<int>(std::lround((wp.rcNormalPosition.bottom - wp.rcNormalPosition.top) / scale));
      }
      if (lw < 120) lw = 800;
      if (lh < 90) lh = 600;
    } else {
      RECT vis{};
      if (!VisibleBounds(hwnd, &vis)) return TRUE;
      lw = static_cast<int>(std::lround((vis.right - vis.left) / scale));
      lh = static_cast<int>(std::lround((vis.bottom - vis.top) / scale));
      if (lw < 120 || lh < 90) return TRUE;
    }

    const DWORD pid = EffectiveWindowPid(hwnd);
    const std::wstring exe_path = ProcessExePath(pid);
    std::string app_name;
    if (auto it = c->app_cache.find(pid); it != c->app_cache.end()) {
      app_name = it->second;
    } else {
      app_name = FileDescriptionOrStem(exe_path);
      if (app_name.empty()) app_name = Utf8(title_w);
      c->app_cache[pid] = app_name;
    }

    std::string icon_key;
    if (!exe_path.empty()) {
      const size_t h = std::hash<std::wstring>{}(exe_path);
      icon_key = "exe_" + std::to_string(h);
    } else {
      icon_key = "pid_" + std::to_string(pid);
    }
    if ((!c->known_icons || c->known_icons->count(icon_key) == 0) && c->icon_seen.insert(icon_key).second) {
      if (std::string b64 = CachedWindowIcon(icon_key, hwnd, exe_path); !b64.empty()) {
        (*c->icons)[EncodableValue(icon_key)] = EncodableValue(std::move(b64));
      }
    }

    c->windows->push_back(EncodableValue(EncodableMap{
        {V("windowId"), EncodableValue(static_cast<int64_t>(reinterpret_cast<uintptr_t>(hwnd)))},
        {V("pid"), EncodableValue(static_cast<int32_t>(pid))},
        {V("appName"), EncodableValue(app_name)},
        {V("title"), EncodableValue(Utf8(title_w))},
        {V("width"), EncodableValue(lw)},
        {V("height"), EncodableValue(lh)},
        {V("scale"), EncodableValue(scale)},
        {V("minimized"), EncodableValue(minimized)},
        {V("iconKey"), EncodableValue(icon_key)},
    }));
    return TRUE;
  }, reinterpret_cast<LPARAM>(&ctx));

  if (com_init) ::CoUninitialize();
}

bool WindowCaptureManager::ResizeWindow(HWND hwnd, int logical_width, int logical_height, int* out_w, int* out_h) {
  if (!hwnd || !::IsWindow(hwnd)) return false;
  if (::IsIconic(hwnd) || ::IsZoomed(hwnd)) ::ShowWindow(hwnd, SW_RESTORE);
  RECT raw{}, vis{};
  if (!::GetWindowRect(hwnd, &raw)) return false;
  if (!VisibleBounds(hwnd, &vis)) vis = raw;
  const int border_w = (std::max)(0L, (raw.right - raw.left) - (vis.right - vis.left));
  const int border_h = (std::max)(0L, (raw.bottom - raw.top) - (vis.bottom - vis.top));
  const double scale = DpiScale(hwnd);
  const int phys_w = static_cast<int>(std::lround(std::clamp(logical_width, 160, 7680) * scale));
  const int phys_h = static_cast<int>(std::lround(std::clamp(logical_height, 120, 4320) * scale));
  const bool ok = ::SetWindowPos(hwnd, nullptr, 0, 0, phys_w + border_w, phys_h + border_h,
                                 SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS) != FALSE;
  if (out_w && out_h) {
    RECT after{};
    if (VisibleBounds(hwnd, &after)) {
      *out_w = static_cast<int>(std::lround((after.right - after.left) / scale));
      *out_h = static_cast<int>(std::lround((after.bottom - after.top) / scale));
    }
  }
  return ok;
}

void WindowCaptureManager::FocusWindow(HWND hwnd) {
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

void WindowCaptureManager::Handle(const EncodableMap& command, const SendVideo& send_video, const SendControl& send_control) {
  const std::string kind = json::Str(command, "kind");
  if (kind == "window-list-request") {
    const std::string id = json::Str(command, "id");
    std::set<std::string> known_icons;
    if (const auto* raw_known = json::Field(command, "knownIcons")) {
      if (const auto* list = std::get_if<flutter::EncodableList>(raw_known)) {
        for (const auto& item : *list) {
          if (const auto* s = std::get_if<std::string>(&item); s && !s->empty() && s->size() <= 64) {
            known_icons.insert(*s);
          }
        }
      }
    }
    std::thread([id, known_icons = std::move(known_icons), send_control] {
      EncodableList windows;
      EncodableMap icons;
      Enumerate(&windows, &icons, known_icons);
      send_control({{V("kind"), V("window-list")}, {V("id"), EncodableValue(id)}, {V("windows"), EncodableValue(std::move(windows))}});
      if (!icons.empty()) {
        // Chunk icons so each pipe frame stays well below hostio.WindowControlMax (64 KiB).
        EncodableMap batch;
        size_t batch_bytes = 0;
        for (const auto& [k, v] : icons) {
          const auto* ks = std::get_if<std::string>(&k);
          const auto* vs = std::get_if<std::string>(&v);
          if (!ks || !vs) continue;
          const size_t entry_bytes = ks->size() + vs->size() + 16;
          if (!batch.empty() && batch_bytes + entry_bytes > 24000) {
            send_control({{V("kind"), V("window-icons")}, {V("id"), EncodableValue(id)}, {V("icons"), EncodableValue(std::move(batch))}});
            batch.clear();
            batch_bytes = 0;
          }
          batch[k] = v;
          batch_bytes += entry_bytes;
        }
        if (!batch.empty()) {
          send_control({{V("kind"), V("window-icons")}, {V("id"), EncodableValue(id)}, {V("icons"), EncodableValue(std::move(batch))}});
        }
      }
    }).detach();
    return;
  }

  const int slot = static_cast<int>(json::Num(command, "slot"));
  const uint32_t epoch = static_cast<uint32_t>(json::Num(command, "epoch"));
  const uint64_t wid = static_cast<uint64_t>(json::Num(command, "windowId"));
  if (slot < 1 || slot > static_cast<int>(lanes_.size())) return;

  if (kind == "window-start") {
    std::unique_ptr<Lane> old;
    {
      std::lock_guard<std::mutex> lock(lanes_mu_);
      old = std::move(lanes_[slot - 1]);
    }
    old.reset();
    HWND hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(wid));
    if (!epoch || !hwnd || !::IsWindow(hwnd)) {
      send_control({{V("kind"), V("window-worker")}, {V("event"), V("closed")},
                    {V("slot"), EncodableValue(slot)}, {V("epoch"), EncodableValue(int64_t{epoch})},
                    {V("windowId"), EncodableValue(static_cast<int64_t>(wid))}, {V("reason"), V("closed")}});
      return;
    }
    const std::string codec_req = json::Str(command, "codec");
    const bool want_hevc = codec_req == "h265";
    auto created = std::make_unique<Lane>(
        static_cast<uint8_t>(slot), epoch, hwnd,
        static_cast<int>(json::Num(command, "limitWidth", 7680)),
        static_cast<int>(json::Num(command, "limitHeight", 4320)),
        static_cast<int>(json::Num(command, "fps", 60)),
        static_cast<int>(json::Num(command, "bitrate", 3000000)),
        want_hevc, &secure_desktop_,
        send_video, send_control);
    std::lock_guard<std::mutex> lock(lanes_mu_);
    lanes_[slot - 1] = std::move(created);
  } else if (kind == "window-format") {
    std::lock_guard<std::mutex> lock(lanes_mu_);
    auto& lane = lanes_[slot - 1];
    if (lane && lane->epoch == epoch) {
      const int lw = static_cast<int>(json::Num(command, "limitWidth", 0));
      const int lh = static_cast<int>(json::Num(command, "limitHeight", 0));
      const int target_fps = static_cast<int>(json::Num(command, "fps", 0));
      const std::string codec_req = json::Str(command, "codec");
      if (lw > 0 && lh > 0) {
        lane->limit_width = std::clamp(lw, 320, 7680);
        lane->limit_height = std::clamp(lh, 240, 7680);
      }
      if (target_fps > 0) {
        lane->fps = std::clamp(target_fps, 15, 240);
      }
      if (codec_req == "h265" || codec_req == "h264") {
        lane->prefer_hevc = (codec_req == "h265");
      }
    }
  } else if (kind == "window-stop") {
    std::unique_ptr<Lane> old;
    {
      std::lock_guard<std::mutex> lock(lanes_mu_);
      auto& lane = lanes_[slot - 1];
      if (lane && (epoch == 0 || lane->epoch == epoch)) old = std::move(lane);
    }
    old.reset();
  } else if (kind == "window-rate") {
    std::lock_guard<std::mutex> lock(lanes_mu_);
    auto& lane = lanes_[slot - 1];
    if (lane && lane->epoch == epoch) {
      lane->bitrate = std::clamp(static_cast<int>(json::Num(command, "bitrate")), kMinVideoBitrate, kMaxVideoBitrate);
    }
  } else if (kind == "window-keyframe") {
    std::lock_guard<std::mutex> lock(lanes_mu_);
    if (auto& lane = lanes_[slot - 1]) lane->keyframe = true;
  } else if (kind == "window-resize") {
    HWND target = nullptr;
    {
      std::lock_guard<std::mutex> lock(lanes_mu_);
      auto& lane = lanes_[slot - 1];
      if (lane && lane->epoch == epoch) target = lane->hwnd;
    }
    if (target) {
      const int w = static_cast<int>(json::Num(command, "width"));
      const int h = static_cast<int>(json::Num(command, "height"));
      ResizeWindow(target, w, h);
    }
  } else if (kind == "window-focus") {
    HWND target = nullptr;
    {
      std::lock_guard<std::mutex> lock(lanes_mu_);
      auto& lane = lanes_[slot - 1];
      if (lane && lane->epoch == epoch) target = lane->hwnd;
    }
    if (target) FocusWindow(target);
  }
}

}  // namespace openremote_native
