<p align="center">
  <img src="packages/openremote_ui/assets/brand/mark.png" width="88" alt="OpenRemote 图标">
</p>

<h1 align="center">开源远控 · OpenRemote</h1>

<p align="center">
  随时随地控制你的电脑。局域网内直接配对，跨网络可以自建服务器。
</p>

<p align="center">
  <a href="https://github.com/pepedd864/open-remote-releases/releases/latest"><img src="https://img.shields.io/github/v/release/pepedd864/open-remote-releases?label=release" alt="最新版本"></a>
  <a href="https://github.com/pepedd864/open-remote/actions/workflows/ci.yml"><img src="https://github.com/pepedd864/open-remote/actions/workflows/ci.yml/badge.svg" alt="CI 状态"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--only-blue" alt="许可证：GPL-3.0-only"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong>
</p>

<p align="center">
  <a href="https://github.com/pepedd864/open-remote-releases/releases/latest">下载</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#自建服务器">自建服务器</a> ·
  <a href="#从源码构建">从源码构建</a> ·
  <a href="#参与贡献">参与贡献</a>
</p>

![设备页，可以一键进入桌面、使用工具和快速启动应用](assets/screenshots/zh/desktop-device.webp)

OpenRemote 是一款开源远程桌面软件，支持 macOS、Windows、Linux、Android、iOS 和网页。同一网络内的两台设备可以直接配对连接，不需要账号，也不需要服务器。要在外面访问家里或公司的电脑，可以自己部署服务器。

> [!NOTE]
> OpenRemote 仍在积极开发，尚未发布 1.0。更新时请尽量让两端保持同一版本。界面支持中文和英文。

## 功能

**远程桌面**

- 原生屏幕采集和硬件编解码，按两端的支持情况协商使用 H.264、H.265 或 AV1。
- 网络允许时优先直连，无法直连时自动改走你的中继服务器。
- 支持多显示器，可以把单个远程应用放进独立窗口，还能为没接显示器的电脑创建虚拟屏。
- 支持系统声音、剪贴板同步和远程麦克风。

**不只是远程桌面**

- 在设备之间传输文件。
- 远程终端，断开后会话继续运行。
- 端口映射，访问远程电脑上的服务。
- 远程协助，凭设备 ID 和验证码连接。
- 把另一台设备用作无线副屏。

**适合手机和平板**

- 可选屏幕触控或鼠标指针，带虚拟鼠标和键盘。
- 自定义键位布局，内置 WASD 游戏方案。
- 支持外接键盘和鼠标。

**由你掌控**

- 局域网已配对设备和同账号已验证的绑定设备可免确认连接。远程协助仍需本机确认。
- 远控时隐藏被控端画面，结束后自动锁屏。
- 账号、信令和中继都可以自建，并提供网页管理后台。

实际可用的功能取决于两端的平台，见[平台支持](#平台支持)。

## 界面截图

<table>
  <tr>
    <td width="50%"><img src="assets/screenshots/zh/desktop-lan-pairing.webp" alt="与局域网内的附近设备配对"></td>
    <td width="50%"><img src="assets/screenshots/zh/windows-assistance.webp" alt="使用设备 ID 和验证码进行远程协助"></td>
  </tr>
  <tr>
    <td align="center">macOS · 局域网配对</td>
    <td align="center">Windows · 远程协助</td>
  </tr>
</table>

<table>
  <tr>
    <td width="25%"><img src="assets/screenshots/zh/ios-devices.webp" alt="iPhone 上的设备列表"></td>
    <td width="25%"><img src="assets/screenshots/zh/ios-session-menu.webp" alt="iPhone 上的会话操作面板"></td>
    <td width="25%"><img src="assets/screenshots/zh/ios-game-keys.webp" alt="iPhone 上的 WASD 游戏键位"></td>
    <td width="25%"><img src="assets/screenshots/zh/ios-key-editor.webp" alt="iPhone 上的键位编辑器"></td>
  </tr>
  <tr>
    <td align="center">设备列表</td>
    <td align="center">会话操作</td>
    <td align="center">游戏键位</td>
    <td align="center">键位编辑</td>
  </tr>
</table>

![Android 横屏远控中的 WASD 游戏键位与鼠标操作](assets/screenshots/zh/android-game-keys.webp)

<sub>桌面截图来自 macOS 和 Windows 实机。四张竖屏图和一张横屏图分别来自运行完整应用的 iOS 和 Android 模拟器。设备信息为示例，远控画面来自应用内置的离线演示。</sub>

## 平台支持

| 平台 | 控制其他设备 | 被控 | 安装包 |
| --- | :---: | :---: | --- |
| macOS 12 或以上 | ✅ | ✅ | Apple 芯片 |
| Windows | ✅ | ✅ | x64 |
| Linux | ✅ | ✅ 仅 X11 | x64 `.deb` |
| Android 7.0 或以上 | ✅ | — | APK |
| iOS / iPadOS 15 或以上 | ✅ | — | 未签名 IPA，需自行签名 |
| 网页 | ✅ | — | 由自建服务器提供 |

Linux 是最新加入的桌面平台，测试少于 macOS 和 Windows。

## 快速开始

### 安装

从 [Releases](https://github.com/pepedd864/open-remote-releases/releases/latest) 下载对应平台的安装包。macOS 也可以用 Homebrew 安装：

```sh
brew tap pepedd864/open-remote https://github.com/pepedd864/open-remote-releases.git
brew install --cask open-remote
```

### 在局域网内连接

不需要账号或服务器。

1. 在两台设备上打开 OpenRemote，允许访问本地网络。
2. 选择**局域网配对**，再选中要控制的电脑。Linux 端或列表里没有这台电脑时，请手动输入它的地址。
3. 核对两端显示的六位数字，一致后分别确认。
4. 在被控电脑上，按系统提示授予屏幕录制和输入权限。

配对即授权。已配对设备无需再次确认即可访问桌面、文件和终端，退出账号后仍有效。请只与信任的设备配对。要撤销授权，请在设备信息底部取消局域网配对。关闭发现不会撤销已有授权。

### 跨网络连接

先[部署服务器](#自建服务器)，然后在每台设备的 OpenRemote 里填写服务器地址，登录同一个账号。你的电脑会出现在设备列表中。

## 自建服务器

服务器负责账号、设备列表和信令。TURN 中继单独运行，只在无法直连时转发流量。

只允许直连时，在 `.env` 设置 `DISABLE_RELAY=true` 或使用 `-disable-relay`。服务器不再签发 TURN 凭证，STUN 照常使用。无法直连时，客户端会提示服务器没有开启中转。此选项不能和 `-relay-only` 同时使用。

你需要一台装有 Docker 的 Linux 主机、一个公网 IPv4 地址，以及两个指向该地址的域名，分别用于服务器和中继。

```sh
git clone https://github.com/pepedd864/open-remote.git
cd open-remote/deploy
cp .env.example .env

docker build -t open-remote ..
# 将下一条命令运行两次，为两个密钥分别生成不同的值
docker run --rm open-remote generate-secret
```

编辑 `.env`，填写域名、公网 IP、两个密钥，以及用来发送账号验证邮件的 SMTP 配置。然后启动服务：

```sh
docker compose up -d --build
```

在 `deploy/.env` 中自定义端口，并在安全组和防火墙放行对应端口。下表为默认值。

| 端口 | 协议 | 用途 |
| --- | --- | --- |
| `HTTP_PORT` 80、`HTTPS_PORT` 443 | TCP | HTTPS 和证书 |
| `TURN_PORT` 3478 | TCP 和 UDP | STUN / TURN |
| `RELAY_MIN_PORT`–`RELAY_MAX_PORT` 49160–49259 | UDP | 中继流量 |

域名变量只填域名。若使用非标准 HTTPS 端口，请在客户端地址中注明。Caddy 默认自动签发和续期证书需要公网 TCP 80 或 443 至少一个能到达对应的验证端口。缩小 UDP 范围会减少可同时分配的中继端口，范围内不要包含 `TURN_PORT`。

管理后台地址为 `https://<你的域名>/admin`。请在 `OPENREMOTE_ADMIN_EMAILS` 中填写管理员邮箱。管理员需要先在应用里开启两步验证。

从旧版服务器升级时请注意：配置项现在统一使用 `OPENREMOTE_` 前缀，旧名称不再生效。请对照 [`.env.example`](deploy/.env.example) 改名，保留原值。

服务器会记录登录和连接的来源 IP，审计记录默认保留 90 天。如果你为其他人提供服务，请事先告知。

账号设备的壁纸缩略图上传默认关闭。管理员在告知用户并取得授权后，可在 `/admin` →「配置」中开启。关闭后，服务器忽略新上传，已有缩略图仍可读取或删除。客户端只有在服务器明确允许时才会为账号上传读取壁纸。局域网配对设备之间的缩略图共享独立于此设置。

### 可选的 NGINX 反向代理

如果已有 NGINX 处理 HTTPS，请在 `deploy` 目录执行以下命令，替代上面的独立启动命令。先在 `.env` 中将 `SIGNAL_PORT` 设为本机空闲端口。覆盖配置会停用 Caddy，仅在回环地址发布信令服务。TURN 和中继端口仍需单独放行。

```sh
cp -n open-remote.nginx.conf.template open-remote.nginx.conf
docker compose -f compose.yaml -f compose.nginx.yaml up -d --build
```

编辑模板的本地副本。将所有 `__SIGNAL_PORT__` 替换为 `.env` 中的端口，将所有 `__PREFIX__` 替换为自定义路径，不含首尾斜杠。每段可用英文字母、数字、下划线和短横线。在 HTTPS 的 `server` 块中引入该文件。NGINX 需包含 `http_sub_module` 模块。执行 `nginx -t` 检查通过后再重载。

在原生客户端填写包含前缀的完整 HTTPS 地址，管理后台地址在其后追加 `/admin`。模板支持内置管理和扫码授权页面，不包含可选的 Flutter 网页客户端。

### 可选的网页客户端

默认部署后，网站首页显示服务状态，`/admin` 管理后台可独立使用。要让用户在浏览器中远控，先在已安装 Flutter 的机器上，从仓库根目录构建网页客户端。

```sh
./scripts/fetch-fonts.sh
(cd apps/openremote && flutter pub get --enforce-lockfile)
./scripts/build-web.sh
test -s .build/web/index.html
```

如果在其他机器上构建，请把 `.build/web/` 的内容复制到 Docker 主机上仓库的同一目录。在 [deploy/compose.yaml](deploy/compose.yaml) 中，分别向 `signal` 的 `command` 和 `volumes` 添加标有 `+` 的两行。保留原有参数和账号数据卷，勿复制差异标记。

```diff
       - -account-dir=/var/lib/open-remote/accounts
+      - -flutter-web-dir=/srv/openremote/web
       - -relay-video-kbps=${RELAY_VIDEO_KBPS:-0}
@@
     volumes:
       - account_data:/var/lib/open-remote
+      - ../.build/web:/srv/openremote/web:ro
     restart: unless-stopped
```

```sh
cd deploy
docker compose config --quiet
docker compose up -d --build
```

打开 `https://<你的域名>/`，确认出现客户端界面。网页端会自动使用当前服务器。若服务启动失败，请检查宿主机的 `.build/web/index.html` 是否已挂载到容器内的 `/srv/openremote/web/index.html` 并可读取。

## 安全

- 画面和数据通过 WebRTC 传输，两台设备之间使用 DTLS 和 SRTP 加密。中继只转发加密后的数据包。
- 使用账号连接时，两台设备通过信令服务器建立信任。请只使用你信任的人运行的服务器。
- 升级后保留已有配对和账号绑定，原逐次确认开关不再生效。请检查两份列表，分别撤销不再信任的设备。账号免确认需要同时升级服务端和被控端。

如果怀疑存在安全漏洞，请按 [SECURITY.md](SECURITY.md) 的说明私下报告。

## 命令行

桌面应用自带 `open-remote` 命令。macOS 和 Windows 请先在「设置 → 通用 → 命令行工具」中启用，再打开新终端。安装 Linux 桌面包后可直接使用 `/opt/openremote/open-remote`。

```sh
open-remote ctl devices
open-remote ctl connect "Mac mini"
open-remote ctl screenshot -o screen.png
open-remote ctl disconnect
```

运行 `open-remote ctl -h` 查看全部命令。使用时应用需要处于运行状态。

## 工作原理

```mermaid
flowchart LR
  V[主控设备] <-->|信令| S[你的服务器]
  S <-->|信令| H[被控电脑]
  V <==>|WebRTC 直连| H
  V <-.->|无法直连时| R[TURN 中继]
  R <-.-> H
```

在局域网内，已配对的设备直接交换信令，不经过服务器和中继。

客户端使用 Flutter 编写，屏幕采集、编码、渲染和输入由 Swift、C++ 和 Kotlin 原生代码实现。传输层和服务端使用 Go，基于 [Pion WebRTC](https://github.com/pion/webrtc)。

| 路径 | 内容 |
| --- | --- |
| [`apps/openremote`](apps/openremote) | 各平台客户端 |
| [`packages/openremote_native`](packages/openremote_native) | 原生采集、编解码、渲染和输入 |
| [`packages/openremote_ui`](packages/openremote_ui) | 设计系统和共用组件 |
| [`packages/openremote_client`](packages/openremote_client) | 服务端 API 的 Dart 客户端 |
| [`cmd`](cmd)、[`internal`](internal) | Go 服务端、中继、传输和命令行 |
| [`deploy`](deploy) | Docker Compose 和 Linux 服务示例 |

## 从源码构建

请先安装 [Go](https://go.dev/dl/)（版本见 [`go.mod`](go.mod)）、[Flutter](https://docs.flutter.dev/get-started/install)（Dart 版本见 [`pubspec.yaml`](apps/openremote/pubspec.yaml)）和对应平台的原生工具链。

启动本地服务器，地址为 `http://127.0.0.1:8080`：

```sh
go run ./cmd/open-remote signal -account-dir .build/accounts
```

以 macOS 为例，在另一个终端中从仓库根目录运行客户端。

```sh
./scripts/fetch-fonts.sh
cd apps/openremote
flutter pub get --enforce-lockfile
flutter run -d macos
```

**Windows x64** 的远控会话依赖独立的 Go 传输程序。在 Windows 上先从仓库根目录运行 `go build -o .build/open-remote-windows.exe ./cmd/open-remote`，再进入 `apps/openremote` 运行 `flutter run -d windows`。

Windows 和 Linux 的 FFmpeg SDK、移动端核心库、网页构建和测试环境详见[分平台构建指南](docs/BUILD.zh-CN.md)。准备好字体与依赖后，在仓库根目录运行 `go test ./...` 和 `./scripts/test-packages.sh`，再到 `apps/openremote` 运行 `flutter test --no-pub`。

## 参与贡献

欢迎报告问题、提出建议和提交 PR。开始前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。改动较大时，请先开 Issue 讨论方案。

报告问题时，请写明两端的应用版本和操作系统，并去掉截图和日志里的设备 ID、验证码和私人内容。

## 许可证

OpenRemote 的原创部分采用 [GNU 通用公共许可证第 3 版](LICENSE)（GPL-3.0-only），允许个人和商业使用、修改及分发。此前按其他许可取得的版本仍适用当时的条款。

分发时请保留版权和 [NOTICE](NOTICE) 中的作者署名。分发修改版时，请标明修改及日期，并按 GPLv3 许可整个受覆盖作品。分发二进制文件时，须按第 6 条提供与实际构建匹配的完整对应源码。仅通过网络与用户交互、未向用户传送程序副本时，不会仅因此触发源码提供义务。向浏览器发送的客户端代码需单独判断。详见[再分发检查清单](docs/open-source-release.md)。

第三方组件沿用各自的许可证，见 [THIRD_PARTY.md](THIRD_PARTY.md)。
