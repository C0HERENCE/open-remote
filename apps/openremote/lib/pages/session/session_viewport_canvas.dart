// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../../keyboard.dart';
import '../../remote_keys.dart';
import 'session_ipc_protocol.dart';
import 'session_hint.dart';

typedef StreamInputSender = void Function(String token, Map<String, Object?> input);

/// Remote video + direct native input surface rendered inside unified detached
/// child windows (`ViewportKind.display` and `ViewportKind.appWindow`).
///
/// On macOS, video frames are rendered zero-copy from the main session's decoded
/// `RemoteNativeVideo` via `openremote_native/native-video` (`NativeVideoRegistry`),
/// and pointer/scroll/keyboard input routes directly via [ORRemote.sendStreamInput]
/// with zero cross-engine Dart JSON IPC hops. Windows and Linux supply a shared
/// engine texture and send targeted input through their local session viewer.
class SessionViewportCanvas extends StatefulWidget {
  const SessionViewportCanvas({
    super.key,
    required this.shared,
    required this.viewport,
    this.keyboard,
    this.onMetrics,
    this.onLocalShortcut,
    this.onAppWindowFocus,
    this.nativeViewOverride,
    this.inputSenderOverride,
    this.fullScreen = false,
  });

  final SessionSharedState shared;
  final WindowViewportState viewport;
  final KeyboardSettings? keyboard;
  final void Function(double width, double height, double scale)? onMetrics;
  final ValueChanged<LocalShortcut>? onLocalShortcut;
  final VoidCallback? onAppWindowFocus;
  final Widget? nativeViewOverride;
  final StreamInputSender? inputSenderOverride;
  final bool fullScreen;

  @override
  State<SessionViewportCanvas> createState() => SessionViewportCanvasState();
}

class SessionViewportCanvasState extends State<SessionViewportCanvas>
    with WidgetsBindingObserver {
  final _focus = FocusNode(debugLabel: 'session viewport canvas');
  late final bool _ownsKeyboard = widget.keyboard == null;
  late final KeyboardSettings _keyboard = widget.keyboard ?? KeyboardSettings();
  late final KeyPipeline _keys = KeyPipeline(
    settings: _keyboard,
    viewerOs: switch (defaultTargetPlatform) {
      TargetPlatform.macOS => 'macos',
      TargetPlatform.windows => 'windows',
      TargetPlatform.linux => 'linux',
      _ => 'other',
    },
    hostOs: widget.shared.remotePlatform,
  );

  int _buttons = 0;
  Offset _last = Offset.zero;
  Size _box = Size.zero;
  double _dpr = 1.0;
  bool _pointerInside = false;
  (int, int, double)? _lastReportedMetrics;
  DateTime _suppressMetricsUntil = DateTime.fromMillisecondsSinceEpoch(0);

  String? get _token => widget.viewport.streamToken;
  bool get _canControl =>
      widget.shared.canControl &&
      !widget.shared.viewOnly &&
      !widget.shared.displaysBusy &&
      _token != null &&
      _token!.isNotEmpty;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_ownsKeyboard) unawaited(_keyboard.load());
    _focus.addListener(_onFocusChanged);
  }

  @override
  void didUpdateWidget(covariant SessionViewportCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    _keys.hostOs = widget.shared.remotePlatform;
    if (oldWidget.viewport.streamToken != widget.viewport.streamToken) {
      if (oldWidget.viewport.streamToken case final String prev when prev.isNotEmpty) {
        if (_pointerInside && widget.inputSenderOverride == null) {
          ORRemote.setStreamCursorActive(prev, active: false);
        }
      }
      _lastReportedMetrics = null;
      _syncCursorActive();
    } else if (oldWidget.shared.localCursor != widget.shared.localCursor ||
        oldWidget.shared.canControl != widget.shared.canControl ||
        oldWidget.shared.viewOnly != widget.shared.viewOnly) {
      _syncCursorActive();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _releaseKeys();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _focus.removeListener(_onFocusChanged);
    _releaseKeys();
    if (_pointerInside && widget.inputSenderOverride == null) {
      final token = _token;
      if (token != null && token.isNotEmpty) {
        ORRemote.setStreamCursorActive(token, active: false);
      }
    }
    _focus.dispose();
    if (_ownsKeyboard) _keyboard.dispose();
    super.dispose();
  }

  /// Requests keyboard focus for this child viewport canvas.
  void focusCanvas() {
    if (!mounted) return;
    if (!_focus.hasFocus) _focus.requestFocus();
  }

  /// Suppresses outgoing resize metrics briefly after applying a remote-driven
  /// window resize so we do not echo programmatic resizes back to the host.
  void suppressResizeMetricsFor(Duration duration) {
    _suppressMetricsUntil = DateTime.now().add(duration);
  }

  void _onFocusChanged() {
    if (!_focus.hasFocus) _releaseKeys();
  }

  void _sendInput(Map<String, Object?> payload) {
    final token = _token;
    if (token == null || token.isEmpty) return;
    final sender = widget.inputSenderOverride ?? ORRemote.sendStreamInput;
    sender(token, payload);
  }

  void _releaseKeys() {
    _keys.reset();
    _buttons = 0;
    final token = _token;
    if (token != null && token.isNotEmpty && widget.shared.canControl) {
      _sendInput(const {'kind': 'release'});
    }
  }

  void _syncCursorActive() {
    if (widget.inputSenderOverride != null) return;
    final token = _token;
    if (token == null || token.isEmpty) return;
    final active =
        _pointerInside && _canControl && widget.shared.localCursor;
    ORRemote.setStreamCursorActive(token, active: active);
  }

  Size get _sourceSize {
    final vp = widget.viewport;
    final candidate =
        vp.remoteCanvasSize ?? vp.remoteLogicalSize ?? vp.stats.size;
    if (candidate != null && !candidate.isEmpty) return candidate;
    return const Size(16, 9);
  }

  Rect _pictureRect(Size box, double dpr) {
    if (box.isEmpty) return Rect.zero;
    final v = _sourceSize;
    final scale = (box.width / v.width) < (box.height / v.height)
        ? box.width / v.width
        : box.height / v.height;
    final size = Size(v.width * scale, v.height * scale);
    final rect = Alignment.center.inscribe(size, Offset.zero & box);
    if (defaultTargetPlatform != TargetPlatform.macOS || dpr <= 0) return rect;
    final wide = v.width >= v.height;
    final longEdge = ((wide ? size.width : size.height) * dpr).round();
    final shortEdge =
        (longEdge * (wide ? v.height / v.width : v.width / v.height)).round();
    final width = wide ? longEdge : shortEdge;
    final height = wide ? shortEdge : longEdge;
    if (width <= 0 || height <= 0) return rect;
    return Rect.fromLTWH(
      (rect.center.dx * dpr - width / 2).round() / dpr,
      (rect.center.dy * dpr - height / 2).round() / dpr,
      width / dpr,
      height / dpr,
    );
  }

  (double, double)? _normalized(Offset local) {
    final rect = _pictureRect(_box, _dpr);
    if (rect.width <= 0 || rect.height <= 0) return null;
    final x = ((local.dx - rect.left) / rect.width).clamp(0.0, 1.0);
    final y = ((local.dy - rect.top) / rect.height).clamp(0.0, 1.0);
    return (x, y);
  }

  void _onPointer(PointerEvent e) {
    if (!_canControl) return;
    _last = e.localPosition;
    if (e is PointerDownEvent) {
      if (!_focus.hasFocus) _focus.requestFocus();
      if (widget.viewport.kind == ViewportKind.appWindow) {
        widget.onAppWindowFocus?.call();
      }
    }
    if (e is PointerMoveEvent || e is PointerHoverEvent) {
      final pos = _normalized(_last);
      if (pos != null) {
        _sendInput({'kind': 'move', 'x': pos.$1, 'y': pos.$2});
      }
    }
    final now = e is PointerUpEvent || e is PointerCancelEvent ? 0 : e.buttons;
    final changed = now ^ _buttons;
    for (final (flag, button) in const [
      (kPrimaryButton, 0),
      (kMiddleMouseButton, 1),
      (kSecondaryButton, 2),
    ]) {
      if (changed & flag == 0) continue;
      final down = now & flag != 0;
      if (down && e is! PointerDownEvent) continue;
      final pos = _normalized(_last);
      if (pos != null) {
        _sendInput({
          'kind': 'click',
          'x': pos.$1,
          'y': pos.$2,
          'button': button,
          'down': down,
        });
        _buttons ^= flag;
      }
    }
  }

  void _onPointerSignal(PointerSignalEvent e) {
    if (!_canControl || e is! PointerScrollEvent) return;
    _sendWheel(
      e.localPosition,
      e.scrollDelta.dx.round(),
      e.scrollDelta.dy.round(),
    );
  }

  void _onPanZoom(PointerPanZoomUpdateEvent e) {
    if (!_canControl) return;
    _sendWheel(_last, (-e.panDelta.dx).round(), (-e.panDelta.dy).round());
  }

  void _sendWheel(Offset point, int dx, int dy) {
    if (dx == 0 && dy == 0) return;
    final pos = _normalized(point);
    if (pos == null) return;
    _sendInput({
      'kind': 'wheel',
      'x': pos.$1,
      'y': pos.$2,
      'dx': dx.clamp(-1200, 1200),
      'dy': dy.clamp(-1200, 1200),
    });
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent e) {
    if (widget.inputSenderOverride != null &&
        (e.logicalKey == LogicalKeyboardKey.f11 ||
            (e.logicalKey == LogicalKeyboardKey.escape && widget.fullScreen))) {
      return KeyEventResult.ignored;
    }
    final code = remoteKeyCode(e.physicalKey);
    if (code == null) {
      return _canControl ? KeyEventResult.handled : KeyEventResult.ignored;
    }
    _keys.hostOs = widget.shared.remotePlatform;
    final action = _keys.handle(
      code,
      down: e is! KeyUpEvent,
      repeat: e is KeyRepeatEvent,
      passthrough: false,
    );
    switch (action) {
      case RunLocal(:final shortcut):
        widget.onLocalShortcut?.call(shortcut);
        return KeyEventResult.handled;
      case DropKey():
        return KeyEventResult.handled;
      case KeepLocal():
        return KeyEventResult.ignored;
      case SendKey(:final code, :final down):
        if (!_canControl) return KeyEventResult.ignored;
        _sendInput({'kind': 'key', 'key': code, 'down': down});
        return KeyEventResult.handled;
    }
  }

  void _maybeReportMetrics(Size size, double dpr) {
    if (size.width <= 0 || size.height <= 0) return;
    final key = (size.width.round(), size.height.round(), dpr);
    if (_lastReportedMetrics == key) return;
    _lastReportedMetrics = key;
    if (DateTime.now().isBefore(_suppressMetricsUntil)) return;
    final token = _token;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || DateTime.now().isBefore(_suppressMetricsUntil)) return;
      if (widget.inputSenderOverride == null && token != null && token.isNotEmpty) {
        ORRemote.reportStreamMetrics(
          token,
          width: size.width,
          height: size.height,
          scale: dpr,
        );
      }
      widget.onMetrics?.call(size.width, size.height, dpr);
    });
  }

  Widget _buildSurface(String? token) {
    if (widget.nativeViewOverride != null) return widget.nativeViewOverride!;
    if (token == null || token.isEmpty) {
      return const ColoredBox(
        color: Colors.black,
        child: Center(child: ORLoading(size: 22)),
      );
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS) {
      return AppKitView(
        key: ValueKey(token),
        viewType: 'openremote_native/native-video',
        creationParams: <String, Object>{'streamToken': token},
        creationParamsCodec: const StandardMessageCodec(),
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      );
    }
    return const ColoredBox(color: Colors.black);
  }

  Widget? _buildAppWindowOverlay(BuildContext context) {
    if (widget.viewport.kind != ViewportKind.appWindow) return null;
    if (!widget.viewport.minimized && !widget.viewport.secureDesktop) return null;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final label = widget.viewport.secureDesktop
        ? (zh ? '远程处于安全桌面或锁屏状态' : 'Remote desktop is locked or on secure desktop')
        : (zh ? '远程窗口已最小化，恢复后自动继续显示' : 'Remote window is minimized');
    return Center(
      child: SessionHintCard(
        leading: Icon(
          widget.viewport.secureDesktop ? AppIcons.lock : AppIcons.window,
          size: 16,
          color: Colors.white,
        ),
        text: label,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final token = _token;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    final overlay = _buildAppWindowOverlay(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final box = constraints.biggest;
        _box = box;
        _dpr = dpr;
        _maybeReportMetrics(box, dpr);
        final rect = _pictureRect(box, dpr);
        return Focus(
          focusNode: _focus,
          autofocus: true,
          onKeyEvent: _onKeyEvent,
          child: MouseRegion(
            cursor: _canControl && !widget.shared.localCursor
                ? SystemMouseCursors.none
                : MouseCursor.defer,
            onEnter: (_) {
              _pointerInside = true;
              _syncCursorActive();
            },
            onExit: (_) {
              _pointerInside = false;
              _syncCursorActive();
            },
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerHover: _onPointer,
              onPointerDown: _onPointer,
              onPointerMove: _onPointer,
              onPointerUp: _onPointer,
              onPointerCancel: _onPointer,
              onPointerSignal: _onPointerSignal,
              onPointerPanZoomUpdate: _onPanZoom,
              child: ColoredBox(
                color: Colors.black,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (!rect.isEmpty)
                      Positioned.fromRect(
                        rect: rect,
                        child: _buildSurface(token),
                      ),
                    ?overlay,
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
