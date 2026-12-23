<p align="center">
  <img src="packages/openremote_ui/assets/brand/mark.png" width="88" alt="OpenRemote logo">
</p>

<h1 align="center">OpenRemote</h1>

<p align="center">
  Control your computers from anywhere. Pair directly on your local network, or run your own server.
</p>

<p align="center">
  <a href="https://github.com/pepedd864/open-remote-releases/releases/latest"><img src="https://img.shields.io/github/v/release/pepedd864/open-remote-releases?label=release" alt="Latest release"></a>
  <a href="https://github.com/pepedd864/open-remote/actions/workflows/ci.yml"><img src="https://github.com/pepedd864/open-remote/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--only-blue" alt="License: GPL-3.0-only"></a>
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <a href="https://github.com/pepedd864/open-remote-releases/releases/latest">Download</a> ·
  <a href="#getting-started">Getting started</a> ·
  <a href="#self-hosting">Self-hosting</a> ·
  <a href="#building-from-source">Building</a> ·
  <a href="#contributing">Contributing</a>
</p>

![A device page with one-click desktop access, tools and quick launch](assets/screenshots/zh/desktop-device.webp)

OpenRemote is an open-source remote desktop for macOS, Windows, Linux, Android, iOS and the web. Two devices on the same network can pair and connect without an account or a server. To reach your computers from elsewhere, host the server yourself.

> [!NOTE]
> OpenRemote is under active development and has not reached 1.0. Update both devices together where you can. The interface is available in English and Chinese. The screenshots currently show the Chinese version.

## Features

**Remote desktop**

- Native screen capture with hardware encoding and decoding. H.264, H.265 and AV1 are negotiated according to what both devices support.
- Direct connections whenever the network allows, with automatic fallback to your relay.
- Multiple monitors, separate windows for individual remote apps, and virtual displays for computers without a screen.
- System audio, clipboard sync and remote microphone.

**Beyond the desktop**

- File transfer between your devices.
- Remote terminal sessions that keep running after you disconnect.
- Port mapping to reach services on a remote machine.
- Remote assistance with a device ID and verification code.
- Use another device as a wireless second display.

**Made for phones and tablets**

- Direct touch or pointer mode, with an on-screen mouse and keyboard.
- Custom key layouts, including a WASD preset for games.
- External keyboard and mouse support.

**Under your control**

- Paired LAN devices and verified devices bound to the same account can connect without a prompt. Remote assistance still requires approval.
- Hide the remote screen while you work and lock it when you leave.
- Self-hosted accounts, signaling and relay, with a web admin console.

Available features depend on the two platforms involved. See [Platform support](#platform-support).

## Screenshots

<table>
  <tr>
    <td width="50%"><img src="assets/screenshots/zh/desktop-lan-pairing.webp" alt="Pairing with a nearby device on the local network"></td>
    <td width="50%"><img src="assets/screenshots/zh/windows-assistance.webp" alt="Remote assistance with a device ID and verification code"></td>
  </tr>
  <tr>
    <td align="center">macOS · LAN pairing</td>
    <td align="center">Windows · Remote assistance</td>
  </tr>
</table>

<table>
  <tr>
    <td width="25%"><img src="assets/screenshots/zh/ios-devices.webp" alt="Device list on iPhone"></td>
    <td width="25%"><img src="assets/screenshots/zh/ios-session-menu.webp" alt="Session menu on iPhone"></td>
    <td width="25%"><img src="assets/screenshots/zh/ios-game-keys.webp" alt="WASD game keys on iPhone"></td>
    <td width="25%"><img src="assets/screenshots/zh/ios-key-editor.webp" alt="Key layout editor on iPhone"></td>
  </tr>
  <tr>
    <td align="center">Devices</td>
    <td align="center">Session menu</td>
    <td align="center">Game keys</td>
    <td align="center">Layout editor</td>
  </tr>
</table>

![Android in landscape with the WASD layout and mouse controls](assets/screenshots/zh/android-game-keys.webp)

<sub>Desktop windows were captured on macOS and Windows hardware. The four portrait shots show the app in the iOS Simulator. The landscape shot shows it in the Android Emulator. Devices are examples, and session screens use the built-in offline demo.</sub>

## Platform support

| Platform | Control other devices | Be controlled | Package |
| --- | :---: | :---: | --- |
| macOS 12 or later | ✅ | ✅ | Apple silicon |
| Windows | ✅ | ✅ | x64 |
| Linux | ✅ | ✅ X11 only | x64 `.deb` |
| Android 7.0 or later | ✅ | — | APK |
| iOS / iPadOS 15 or later | ✅ | — | Unsigned IPA, requires your own signing |
| Web | ✅ | — | Served by your own server |

Linux is the newest desktop platform and has had less testing than macOS and Windows.

## Getting started

### Install

Download the package for your platform from [Releases](https://github.com/pepedd864/open-remote-releases/releases/latest). On macOS, you can also use Homebrew:

```sh
brew tap pepedd864/open-remote https://github.com/pepedd864/open-remote-releases.git
brew install --cask open-remote
```

### Connect on your local network

No account or server is needed.

1. Open OpenRemote on both devices and allow local network access.
2. Choose **LAN pairing** and select the computer you want to control. On Linux, or if the computer is not listed, enter its address manually.
3. Check that both devices show the same six digits, then confirm on each.
4. On the computer being controlled, grant the screen recording and input permissions requested by the system.

Pairing grants desktop, file and terminal access without further approval, even after signing out. Only pair devices you trust. To revoke access, open device information and unpair at the bottom. Disabling discovery keeps existing pairings.

### Connect from anywhere

[Set up a server](#self-hosting), enter its address in OpenRemote on each device and sign in to the same account. Your computers then appear in the device list.

## Self-hosting

The server handles accounts, the device list and signaling. A separate TURN relay carries traffic only when a direct connection is not possible.

For direct connections only, set `DISABLE_RELAY=true` in `.env` or pass `-disable-relay`. STUN stays available. The server stops issuing TURN credentials and tells the viewer when a direct connection fails. Do not combine this with `-relay-only`.

You need a Linux host with Docker, a public IPv4 address, and two domain names pointing to it: one for the server and one for the relay.

```sh
git clone https://github.com/pepedd864/open-remote.git
cd open-remote/deploy
cp .env.example .env

docker build -t open-remote ..
# Run the next command twice, once per secret.
docker run --rm open-remote generate-secret
```

Edit `.env` with your domains, public IP address, the two secrets, and SMTP settings for account verification emails. Then start the services:

```sh
docker compose up -d --build
```

Configure ports in `deploy/.env` and allow the selected ports in your cloud security group and firewall. Defaults are shown below.

| Port | Protocol | Used for |
| --- | --- | --- |
| `HTTP_PORT` 80, `HTTPS_PORT` 443 | TCP | HTTPS and certificates |
| `TURN_PORT` 3478 | TCP and UDP | STUN / TURN |
| `RELAY_MIN_PORT`–`RELAY_MAX_PORT` 49160–49259 | UDP | Relayed traffic |

Keep port numbers out of domain variables. Include any nonstandard HTTPS port in the client URL. For automatic certificate issuance and renewal, route public TCP 80 or 443 to the corresponding Caddy challenge listener. Smaller UDP ranges limit simultaneous relay allocations. Exclude `TURN_PORT` from the range.

The admin console is at `https://<your-domain>/admin`. List administrator emails in `OPENREMOTE_ADMIN_EMAILS`. Administrators must turn on two-step verification in the app first.

Upgrading from an older server? Settings now use the `OPENREMOTE_` prefix and the old names are no longer read. Rename them to match [`.env.example`](deploy/.env.example) and keep their values.

The server records source IP addresses for sign-ins and connections. Audit records are kept for 90 days by default. Tell your users about this if you run a server for other people.

Account wallpaper thumbnail uploads are off by default. Administrators can enable them under Settings in `/admin` after informing users and obtaining consent. When disabled, the server ignores new uploads. Existing thumbnails can still be viewed or deleted. The client only reads wallpaper for account uploads when the server explicitly allows it. Thumbnail sharing between paired LAN devices is independent of this setting.

### Optional NGINX reverse proxy

If NGINX already handles HTTPS, use the following commands in `deploy` instead of the standalone startup command. Set `SIGNAL_PORT` in `.env` to a free local port. The override disables Caddy and publishes the signaling service on loopback only. TURN and relay ports still need direct network access.

```sh
cp -n open-remote.nginx.conf.template open-remote.nginx.conf
docker compose -f compose.yaml -f compose.nginx.yaml up -d --build
```

Edit the local copy of the template. Replace every `__SIGNAL_PORT__` with the port from `.env` and every `__PREFIX__` with your path, without leading or trailing slashes. Use letters A–Z, a–z, digits, underscores or hyphens in each segment. Include the file in the HTTPS `server` block. NGINX needs the `http_sub_module` module. Run `nginx -t` before reloading.

Enter the full HTTPS URL including the prefix in the native client. Append `/admin` for the console. This template supports the built-in admin and QR authorization pages. It does not cover the optional Flutter web client.

### Optional web client

By default the server shows a status page at `/`. The admin console at `/admin` works independently. To serve the browser client, run these commands from the repository root with Flutter installed.

```sh
./scripts/fetch-fonts.sh
(cd apps/openremote && flutter pub get --enforce-lockfile)
./scripts/build-web.sh
test -s .build/web/index.html
```

If you build elsewhere, copy the contents of `.build/web/` into the same directory on the Docker host. In [deploy/compose.yaml](deploy/compose.yaml), add the two lines marked `+` to the existing `signal` command and volumes. Omit the diff markers and keep the existing options and account volume.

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

Open `https://<your-domain>/` and check that the client loads. It uses the same server automatically. If startup fails, check that the container can read `.build/web/index.html` through the mount at `/srv/openremote/web/index.html`.

## Security

- Media and data travel over WebRTC, encrypted with DTLS and SRTP between the two devices. The relay forwards encrypted packets.
- For account connections, the signaling server helps the devices establish trust. Only use a server run by someone you trust.
- Upgrading keeps existing pairings and account bindings and retires per-connection prompts for trusted devices. Review both lists and revoke each access path separately. Account access without a prompt requires an updated server and host.

Please report suspected vulnerabilities privately, as described in [SECURITY.md](SECURITY.md).

## Command line

The desktop app includes the `open-remote` command. On macOS and Windows, enable it in **Settings → General → Command-line tool**, then open a new terminal. On Linux, use `/opt/openremote/open-remote` for the installed desktop package.

```sh
open-remote ctl devices
open-remote ctl connect "Mac mini"
open-remote ctl screenshot -o screen.png
open-remote ctl disconnect
```

Run `open-remote ctl -h` for the full list. The app must be running.

## How it works

```mermaid
flowchart LR
  V[Controlling device] <-->|Signaling| S[Your server]
  S <-->|Signaling| H[Controlled computer]
  V <==>|Direct WebRTC connection| H
  V <-.->|Fallback| R[TURN relay]
  R <-.-> H
```

On a local network, paired devices exchange signaling directly and need neither the server nor the relay.

The apps are built with Flutter, using native Swift, C++ and Kotlin code for capture, encoding, rendering and input. The transport and server are written in Go on top of [Pion WebRTC](https://github.com/pion/webrtc).

| Path | Contents |
| --- | --- |
| [`apps/openremote`](apps/openremote) | Client app for all platforms |
| [`packages/openremote_native`](packages/openremote_native) | Native capture, codecs, rendering and input |
| [`packages/openremote_ui`](packages/openremote_ui) | Design system and shared components |
| [`packages/openremote_client`](packages/openremote_client) | Dart client for the server API |
| [`cmd`](cmd), [`internal`](internal) | Go server, relay, transport and command line |
| [`deploy`](deploy) | Docker Compose and Linux service examples |

## Building from source

Install [Go](https://go.dev/dl/) (version in [`go.mod`](go.mod)), [Flutter](https://docs.flutter.dev/get-started/install) (Dart version in [`pubspec.yaml`](apps/openremote/pubspec.yaml)) and your platform's native toolchain.

Start a local server at `http://127.0.0.1:8080`:

```sh
go run ./cmd/open-remote signal -account-dir .build/accounts
```

For the macOS client, open another terminal at the repository root.

```sh
./scripts/fetch-fonts.sh
cd apps/openremote
flutter pub get --enforce-lockfile
flutter run -d macos
```

**Windows x64** requires a separate Go helper for remote sessions. Run `go build -o .build/open-remote-windows.exe ./cmd/open-remote` from the repository root on Windows before `flutter run -d windows` in `apps/openremote`.

See the [platform build guide](docs/BUILD.md) for Windows and Linux FFmpeg SDKs, mobile core libraries, web builds and test setup. After fetching fonts and dependencies, run `go test ./...` and `./scripts/test-packages.sh` from the root, then `flutter test --no-pub` from `apps/openremote`.

## Contributing

Bug reports, feature ideas and pull requests are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) before you start. For larger changes, open an issue first so the approach can be discussed.

When reporting a bug, include the app version and operating system of both devices. Remove device IDs, codes and private content from screenshots and logs.

## License

The original portions of OpenRemote are licensed under the [GNU General Public License, version 3 only](LICENSE) (GPL-3.0-only). Commercial use, modification and redistribution are permitted. Earlier copies retain the terms under which they were received.

Preserve copyright notices and the author attribution specified in [NOTICE](NOTICE). When distributing a modified version, mark changes and dates and license the entire covered work under GPLv3. When distributing binaries, provide complete Corresponding Source for the actual build under section 6. Network interaction alone, without transfer of a copy, does not trigger this requirement. Assess code delivered to browsers separately. See the [redistribution checklist](docs/open-source-release.md).

Third-party components keep their own licenses. See [THIRD_PARTY.md](THIRD_PARTY.md).
