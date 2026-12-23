// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_native/openremote_native.dart';

import '../../strings.dart';
import 'session_hint.dart';

/// Holds a launch intent while the host decides whether to grant control.
class SessionAppLauncher extends ChangeNotifier {
  SessionAppLauncher({QuickLaunchApp? initial}) : _pending = initial;

  QuickLaunchApp? _pending;
  ORRemoteViewer? _viewer;
  bool? _control;
  bool _ready = false;
  bool _connected = false;
  bool _ended = false;
  bool _disposed = false;
  int _sequence = 0;
  Timer? _readyTimer, _noticeTimer;
  (QuickLaunchApp, String)? notice;
  final _inFlight = <String, (QuickLaunchApp, Timer)>{};

  bool get ready => _ready && _control == true && !_ended;

  void request(QuickLaunchApp app) {
    if (_disposed) return;
    if (_control == false || _ended) {
      _show(app, _ended ? 'unavailable' : 'view_only');
    } else if (ready) {
      _send(app);
    } else {
      _pending = app;
      _waitForChannel();
    }
  }

  void handle(Map<String, Object?> event, ORRemoteViewer? viewer) {
    _viewer = viewer;
    switch (event['kind']) {
      case 'accepted':
        _control = event['mode'] == 'control';
        if (_control == false) _clearPending('view_only');
        _flush();
        _waitForChannel();
      case 'state' when event['state'] == 'connected':
        _connected = true;
        _waitForChannel();
      case 'launch-ready':
        _ready = true;
        _readyTimer?.cancel();
        _readyTimer = null;
        _flush();
        notifyListeners();
      case 'launch-result':
        final request = _inFlight.remove(event['id']);
        if (request == null) return;
        request.$2.cancel();
        _show(
          request.$1,
          event['ok'] == true
              ? event['status'] as String? ?? 'launched'
              : event['error'] as String? ?? 'launch_failed',
        );
      case 'error':
      case 'ended':
        _ended = true;
        _clearPending('unavailable');
        for (final (app, timer) in _inFlight.values) {
          timer.cancel();
          _show(app, 'unavailable');
        }
        _inFlight.clear();
        notifyListeners();
    }
  }

  void reset() {
    _viewer = null;
    _control = null;
    _ready = _connected = _ended = false;
    _readyTimer?.cancel();
    _readyTimer = null;
    for (final (_, timer) in _inFlight.values) {
      timer.cancel();
    }
    _inFlight.clear();
  }

  void _waitForChannel() {
    if (_pending == null ||
        !_connected ||
        _control != true ||
        _ready ||
        _readyTimer != null) {
      return;
    }
    _readyTimer = Timer(const Duration(seconds: 8), () {
      _readyTimer = null;
      _clearPending('unavailable');
    });
  }

  void _clearPending(String reason) {
    final app = _pending;
    _pending = null;
    if (app != null) _show(app, reason);
  }

  void _flush() {
    final app = _pending;
    if (!ready || app == null) return;
    _pending = null;
    _send(app);
  }

  Future<void> _send(QuickLaunchApp app) async {
    final viewer = _viewer;
    if (viewer == null) return;
    final id = 'app-${++_sequence}';
    _inFlight[id] = (
      app,
      Timer(const Duration(seconds: 15), () {
        _inFlight.remove(id);
        _show(app, 'timeout');
      }),
    );
    try {
      await viewer.launchApp(id, app.appId);
    } catch (_) {
      final request = _inFlight.remove(id);
      request?.$2.cancel();
      if (request != null) _show(app, 'unavailable');
    }
  }

  void _show(QuickLaunchApp app, String status) {
    if (_disposed) return;
    _noticeTimer?.cancel();
    notice = (app, status);
    notifyListeners();
    _noticeTimer = Timer(const Duration(seconds: 4), () {
      notice = null;
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _noticeTimer?.cancel();
    _readyTimer?.cancel();
    for (final (_, timer) in _inFlight.values) {
      timer.cancel();
    }
    _inFlight.clear();
    super.dispose();
  }
}

class SessionLaunchNotice extends StatelessWidget {
  const SessionLaunchNotice({super.key, required this.launcher, this.noticeKey});
  final Key? noticeKey;
  final SessionAppLauncher launcher;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: launcher,
    builder: (context, _) {
      final notice = launcher.notice;
      if (notice == null) return const SizedBox.shrink();
      final kind = const {'launched', 'activated', 'launched_locked'}.contains(notice.$2)
          ? SessionHintKind.success
          : SessionHintKind.error;
      return IgnorePointer(
        child: SafeArea(
          minimum: const EdgeInsets.only(bottom: 54, left: 16, right: 16),
          child: Align(
            alignment: Alignment.bottomCenter,
            child: SessionHintCard(
              key: noticeKey,
              leading: Icon(kind.icon, size: 16, color: kind.color),
              text: S.of(context).launchStatus(notice.$1.name, notice.$2),
            ),
          ),
        ),
      );
    },
  );
}
