// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'linux_stub.dart' if (dart.library.io) 'linux_remote.dart' as desktop;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Remote sessions (macOS, Windows). The bundled `open-remote` helper does the WebRTC
/// transport; the plugin decodes the remote screen into a texture (viewer)
/// or captures this screen and replays input (host).
///
/// Events are maps with a `kind`; both sessions end with `ended`.
abstract final class ORRemote {
  static bool get microphoneSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  static Future<List<({String uid, String name})>> microphoneInputs() async {
    if (!microphoneSupported) return [];
    try {
      final devices = await _channel.invokeListMethod<Object?>('microphoneInputs');
      return [
        for (final device in devices ?? const [])
          if (device case {'uid': final String uid, 'name': final String name})
            (uid: uid, name: name),
      ];
    } on MissingPluginException {
      return [];
    } on PlatformException {
      return [];
    }
  }

  static Future<String?> hostMicrophoneSetupIssue() async {
    if (!supported) return null;
    try {
      return await _channel.invokeMethod<String>('hostMicrophoneSetupIssue');
    } on MissingPluginException {
      return null;
    }
  }

  static Future<String?> installHostMicrophone() async {
    try {
      await _channel.invokeMethod<void>('installHostMicrophone');
      return null;
    } on PlatformException catch (error) {
      return error.code;
    } on MissingPluginException {
      return 'virtual-device-install-failed';
    }
  }

  static final _channel = desktop.remoteChannel();
  static final _viewers = <String, StreamController<Map<String, Object?>>>{};
  static final _hosts = <String, StreamController<Map<String, Object?>>>{};
  static bool _listening = false;

  /// Whether this Flutter app implements local hosting on this device platform.
  static bool supportsHostPlatform(String platform) =>
      platform == 'macos' || platform == 'windows' || platform == 'linux';

  /// Whether a remote device of this platform can host incoming desktop sessions
  /// (includes standalone Linux hosts controlled by Mac/Windows/mobile clients).
  static bool supportsRemoteHostPlatform(String platform) =>
      supportsHostPlatform(platform);

  /// Whether this client can host incoming remote sessions.
  static bool get supported =>
      !kIsWeb && supportsHostPlatform(defaultTargetPlatform.name.toLowerCase());

  /// Platforms that can view and control remote devices (macOS, Windows, iOS, Android).
  static bool get viewerSupported =>
      supported ||
      (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.iOS ||
              defaultTargetPlatform == TargetPlatform.android));

  static void _listen() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments;
      if (args is! Map) return;
      final id = args['id'] as String?;
      final event = (args['event'] as Map?)?.cast<String, Object?>();
      if (id == null || event == null) return;
      final target = switch (call.method) {
        'viewerEvent' => _viewers,
        'hostEvent' => _hosts,
        _ => null,
      };
      final controller = target?[id];
      if (controller == null) return;
      controller.add(event);
      if (event['kind'] == 'ended') {
        target!.remove(id);
        await controller.close();
      }
    });
  }

  /// Whether the helper is bundled, and whether this Mac can host
  /// (macOS 12.3+, ScreenCaptureKit).
  static Future<({bool helper, bool host})> available() async {
    if (!viewerSupported) return (helper: false, host: false);
    try {
      final m = await _channel.invokeMapMethod<String, Object?>('available');
      return (helper: m?['helper'] == true, host: m?['host'] == true);
    } on MissingPluginException {
      return (helper: false, host: false);
    }
  }

  /// Screen Recording, Accessibility and (on macOS) Full Disk Access, needed
  /// to be controlled without system prompts blocking remote file access.
  /// [screenPending]: Screen Recording was switched on but applies only
  /// after the app reopens.
  static Future<({bool screen, bool input, bool fullDisk, bool screenPending})>
  hostPermissions() async {
    const none = (
      screen: false,
      input: false,
      fullDisk: false,
      screenPending: false,
    );
    if (!supported) return none;
    try {
      final m = await _channel.invokeMapMethod<String, Object?>(
        'hostPermissions',
      );
      if (m == null) return none;
      return (
        screen: m['screen'] == true,
        input: m['input'] == true,
        fullDisk: m['fullDisk'] != false,
        screenPending: m['screenPending'] == true,
      );
    } on MissingPluginException {
      return none;
    }
  }

  /// Opens System Settings at Screen Recording ([screen]), Full Disk Access
  /// ([fullDisk]) or Accessibility, with OpenRemote ready to toggle on.
  static Future<void> openPermissionSettings({
    bool screen = false,
    bool fullDisk = false,
  }) async {
    if (!supported) return;
    final pane = fullDisk ? 'fullDisk' : (screen ? 'screen' : 'input');
    try {
      await _channel.invokeMethod<void>('openPermissionSettings', {
        'pane': pane,
      });
    } on MissingPluginException {
      // Nothing to open.
    }
  }

  /// Opens the host operating system's display settings.
  static Future<bool> openDisplaySettings() async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>('openDisplaySettings') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Quits and reopens the app (Screen Recording applies from the next
  /// launch).
  static Future<void> relaunch() async {
    if (!supported) return;
    try {
      await _channel.invokeMethod<void>('relaunch');
    } on MissingPluginException {
      // Not available.
    }
  }

  /// Windows: the OpenRemote service, which lets sessions see and control the
  /// lock screen, the sign-in screen and UAC prompts, and whether its
  /// virtual display driver is installed ([virtualDisplay]). Null elsewhere.
  static Future<({bool installed, bool running, bool virtualDisplay, bool needsUpdate, bool pathChanged})?>
  hostService() async {
    if (!supported || defaultTargetPlatform != TargetPlatform.windows) {
      return null;
    }
    try {
      final m = await _channel.invokeMapMethod<String, Object?>('hostService');
      if (m?['supported'] != true) return null;
      return (
        installed: m?['installed'] == true,
        running: m?['running'] == true,
        virtualDisplay: m?['virtualDisplay'] == true,
        needsUpdate: m?['needsUpdate'] == true,
        pathChanged: m?['pathChanged'] == true,
      );
    } on MissingPluginException {
      return null;
    }
  }

  /// Installs (or removes) the OpenRemote service, or with [virtualDisplay] its
  /// virtual display driver; Windows asks the user to approve. Returns
  /// whether it worked.
  static Future<bool> installHostService({
    bool uninstall = false,
    bool virtualDisplay = false,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('installHostService', {
            'uninstall': uninstall,
            'virtualDisplay': virtualDisplay,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  /// macOS unified child window: sends a remote input event directly to the
  /// owning viewer session via `NativeVideoRegistry` (zero cross-engine Dart IPC).
  static void sendStreamInput(String token, Map<String, Object?> input) {
    if (token.isEmpty) return;
    unawaited(
      _channel
          .invokeMethod<void>('streamInput', {'token': token, 'input': input})
          .catchError(
            (Object _) {},
            test: (e) => e is MissingPluginException || e is PlatformException,
          ),
    );
  }

  /// macOS unified child window: reports logical viewport metrics for a stream.
  static void reportStreamMetrics(
    String token, {
    required double width,
    required double height,
    required double scale,
  }) {
    if (token.isEmpty || width <= 0 || height <= 0) return;
    unawaited(
      _channel
          .invokeMethod<void>('streamMetrics', {
            'token': token,
            'width': width,
            'height': height,
            'scale': scale,
          })
          .catchError(
            (Object _) {},
            test: (e) => e is MissingPluginException || e is PlatformException,
          ),
    );
  }

  /// macOS unified child window: binds this Flutter engine's `NSWindow` to
  /// [token] in `NativeVideoRegistry` for diagnostics and close recovery.
  static Future<bool> attachStreamWindow(String token) async {
    if (token.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>('streamAttachWindow', {
            'token': token,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// macOS unified child window: unbinds this window from [token] before a
  /// host-initiated close so native close recovery does not emit user_close.
  static Future<void> detachStreamWindow(String token) async {
    if (token.isEmpty) return;
    try {
      await _channel.invokeMethod<void>('streamDetachWindow', {'token': token});
    } on MissingPluginException {
      // Ignore on unsupported platforms or teardown.
    } on PlatformException {
      // Ignore on teardown.
    }
  }

  /// macOS unified child window: returns true if the pointer was dropped over
  /// the main session window's top tab strip (drag-to-dock).
  static Future<bool> checkStreamDockDrop(String token) async {
    if (token.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>('streamCheckDockDrop', {
            'token': token,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// macOS unified child window: enables or disables live remote cursor sync
  /// while the pointer hovers over the video viewport.
  static void setStreamCursorActive(String token, {required bool active}) {
    if (token.isEmpty) return;
    unawaited(
      _channel
          .invokeMethod<void>('streamCursorActive', {
            'token': token,
            'active': active,
          })
          .catchError(
            (Object _) {},
            test: (e) => e is MissingPluginException || e is PlatformException,
          ),
    );
  }

  /// macOS unified child window: resizes the current window to fit a remote
  /// content area while anchoring its top-left corner.
  static Future<void> resizeStreamWindow({
    required double width,
    required double height,
    double barHeight = 46,
  }) async {
    try {
      await _channel.invokeMethod<void>('streamResizeWindow', {
        'width': width,
        'height': height,
        'barHeight': barHeight,
      });
    } on MissingPluginException {
      // Ignore on unsupported platforms.
    } on PlatformException {
      // Ignore on unsupported platforms.
    }
  }
}

/// An outgoing session to [target]. Show [textureId] with a `Texture`.
class ORRemoteViewer {
  ORRemoteViewer._(
    this.id,
    this.textureId,
    this.events,
    this.nativeVideo,
    this.unifiedDetachedWindows,
  );

  final String id;
  final int textureId;

  /// macOS: show the `openremote_native/native-video` platform view instead of
  /// the texture, until `native-display-unavailable`.
  final bool nativeVideo;

  /// macOS: true when detached displays and remote application windows render
  /// inside unified Flutter child windows instead of legacy native AppKit shells.
  final bool unifiedDetachedWindows;

  /// `state` (connecting/waiting/connected/recovering), `accepted` (mode,
  /// audio, clipboard), `video-size` (width, height), `route`, `clipboard`,
  /// `error` (error), `ended`.
  final Stream<Map<String, Object?>> events;

  /// Best effort, without a device ID, account token or session request.
  static Future<void> prepareInitial(String server) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await ORRemote._channel.invokeMethod<void>('viewerPrepareInitial', {'server': server});
    } on MissingPluginException {
      // Older hosts connect normally.
    } on PlatformException {
      // Preparation must never prevent opening the device.
    }
  }

  /// Throws [PlatformException] (`helper_missing`, `start_failed`).
  static Future<ORRemoteViewer> start({
    required String server,
    required String token,
    required String source,
    String target = '',
    String? assistTarget,
    String? displayId,
    String? verifyCode,
    bool useFavoriteCode = false,
    bool saveFavoriteCode = false,
    String mode = 'control',
    String profile = 'high',
    bool relayOnly = false,
    bool observeStartup = false,
    bool observeStreamHealth = false,
    bool recovering = false,
    bool allowNativeVideo = false,
    bool? unifiedDetachedWindows,
  }) async {
    ORRemote._listen();
    final m = await ORRemote._channel.invokeMapMethod<String, Object?>(
      'viewerStart',
      {
        'server': server,
        'token': token,
        'source': source,
        'target': target,
        'assistTarget': ?assistTarget,
        'displayId': ?displayId,
        'verifyCode': ?verifyCode,
        'useFavoriteCode': useFavoriteCode,
        if (saveFavoriteCode) 'saveFavoriteCode': true,
        'mode': mode,
        'profile': profile,
        if (relayOnly) 'relayOnly': true,
        if (observeStartup) 'observeStartup': true,
        if (observeStreamHealth) 'observeStreamHealth': true,
        if (recovering) 'recovering': true,
        if (allowNativeVideo) 'allowNativeVideo': true,
        'unifiedDetachedWindows': ?unifiedDetachedWindows,
      },
    );
    final id = m!['id'] as String;
    final controller = StreamController<Map<String, Object?>>();
    ORRemote._viewers[id] = controller;
    return ORRemoteViewer._(
      id,
      (m['textureId'] as num).toInt(),
      controller.stream,
      m['nativeVideo'] == true,
      m['unifiedDetachedWindows'] == true,
    );
  }

  /// Where Windows' picture window goes, SDR and HDR alike, and what of
  /// Flutter's lies over it. Without [bounds] the texture shows the picture.
  /// Physical pixels relative to the native Flutter view.
  Future<void> setWindowsHdrViewport(Rect? bounds, [List<Rect> exclude = const []]) async {
    Map<String, int> coordinates(Rect rect) => {
      'left': rect.left.toInt(),
      'top': rect.top.toInt(),
      'right': rect.right.toInt(),
      'bottom': rect.bottom.toInt(),
    };
    try {
      await ORRemote._channel.invokeMethod<void>('viewerHdrViewport', {
        'id': id,
        if (bounds != null) ...coordinates(bounds),
        if (exclude.isNotEmpty) 'exclude': exclude.map(coordinates).toList(),
      });
    } on MissingPluginException {
      // A stopped session may already have detached its platform channel.
    } on PlatformException {
      // Presentation failures are reported by the native session.
    }
  }

  void _fire(String method, Map<String, Object?> args) => unawaited(
    ORRemote._channel
        .invokeMethod<void>(method, args)
        .catchError(
          (Object _) {},
          test: (e) => e is MissingPluginException || e is PlatformException,
        ),
  );

  /// A `hostio.Input`: move/click/wheel with x, y in 0…1 of the remote
  /// screen; key with a `KeyboardEvent.code` name; text; release.
  void input(Map<String, Object?> input) =>
      _fire('viewerInput', {'id': id, 'input': input});

  /// Smooth playback (macOS, iOS, Windows, Android): show every decoded frame in order, one per
  /// display refresh, instead of only the newest; a little more latency when
  /// frames bunch up. Other platforms ignore it.
  Future<void> setSmooth(bool on) async {
    try {
      await ORRemote._channel.invokeMethod<void>('viewerSmooth', {'id': id, 'on': on});
    } on MissingPluginException {
      // not implemented on this platform
    } on PlatformException {
      // not implemented on this platform
    }
  }

  void move(double x, double y) => input({'kind': 'move', 'x': x, 'y': y});
  void moveRelative(int dx, int dy) => input({
    'kind': 'move-relative',
    'dx': dx.clamp(-1200, 1200),
    'dy': dy.clamp(-1200, 1200),
  });

  void click(double x, double y, int button, bool down, {bool atPointer = false}) =>
      input({'kind': 'click', 'x': x, 'y': y, 'button': button, 'down': down, if (atPointer) 'atPointer': true});

  void wheel(double x, double y, int dx, int dy, {bool atPointer = false}) =>
      input({'kind': 'wheel', 'x': x, 'y': y, 'dx': dx, 'dy': dy, if (atPointer) 'atPointer': true});

  void key(String code, bool down) =>
      input({'kind': 'key', 'key': code, 'down': down});
  void text(String value) => input({'kind': 'text', 'text': value});
  void releaseAll() => input({'kind': 'release'});

  /// Ctrl+Alt+Del on a Windows remote (its OpenRemote service calls SendSAS;
  /// the remote lists 'sas' in its session `supports` when it can).
  void sendSas() => input({'kind': 'sas'});

  /// [show]: the remote draws its cursor into the picture (被控端鼠标);
  /// otherwise it leaves it out and we show ours (主控端鼠标).
  void showRemoteCursor(bool show) => input({'kind': 'cursor', 'down': show});

  /// Subscribes to the host's independent cursor images and positions.
  void streamRemoteCursor(bool enabled) =>
      _quality({'kind': 'cursor-stream', 'enabled': enabled});

  Future<void> requestClipboard(Map<String, Object?> clip) =>
      ORRemote._channel.invokeMethod<void>('viewerClipboard', {
        'id': id,
        'clip': clip,
      });

  static Future<String?> localClipboardRevision() =>
      ORRemote._channel.invokeMethod<String>('localClipboardRevision');

  static Future<Map<String, Object?>?> localClipboardRead() =>
      ORRemote._channel.invokeMapMethod<String, Object?>('localClipboardRead');

  static Future<String?> localClipboardWrite(Map<String, Object?> item) =>
      ORRemote._channel.invokeMethod<String>('localClipboardWrite', item);

  /// Caps the bitrate (bits/s: 0.5, 1, 2, 3.5, 5, 8, 10, 15, 20 or 30 M);
  /// answered by `quality-applied` / `quality-error`.
  void setBitrate(String id, int bitrate) =>
      _quality({'kind': 'quality-set', 'id': id, 'bitrate': bitrate});

  /// Fits the picture in [limitWidth]×[limitHeight] (1280×720, 1920×1080,
  /// 1280×800, 1920×1200, 2560×1600, 3840×2400, 7680×4320 = original) at
  /// [fps] (15/30/60/90/120/144/165/240); answered by `video-applied` /
  /// `video-error`.
  void setVideoFormat(String id, int limitWidth, int limitHeight, int fps, {bool fixedSize = false}) =>
      _quality({
        'kind': 'video-format-set',
        'id': id,
        'limitWidth': limitWidth,
        'limitHeight': limitHeight,
        'fps': fps,
        if (fixedSize) 'fixedSize': true,
      });

  /// Switches the session's encoding preference. Answered by
  /// `codec-applied` or `codec-error`.
  void setVideoCodec(String id, String codec) =>
      _quality({'kind': 'video-codec-set', 'id': id, 'codec': codec});

  /// Switches the remote screen to one of the modes it listed (`modes` in
  /// `quality-ready`); answered by `mode-applied` / `mode-error`.
  void setDisplayMode(String id, String mode) =>
      _quality({'kind': 'display-mode-set', 'id': id, 'mode': mode});

  void displayCommand(Map<String, Object> command) => _quality(command);

  void windowCommand(Map<String, Object?> command) => _quality(command);

  /// Changes the host's session settings: [privacy] 'off', 'black' or
  /// 'blur'; [lockOnEnd]; [muted] (the host's speakers, not ours);
  /// [restoreSound] at the end; [volume] 0–100 (null: leave it). Answered by
  /// `session-state` (session: the settings in effect) or `session-error`.
  void setSession(
    String id, {
    required String privacy,
    required bool lockOnEnd,
    required bool muted,
    required bool restoreSound,
    int? volume,
    bool virtualDisplay = false,
  }) => _quality({
    'kind': 'session-set',
    'id': id,
    'session': {
      'privacy': privacy,
      'lockOnEnd': lockOnEnd,
      'muted': muted,
      'restoreSound': restoreSound,
      'volume': volume ?? -1,
      'virtualDisplay': virtualDisplay,
    },
  });

  Future<void> launchApp(String requestId, String appId) =>
      ORRemote._channel.invokeMethod<void>('viewerLaunch', {
        'id': id,
        'requestId': requestId,
        'appId': appId,
      });

  Future<void> unlockRequest(Map<String, Object?> request) =>
      ORRemote._channel.invokeMethod<void>('viewerQuality', {
        'id': id,
        'command': {'kind': 'unlock-request', 'unlock': request},
      });

  void _quality(Map<String, Object?> command) =>
      _fire('viewerQuality', {'id': id, 'command': command});

  Future<void> setMicrophone(
    bool enabled, {
    String? inputUid,
    bool installDriver = false,
  }) => ORRemote._channel.invokeMethod<void>('viewerMicrophone', {
    'id': id,
    'enabled': enabled,
    'inputUid': ?inputUid,
    if (enabled && installDriver) 'installDriver': true,
  });

  void setMuted(bool muted) =>
      _fire('viewerMute', {'id': id, 'muted': muted});

  Future<bool> enterPictureInPicture({required double x, required double y, required double width, required double height}) async =>
    await ORRemote._channel.invokeMethod<bool>('viewerPictureInPicture', {
      'id': id, 'rect': {'x': x, 'y': y, 'width': width, 'height': height},
    }) == true;

  /// Captures the latest decoded remote frame as PNG bytes with its pixel size.
  /// When [slot] is 1..3, captures the latest decoded frame of that per-window stream.
  /// Throws [PlatformException] (`no_frame`, `no_session`) when unavailable.
  Future<({Uint8List png, int width, int height})> screenshot({int slot = 0}) async {
    final m = await ORRemote._channel.invokeMapMethod<String, Object?>(
      'viewerScreenshot',
      {'id': id, if (slot > 0) 'slot': slot},
    );
    final png = m?['png'];
    final width = m?['width'];
    final height = m?['height'];
    if (png is! Uint8List || width is! num || height is! num) {
      throw PlatformException(
        code: 'no_frame',
        message: 'No decoded frame yet',
      );
    }
    return (png: png, width: width.toInt(), height: height.toInt());
  }

  /// Geometry and titles of open local per-window remote windows.
  Future<List<Map<String, Object?>>> windowFrames() async {
    try {
      final list = await ORRemote._channel.invokeListMethod<Object?>(
        'viewerWindowFrames',
        {'id': id},
      );
      return [
        for (final item in list ?? const [])
          if (item is Map) item.cast<String, Object?>(),
      ];
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  Future<void> stop() =>
      ORRemote._channel.invokeMethod<void>('viewerStop', {'id': id});
}

/// A desktop agent serves successive requests until `ended`.
class ORRemoteHost {
  ORRemoteHost._(this.id, this.events);

  final String id;

  /// `online`, `request` (mode, name, platform), `connected` (mode),
  /// `error` (error: a message, `permission-screen` or `permission-input`),
  /// `session-ended` (still listening), `offline`, `ended`.
  final Stream<Map<String, Object?>> events;

  static Future<ORRemoteHost> start({
    required String server,
    required String token,
    required String device,
    required String name,
    bool privacy = false,
    bool lockOnEnd = false,
    Map<String, Object>? secondDisplay,
  }) async {
    ORRemote._listen();
    final id = await ORRemote._channel.invokeMethod<String>('hostStart', {
      'server': server,
      'token': token,
      'device': device,
      'name': name,
      // This device's own defaults (设置 › 安全): the privacy screen from
      // the start of every session, and locking when it ends. The viewer
      // can still change both during the session.
      'privacy': privacy,
      'lockOnEnd': lockOnEnd,
      'secondDisplay': ?secondDisplay,
    });
    final controller = StreamController<Map<String, Object?>>();
    ORRemote._hosts[id!] = controller;
    return ORRemoteHost._(id, controller.stream);
  }

  /// Answers the pending request with 'control', 'view' or 'deny'. Returns
  /// what was granted (control drops to view without Accessibility; any
  /// mode becomes deny without Screen Recording).
  Future<String> answer(
    String mode, {
    String? requestId,
    bool? privacy,
    bool? lockOnEnd,
  }) async =>
      await ORRemote._channel.invokeMethod<String>('hostAnswer', {
        'id': id,
        'requestId': ?requestId,
        'privacy': ?privacy,
        'lockOnEnd': ?lockOnEnd,
        'mode': mode,
      }) ??
      'deny';

  Future<bool> setSecondDisplayViewOnly(bool value) async =>
      await ORRemote._channel.invokeMethod<bool>('hostSecondDisplayViewOnly', {
        'id': id,
        'viewOnly': value,
      }) ??
      false;

  Future<void> endSession({String? requestId}) =>
      ORRemote._channel.invokeMethod<void>('hostEndSession', {
        'id': id,
        'requestId': ?requestId,
      });

  Future<void> stop() =>
      ORRemote._channel.invokeMethod<void>('hostStop', {'id': id});
}
