// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Precompiled into gpu_nv12_shader.h with fxc.exe (cs_5_0):
//   fxc /nologo /O3 /T cs_5_0 /E CsDirect /Fh ... /Vn kGpuNv12CsDirect gpu_nv12_shader.hlsl
//   fxc /nologo /O3 /T cs_5_0 /E CsScale  /Fh ... /Vn kGpuNv12CsScale  gpu_nv12_shader.hlsl
//
// Single-pass 8-bit SDR RGB (B8G8R8A8_UNORM / R8G8B8A8_UNORM) -> BT.709
// limited-range NV12 compute shader writing R8_UNORM luma and R8G8_UNORM chroma
// UAVs simultaneously. Explicit round-to-nearest (floor(v + 0.5)) avoids driver
// ROP float->UNORM truncation bias, and the [0.25, 0.50, 0.25] x [0.50, 0.50]
// chroma filter matches the MPEG-2 / H.265 chroma_location=left default.

Texture2D<float4> src_tex : register(t0);
SamplerState lin_samp : register(s0);
RWTexture2D<unorm float> dst_y : register(u0);
RWTexture2D<unorm float2> dst_uv : register(u1);

cbuffer Params : register(b0) {
  uint src_w;
  uint src_h;
  uint content_w;
  uint content_h;
  uint dst_w;
  uint dst_h;
  uint pad0;
  uint pad1;
};

float Luma(float3 rgb) {
  float y = 16.0 + 219.0 * dot(rgb, float3(0.2126, 0.7152, 0.0722));
  return clamp(floor(y + 0.5), 16.0, 235.0) * (1.0 / 255.0);
}

float2 Chroma(float3 rgb) {
  float y = dot(rgb, float3(0.2126, 0.7152, 0.0722));
  float cb = 128.0 + 224.0 * ((rgb.b - y) / 1.8556);
  float cr = 128.0 + 224.0 * ((rgb.r - y) / 1.5748);
  return clamp(floor(float2(cb, cr) + 0.5), 16.0, 240.0) * (1.0 / 255.0);
}

// 1:1 path (content_w == dst_w && content_h == dst_h): exact Load(), 1 thread = 2x2 block.
[numthreads(16, 16, 1)]
void CsDirect(uint3 tid : SV_DispatchThreadID) {
  uint cx = tid.x, cy = tid.y;
  uint x = cx * 2, y = cy * 2;
  if (x >= dst_w || y >= dst_h) return;
  uint max_x = content_w - 1;
  uint max_y = content_h - 1;
  uint x0 = min(x, max_x);
  uint x1 = min(x + 1, max_x);
  uint xm = (x > 0) ? min(x - 1, max_x) : 0;
  uint y0 = min(y, max_y);
  uint y1 = min(y + 1, max_y);

  float3 c00 = src_tex.Load(int3(x0, y0, 0)).rgb;
  float3 c10 = src_tex.Load(int3(x1, y0, 0)).rgb;
  float3 c01 = src_tex.Load(int3(x0, y1, 0)).rgb;
  float3 c11 = src_tex.Load(int3(x1, y1, 0)).rgb;
  float3 cm0 = src_tex.Load(int3(xm, y0, 0)).rgb;
  float3 cm1 = src_tex.Load(int3(xm, y1, 0)).rgb;

  dst_y[uint2(x, y)] = Luma(c00);
  dst_y[uint2(x + 1, y)] = Luma(c10);
  dst_y[uint2(x, y + 1)] = Luma(c01);
  dst_y[uint2(x + 1, y + 1)] = Luma(c11);

  float3 avg = 0.125 * (cm0 + cm1 + c10 + c11) + 0.25 * (c00 + c01);
  dst_uv[uint2(cx, cy)] = Chroma(avg);
}

// Scaling path (content_w != dst_w || content_h != dst_h): bilinear SampleLevel() clamped to content rect.
[numthreads(16, 16, 1)]
void CsScale(uint3 tid : SV_DispatchThreadID) {
  uint cx = tid.x, cy = tid.y;
  uint x = cx * 2, y = cy * 2;
  if (x >= dst_w || y >= dst_h) return;
  float2 inv_src = float2(1.0 / float(src_w), 1.0 / float(src_h));
  float2 scale = float2(float(content_w) / float(dst_w), float(content_h) / float(dst_h)) * inv_src;
  float2 uv_min = 0.5 * inv_src;
  float2 uv_max = (float2(float(content_w), float(content_h)) - 0.5) * inv_src;

  float2 u00 = clamp((float2(x, y) + 0.5) * scale, uv_min, uv_max);
  float2 u10 = clamp((float2(x + 1, y) + 0.5) * scale, uv_min, uv_max);
  float2 u01 = clamp((float2(x, y + 1) + 0.5) * scale, uv_min, uv_max);
  float2 u11 = clamp((float2(x + 1, y + 1) + 0.5) * scale, uv_min, uv_max);

  float3 c00 = src_tex.SampleLevel(lin_samp, u00, 0).rgb;
  float3 c10 = src_tex.SampleLevel(lin_samp, u10, 0).rgb;
  float3 c01 = src_tex.SampleLevel(lin_samp, u01, 0).rgb;
  float3 c11 = src_tex.SampleLevel(lin_samp, u11, 0).rgb;

  dst_y[uint2(x, y)] = Luma(c00);
  dst_y[uint2(x + 1, y)] = Luma(c10);
  dst_y[uint2(x, y + 1)] = Luma(c01);
  dst_y[uint2(x + 1, y + 1)] = Luma(c11);

  float2 p0 = clamp(float2(float(x), float(y + 1)) * scale, uv_min, uv_max);
  float2 p1 = clamp(float2(float(x + 1), float(y + 1)) * scale, uv_min, uv_max);
  float3 avg = 0.5 * (src_tex.SampleLevel(lin_samp, p0, 0).rgb + src_tex.SampleLevel(lin_samp, p1, 0).rgb);
  dst_uv[uint2(cx, cy)] = Chroma(avg);
}
