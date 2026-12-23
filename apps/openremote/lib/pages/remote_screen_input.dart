// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'remote_screen.dart';

/// Desktop keyboard hook, pointer, trackpad, clipboard chord, and SAS input
/// handling for [RemoteScreenState].
extension _RemoteScreenInput on RemoteScreenState {
  void _releaseKeys() {
    _keys.reset();
    _buttons = 0;
    _clipboardKeys.clear();
    _viewer?.releaseAll();
  }

  bool get _clipboardActive =>
      mounted &&
      canControl &&
      widget.displays?.busy != true &&
      _focus.hasFocus &&
      (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
          AppLifecycleState.resumed;

  void _showClipboardNotice() {
    _clipboardNoticeTimer?.cancel();
    _setState(() => _clipboardNotice = true);
    _clipboardNoticeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) _setState(() => _clipboardNotice = false);
    });
  }

  /// New exceptions apply to a running hook: take the keys again.
  void _onKeyboardSettings() {
    if (!_hooked && _hookStart == null) return;
    _stopHook();
    _updateHook();
  }

  bool get _wantsHook =>
      mounted &&
      widget.sendShortcuts &&
      _control &&
      _viewer != null &&
      _video != null &&
      _focus.hasFocus;

  /// Takes or lets go of system shortcuts as the conditions change.
  void _updateHook() {
    if (!ORKeyboardHook.supported) return;
    if (!_wantsHook) {
      if (_hooked || _hookStart != null) {
        _stopHook();
        _releaseKeys();
      }
      return;
    }
    if (_hooked || _hookStart != null) return;
    _hookEvents ??= ORKeyboardHook.events.listen(_onHookEvent);
    final start = _hookStart = ORKeyboardHook.start(
      exceptions: [for (final e in _keyboard.exceptions) e.toNative()],
    );
    unawaited(
      start.then((result) {
        if (_hookStart != start) return;
        _hookStart = null;
        if (result == 'ok') {
          _hooked = true;
        } else if (_wantsHook && result != 'unsupported') {
          widget.onHookUnavailable?.call(result);
        }
      }),
    );
  }

  void _stopHook() {
    if (!_hooked && _hookStart == null) return;
    _hooked = false;
    // Stop even if the platform has yet to reply to the start request.
    _hookStart = null;
    unawaited(ORKeyboardHook.stop());
  }

  void _onHookEvent(Map<String, Object?> e) {
    if (!_hooked) return;
    switch (e['kind']) {
      case 'key':
        final code = e['code'];
        if (_wantsHook && code is String) {
          _onKey(code, down: e['down'] == true, repeat: e['repeat'] == true);
        }
      case 'active':
        if (e['active'] != true) _releaseKeys();
    }
  }

  Rect _picture(Size box) {
    final v = _held?.pictureSize ?? widget.multiScreen?.merged?.bounds.size ?? widget.multiScreen?.mainTile?.bounds.size ?? _video;
    if (v == null || v.isEmpty) return Offset.zero & box;
    final scale = (box.width / v.width) < (box.height / v.height)
        ? box.width / v.width
        : box.height / v.height;
    final size = Size(v.width * scale, v.height * scale);
    final rect = Alignment.center.inscribe(size, Offset.zero & box);
    if (defaultTargetPlatform != TargetPlatform.macOS ||
        !(_held?.nativeVideo ?? (_viewer?.nativeVideo == true && !_nativeVideoUnavailable)) ||
        _screens != null ||
        (_held == null ? widget.multiScreen?.split == true : _tile != null)) {
      return rect;
    }
    // Flutter clips the platform view to this rect. Share the pixel-aligned
    // layout with pointer mapping so the clip and the picture move together.
    final density = View.of(context).devicePixelRatio;
    final wide = v.width >= v.height;
    final longEdge = ((wide ? size.width : size.height) * density).round();
    final shortEdge = (longEdge * (wide ? v.height / v.width : v.width / v.height)).round();
    final width = wide ? longEdge : shortEdge;
    final height = wide ? shortEdge : longEdge;
    if (width == 0 || height == 0) return rect;
    return Rect.fromLTWH(
      (rect.center.dx * density - width / 2).round() / density,
      (rect.center.dy * density - height / 2).round() / density,
      width / density,
      height / density,
    );
  }

  (double, double) _normalized(Offset local, Size box) {
    final r = _picture(box);
    final x = ((local.dx - r.left) / r.width).clamp(0.0, 1.0);
    final y = ((local.dy - r.top) / r.height).clamp(0.0, 1.0);
    return (x, y);
  }

  Map<String, Object>? _pointerCoordinates(
    Offset point, {
    bool release = false,
  }) {
    final layout = widget.multiScreen?.merged;
    if (layout != null) {
      return layout.pointer(point, _picture(_box), release: release);
    }
    final (x, y) = _normalized(point, _box);
    final tile = widget.multiScreen?.mainTile;
    return {'x': x, 'y': y, if (tile!=null) ...{
      'targetDisplay':tile.id,'multiScreenEpoch':widget.multiScreen!.epoch,
    }};
  }

  bool get _canUsePointer =>
      _control &&
      widget.displays?.busy != true &&
      _video != null;

  void _pointer(PointerEvent e) {
    final viewer = _viewer;
    if (viewer == null || !_canUsePointer) return;
    _last = e.localPosition;
    if (e is PointerMoveEvent || e is PointerHoverEvent) {
      final position = _pointerCoordinates(_last);
      if (position != null) viewer.input({'kind': 'move', ...position});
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
      // A move into a tile after a press in a gap must remain a hover.
      if (down && e is! PointerDownEvent) continue;
      final position = _pointerCoordinates(_last, release: !down);
      if (position != null) {
        viewer.input({
          'kind': 'click',
          ...position,
          'button': button,
          'down': down,
        });
        _buttons ^= flag;
      }
    }
  }

  void _scroll(PointerSignalEvent e) {
    if (!_canUsePointer || e is! PointerScrollEvent) return;
    _wheelAt(
      e.localPosition,
      e.scrollDelta.dx.round(),
      e.scrollDelta.dy.round(),
    );
  }

  void _pan(PointerPanZoomUpdateEvent e) {
    if (!_canUsePointer) return;
    _wheelAt(_last, (-e.panDelta.dx).round(), (-e.panDelta.dy).round());
  }

  void _wheelAt(Offset point, int dx, int dy) {
    if (dx == 0 && dy == 0) return;
    final position = _pointerCoordinates(point);
    if (position == null) return;
    _viewer?.input({
      'kind': 'wheel',
      ...position,
      'dx': dx.clamp(-1200, 1200),
      'dy': dy.clamp(-1200, 1200),
    });
  }

  KeyEventResult _key(FocusNode node, KeyEvent e) {
    final code = remoteKeyCode(e.physicalKey);
    // The desktop hook receives the real press and release. macOS can also
    // deliver synthesized Flutter events when the Caps Lock state changes.
    if (code == 'CapsLock' && ORKeyboardHook.supported && defaultTargetPlatform != TargetPlatform.linux) {
      return KeyEventResult.ignored;
    }
    if (code == null) {
      return _control && _viewer != null
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    return _onKey(code, down: e is! KeyUpEvent, repeat: e is KeyRepeatEvent)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  /// A key from Flutter or the native hook: this side's shortcut, an
  /// exception, or mapped and sent. Returns false to leave it to this side.
  bool _onKey(String code, {required bool down, bool repeat = false}) {
    final viewer = _viewer;
    _keys.hostOs = widget.target.platform;
    final action = _keys.handle(
      code,
      down: down,
      repeat: repeat,
      passthrough: _hooked,
    );
    switch (action) {
      case RunLocal(:final shortcut):
        widget.onLocalShortcut?.call(shortcut);
        return true;
      case DropKey():
        return true;
      case KeepLocal():
        return false;
      case SendKey(:final code, :final down):
        // 观看模式: only this side's shortcuts do anything.
        if (viewer == null || !_control || widget.displays?.busy == true) {
          return false;
        }
        if (_clipboardKeys.contains(code)) {
          if (!down) _clipboardKeys.remove(code);
          return true;
        }
        final clipboard = _clipboard;
        if (clipboard != null &&
            clipboard.allowed &&
            _clipboardActive &&
            _keys.remoteCommandHeld &&
            down &&
            !repeat &&
            _keys.mods & (KeyMods.shift | KeyMods.alt) == 0) {
          if (code == 'KeyV') {
            _clipboardKeys.add(code);
            unawaited(
              clipboard.pasteToRemote(() => _clipboardChord(viewer, code)).then(
                (ok) {
                  if (!ok && _clipboardActive && viewer == _viewer) {
                    _showClipboardNotice();
                  }
                },
              ),
            );
            return true;
          }
          if ((code == 'KeyC' || code == 'KeyX') && !clipboard.rich) {
            _clipboardKeys.add(code);
            unawaited(
              clipboard.copyFromSelection(() => _clipboardChord(viewer, code)),
            );
            return true;
          }
        }
        viewer.key(code, down);
        return true;
    }
  }

  void _clipboardChord(ORRemoteViewer viewer, String code) {
    if (!_clipboardActive || viewer != _viewer) return;
    final modifier = widget.target.platform == 'macos'
        ? 'MetaLeft'
        : 'ControlLeft';
    final held = _keys.remoteCommandHeld;
    if (!held) viewer.key(modifier, true);
    viewer.key(code, true);
    viewer.key(code, false);
    if (!held) viewer.key(modifier, false);
  }
}
