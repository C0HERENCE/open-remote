// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'macos_app.dart';
import 'strings.dart';
import 'pages/session/session_hint.dart';

/// At most one notice per remote desktop session, including reconnections.
class AWDLNotice {
  AWDLNotice({bool viewer = false})
    : _suppressLocal = viewer && AWDLGuide.supported;

  final bool _suppressLocal;
  bool _localRisk = false;
  bool _remoteRisk = false;
  bool? _shownForLocal;
  VoidCallback? _dismiss;

  bool get pending => _shownForLocal == null && (_localRisk || _remoteRisk);

  bool receive(Map<String, Object?> event) {
    // Setup is handled by the main window before opening the remote desktop.
    if (event['kind'] == 'local-awdl-risk' && _suppressLocal) {
      return true;
    }
    final local = switch (event['kind']) {
      'local-awdl-risk' => true,
      'awdl-risk' => false,
      _ => null,
    };
    if (local == null) return false;
    final risk = event['awdlRisk'];
    if (risk is! bool) return true;
    if (local) {
      _localRisk = risk;
    } else {
      _remoteRisk = risk;
    }
    if (!risk && _shownForLocal == local) close();
    return true;
  }

  /// [overPicture] uses the style of the remote screen. The main window keeps
  /// its own toast.
  void show(BuildContext context, {bool overPicture = false}) {
    if (!pending) return;
    final local = _localRisk;
    final s = S.of(context);
    final risk = s.awdlRisk(local: local);
    final fix = s.awdlFix(local: local);
    _dismiss = overPicture
        ? showSessionHint(
            context,
            risk,
            kind: SessionHintKind.network,
            tip: fix,
            actionLabel: s.close,
            onAction: close,
          )
        : showOUToast(context, '$risk\n$fix', actionLabel: s.close, onAction: close);
    if (_dismiss != null) _shownForLocal = local;
  }

  void close() {
    _dismiss?.call();
    _dismiss = null;
    _localRisk = false;
    _remoteRisk = false;
  }
}

/// Both entry points run on the main engine, which owns the macOS app channel.
abstract final class AWDLGuide {
  static const _key = 'mac.awdlGuide';
  static const _reminder = 'beforeSession';
  static const _done = 'done';
  static Future<void>? _active;

  static bool get supported => MacApp.supported;

  static Future<void> onLogin(BuildContext context) =>
      _show(context, first: true);

  static Future<void> beforeSession(BuildContext context) =>
      _show(context, first: false);

  /// Whether pausing AirDrop is wanted but its helper is not set up.
  static Future<bool> needsSetup() async {
    if (!supported) return false;
    final prefs = await MacApp.preferences();
    return prefs.pauseAWDL && prefs.awdlHelper != MacAWDLHelper.ready;
  }

  /// The setup dialog offered the helper: keep only the reminder that appears
  /// before a session.
  static Future<void> markOffered() async {
    if (!supported) return;
    final store = await SharedPreferences.getInstance();
    if (store.getString(_key) == null) await store.setString(_key, _reminder);
  }

  /// Explains the effects, then asks macOS for approval. Returns whether the
  /// helper is ready.
  static Future<bool> setUp(BuildContext context) async {
    final s = S.of(context);
    try {
      if (await _ask(context, s, s.macAWDLGuideHint) != true) return false;
      final result = await MacApp.setPauseAWDL(true, s.macAWDLAuthorization);
      return result.awdlHelper == MacAWDLHelper.ready;
    } on Exception {
      if (context.mounted) showOUToast(context, s.macSettingsFailed);
      return false;
    }
  }

  static Future<bool?> _ask(BuildContext context, S s, String hint) =>
      showOUDialog<bool>(
        context,
        barrierDismissible: false,
        builder: (ctx) => ORDialog(
          title: s.macAWDLLocalRisk,
          showClose: false,
          actions: [
            ORButton(
              label: s.macAWDLNotNow,
              variant: ORButtonVariant.secondary,
              onPressed: () => Navigator.pop(ctx, false),
            ),
            ORButton(
              label: s.macEnableAWDL,
              onPressed: () => Navigator.pop(ctx, true),
            ),
          ],
          child: Text(
            [s.macAWDLAuthorization, s.macAWDLEffects, hint].join('\n\n'),
            style: ctx.or.text.body,
          ),
        ),
      );

  static Future<void> _show(BuildContext context, {required bool first}) {
    if (!supported) return Future.value();
    return _active ??= _offer(context, first: first).whenComplete(() {
      _active = null;
    });
  }

  static Future<void> _offer(
    BuildContext context, {
    required bool first,
  }) async {
    final s = S.of(context);
    try {
      final store = await SharedPreferences.getInstance();
      final stage = store.getString(_key);
      if (first ? stage != null : stage != _reminder) return;
      final prefs = await MacApp.preferences();
      if (prefs.awdlHelper == MacAWDLHelper.ready ||
          (first && !prefs.pauseAWDL)) {
        await store.setString(_key, _done);
        return;
      }
      if (!context.mounted) return;
      final choice = _ask(
        context,
        s,
        first ? s.macAWDLFirstHint : s.macAWDLGuideHint,
      );
      // Consume the appearance immediately, including an app quit mid-dialog.
      await store.setString(_key, first ? _reminder : _done);
      final enable = await choice == true;
      final result = await MacApp.setPauseAWDL(enable, s.macAWDLAuthorization);
      if (enable && result.awdlHelper == MacAWDLHelper.ready) {
        if (first) await store.setString(_key, _done);
      } else if (enable && result.pauseAWDL) {
        // A cancelled admin prompt returns the unchanged preferences.
        await MacApp.setPauseAWDL(false, s.macAWDLAuthorization);
      }
    } on Exception {
      if (context.mounted) showOUToast(context, s.macSettingsFailed);
    }
  }
}
