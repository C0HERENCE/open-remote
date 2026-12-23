# Third-Party Notices

OpenRemote's original portions use [GPL-3.0-only](LICENSE). The notices below
apply independently to the indicated upstream components, including portions
of mixed files. Only some platforms ship each component. The client presents
local notices under About → Licenses and credits. The command
`open-remote licenses` prints the Go and driver notices without network access.

## Source adaptations, binaries and icons

| Project and credit | Use | License text |
| --- | --- | --- |
| [Pion interceptor](https://github.com/pion/interceptor), The Pion community | Adapted feedback and NTP code in internal/agent/gcc and upstream interfaces | [MIT](internal/agent/gcc/LICENSE) |
| [AirHand](https://github.com/sqlpxc/airhand), sqlpxc (2026) | macOS AWDL helper adapted in apps/openremote/macos/Runner/awdl_helper.c | [MIT](apps/openremote/assets/legal/AirHand.txt) |
| openuur, Jel1ySpot (2026) | Linux X11 capture, input, cursor, clipboard and session discovery patterns | [MIT](apps/openremote/assets/legal/openuur.txt) · [Linux notices](deploy/linux/THIRD_PARTY_LICENSES.txt) |
| [Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver), Virtual Display (2024) | MttVDD 25.7.23, unmodified Windows driver, catalog and INF. [Provenance](packages/openremote_native/windows/vdd/README.md) | [MIT](packages/openremote_native/windows/vdd/LICENSE.txt) |
| [Simple Icons](https://github.com/simple-icons/simple-icons/blob/develop/icons/linux.svg) | Linux path in packages/openremote_ui/lib/src/components/linux_icon.dart | [CC0-1.0](https://creativecommons.org/publicdomain/zero/1.0/). Marks may have separate owners. |

## Frameworks and libraries

- [Go and pinned modules](apps/openremote/assets/legal/Go.txt) include the Go authors,
  Pion WebRTC, interceptor, ICE, TURN, RTP, Coder WebSocket, creack/pty, Google UUID,
  wlynxg/anet and golang.org/x. The list includes indirect and OS-specific requirements.
- [Flutter authors](apps/openremote/assets/legal/Flutter.txt), SDK and platform scaffolding.
  [Dart package inventory](docs/dart-licenses.md) includes development dependencies.
  Flutter collects dependency licenses in its own notices during the build.
  LAN service discovery uses the nsd family by Sebastian Haberey and others (MIT).
  The Dart xterm package and the browser terminal below are separate projects.
- [xterm.js](https://github.com/xtermjs/xterm.js), Christopher Jeffrey, SourceLair and
  the xterm.js authors. MIT notices for [core](apps/openremote/assets/terminal/xterm-LICENSE.txt),
  [stylesheet](apps/openremote/assets/legal/xterm-css.txt), [fit](apps/openremote/assets/terminal/addon-fit-LICENSE.txt),
  [search](apps/openremote/assets/terminal/addon-search-LICENSE.txt) and
  [Unicode graphemes](apps/openremote/assets/terminal/addon-unicode-graphemes-LICENSE.txt).
- [JetBrains Mono](apps/openremote/assets/terminal/font-LICENSE.txt), JetBrains Mono Project Authors, OFL-1.1, terminal WOFF2.
- [HarmonyOS Sans SC](apps/openremote/assets/legal/HarmonyOS-Sans.txt), Huawei Device Co., Ltd.
  Unmodified font weights bundled with the app under Huawei's own agreement.
  Keep the visible font credit and the agreement. Do not distribute the fonts alone.
- [Noto Sans SC](apps/openremote/assets/legal/Noto-Sans-SC.txt), Adobe and the Noto project, OFL-1.1.
  The web client only: two weights cut down by `scripts/make-web-fonts.py`, and Google's slices for rarer characters.
- [Opus](apps/openremote/assets/legal/Opus.txt), Xiph.Org and contributors, BSD-3-Clause.
  Windows builds 1.5.2 statically. Linux loads the installed library.
- [OpenH264](apps/openremote/assets/legal/OpenH264.txt), Cisco Systems, BSD-2-Clause.
  Linux builds v2.6.0 from source. Codec patent licensing is separate.
- Linux also uses the system's X.Org libraries, zlib, libva, libdrm and, in the GUI,
  libpulse. See the platform notices linked above.

## Separately licensed integrations

- Android barcode scanning via mobile_scanner uses [Google ML Kit](https://developers.google.com/ml-kit/terms).
  Check the resolved native dependencies and SDK notices for each shipping build.
- Optional microphone devices are installed separately from their vendors.
  Neither installer is included in this source distribution.
  - [BlackHole 2ch](https://existential.audio/blackhole/) © 2019–2026 Existential Audio Inc.
    Its [license](https://github.com/ExistentialAudio/BlackHole/blob/master/LICENSE)
    distinguishes GPL-3.0 source from the official installer and branding.
    See the [developer guidance](https://github.com/ExistentialAudio/BlackHole#can-i-integrate-blackhole-into-my-app)
    for non-GPLv3 integration.
  - [VB-CABLE](https://www.vb-cable.com/) by VB-Audio, Vincent Burel and JS-Loezic.
    Standard VB-CABLE is donationware. Contributions are welcome.
    [Donate or purchase a license](https://vb-audio.com/Services/licensing.htm).
    Professional use requires payment. The distribution permission for the standard
    package does not extend to the A+B or C+D editions.
- Platform SDKs, system drivers and services remain subject to their suppliers' terms.
  See [release checks](docs/open-source-release.md) before redistribution.

## [Snug](https://github.com/zephyr4123/snug)

- **License**: MIT License
- **Copyright**:
  - `Copyright (c) 2026 AoyamaShou`
  - `Copyright (c) 2026 zephyr4123`
- **Usage**:
  - Built-in phone and tablet screen dimension / aspect ratio catalog in
    `apps/openremote/lib/pages/session/virtual_display_presets.dart`, adapted
    from `snug/Assets/device-models.json`.
  - Virtual display 2× HiDPI clarity calculation ("最清晰" / 1:1 pixel match)
    and preview-before-apply resolution slider concepts inspired by
    `snug/Sources/SnugCore/Screens/ScreenFit.swift`, `ScreenResolution.swift`,
    and `Sources/Snug/UI/ResolutionPreview.swift`.

```text
MIT License

Copyright (c) 2026 AoyamaShou
Copyright (c) 2026 zephyr4123

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## NVIDIA NVENC API Headers (`FFmpeg/nv-codec-headers`)

- **Version**: `n11.1.5.3` (NVENC API 11.1, commit `43d91706e097565f57b311e567f0219838bcc2f6`)
- **License**: MIT License (`packages/openremote_native/windows/nvenc/LICENSE.txt`)
- **Copyright**: `Copyright (c) 2010-2021 NVIDIA Corporation`
- **Source**: https://github.com/FFmpeg/nv-codec-headers (`include/ffnvcodec/nvEncodeAPI.h`)
- **Usage**: Vendored unmodified in `packages/openremote_native/windows/nvenc/nvEncodeAPI.h` for direct runtime calls into the system-installed `nvEncodeAPI64.dll` via `LoadLibraryW` (`packages/openremote_native/windows/remote_nvenc.cpp`).

## AMD Advanced Media Framework (AMF) SDK Headers

- **Version**: `v1.4.36`
- **License**: MIT License (`packages/openremote_native/windows/amf/LICENSE.txt`)
- **Copyright**: `Copyright (c) 2018 Advanced Micro Devices, Inc.`
- **Source**: https://github.com/GPUOpen-LibrariesAndSDKs/AMF (`amf/public/include`)
- **Usage**: Vendored unmodified in `packages/openremote_native/windows/amf/` for direct runtime calls into the driver-installed `amfrt64.dll` (`packages/openremote_native/windows/remote_amd_amf.cpp`, `packages/openremote_native/windows/amf_session.h`).

## FFmpeg (Windows and Linux shared libraries)

- [LGPL-2.1-or-later](apps/openremote/assets/legal/LGPL-2.1.txt), including the
  FFmpeg-derived patch in scripts/windows-ffmpeg.patch. The Windows and Linux
  build scripts disable GPL and nonfree components. Linux also ships libswscale.
  Source archive generation and distribution steps are in the release checks.

- **Version**: `8.1.4` (built by `scripts/build-windows-ffmpeg.sh` with `scripts/windows-ffmpeg.patch`)
- **License**: GNU Lesser General Public License v2.1 or later (LGPL-2.1-or-later)
- **Source**: https://ffmpeg.org/releases/ffmpeg-8.1.4.tar.xz
- **Usage**: Dynamically linked at runtime via `LoadLibraryExW` (`ffmpeg/avcodec-62.dll` and `ffmpeg/avutil-60.dll`, local changes supplied as a patch) for Intel Quick Sync (`h264_qsv`/`hevc_qsv`) and hardware-encoder fallback (`h264_amf`/`hevc_amf`, `h264_nvenc`/`hevc_nvenc`) on Windows (`packages/openremote_native/windows/remote_ffmpeg.cpp`). Release packages include `ffmpeg/licenses/COPYING.LGPLv2.1`, `ffmpeg/licenses/LICENSE.md`, `ffmpeg/licenses/ffmpeg-changes.patch`, and `ffmpeg/licenses/README.txt` alongside the DLLs so users can replace the LGPL DLLs.

## Intel Video Processing Library (`libvpl`)

- **Version**: `v2.17.0` (commit `d77f9195cf495b937631607333288fd917ae8939`)
- **License**: [MIT License](apps/openremote/assets/legal/libvpl.txt)
- **Source**: https://github.com/intel/libvpl
- **Usage**: Static dispatcher linked into the Windows LGPL FFmpeg build (`scripts/build-windows-ffmpeg.sh`) to dispatch Intel Quick Sync (`h264_qsv`/`hevc_qsv`) to the user's Intel graphics driver; its license is bundled in `ffmpeg/licenses/libvpl-MIT.txt`.
