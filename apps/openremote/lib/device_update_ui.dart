// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'dialogs.dart';
import 'pages/session/remote_models.dart';
import 'pages/session/session_connection.dart';
import 'state.dart';
import 'strings.dart';

class LocalUpdateNotice extends StatelessWidget {
  const LocalUpdateNotice({
    super.key,
    required this.state,
    required this.child,
  });
  final AppState state;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: state,
    child: child,
    builder: (context, child) {
      if (state.updates.showUpdateNotice) {
        return Stack(
          fit: StackFit.expand,
          children: [
            ExcludeFocus(child: Offstage(child: child)),
            UpdatePage(
              updates: state.updates,
              prepareToQuit: state.prepareToQuit,
              policyNotice: true,
            ),
          ],
        );
      }
      final remaining = state.updateRestartIn;
      if (remaining == null) return child!;
      return Stack(
        fit: StackFit.expand,
        children: [
          child!,
          Positioned(
            top: 12,
            left: 20,
            right: 20,
            child: SafeArea(
              child: Center(
                child: SessionNoticeBanner(
                  notice: SessionNotice(
                    S.of(context).localUpdateRestart(remaining),
                    coversPicture: false,
                    busy: false,
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}

/// An independent status connection also works in desktop session windows,
/// whose Flutter engine does not share the main window's account presence.
class SessionUpdateGate extends StatefulWidget {
  const SessionUpdateGate({
    super.key,
    required this.target,
    required this.builder,
    required this.onExit,
    this.client,
  });
  final RemoteTarget? target;
  final Widget Function(BuildContext, SessionConnection) builder;
  final VoidCallback onExit;
  final OpenRemoteClient? client;

  @override
  State<SessionUpdateGate> createState() => _SessionUpdateGateState();
}

class _SessionUpdateGateState extends State<SessionUpdateGate> {
  OpenRemoteClient? _client;
  Uri? _origin;
  bool _ownsClient = false;
  Timer? _timer;
  ServerCompatibility? _policy;
  DeviceUpdateStatus? _host;
  String? _version;
  bool _reading = false;
  bool _requesting = false;
  bool _opening = false;
  bool _mountedViewer = false;
  int _seconds = 0;
  int _generation = 0;
  String? _lastActive;
  String? _autoRequestedVersion;
  String? _failure;

  RemoteTarget? get _target => widget.target;
  bool get _hasMatchingClient => _client != null && _client!.server == _origin;

  @override
  void initState() {
    super.initState();
    final target = _target;
    if (target == null ||
        target.isLan ||
        !const {'view', 'control'}.contains(target.mode)) {
      return;
    }
    final Uri origin;
    try {
      origin = OpenRemoteClient.normalizeServer(target.server);
    } on ORClientFailure {
      return;
    }
    final shared = widget.client;
    final client = shared?.server == origin
        ? shared!
        : (OpenRemoteClient(presence: false)..setServer(origin.toString()));
    _origin = origin;
    _ownsClient = !identical(client, shared);
    _client = client;
    _opening = true;
    unawaited(_start(client));
  }

  Future<void> _start(OpenRemoteClient client) async {
    try {
      // Existing servers lack this endpoint. They retain their old behavior.
      final values = await Future.wait<Object?>([
        client.compatibility().timeout(
          const Duration(seconds: 2),
          onTimeout: () => null,
        ),
        PackageInfo.fromPlatform()
            .then<String?>((value) => value.version)
            .timeout(const Duration(seconds: 2), onTimeout: () => null)
            .catchError((Object _) => null),
      ]);
      if (!mounted || !_hasMatchingClient) return;
      _policy = values[0] as ServerCompatibility?;
      _version = values[1] as String?;
      if (_policy != null && _target?.isAssist == false) {
        await _refresh().timeout(const Duration(seconds: 2), onTimeout: () {});
        if (!mounted) return;
        _timer = Timer.periodic(const Duration(seconds: 1), (_) {
          if (_host?.job?.phase == 'restarting') setState(() {});
          final interval =
              _host?.canUpdate == true ||
                  _host?.job?.active == true ||
                  _hostTooOld
              ? 2
              : 8;
          if (++_seconds % interval == 0) unawaited(_refresh());
        });
      }
    } on ORClientFailure {
      // Signaling can still report compatibility during negotiation.
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _refresh() async {
    final target = _target;
    final client = _client;
    if (_reading ||
        target == null ||
        client == null ||
        !_hasMatchingClient ||
        target.target.isEmpty) {
      return;
    }
    _reading = true;
    try {
      final value = await client.deviceUpdateStatus(
        target.target,
        sessionToken: target.token,
      );
      if (!mounted || !_hasMatchingClient || value == null) return;
      setState(() {
        _host = value;
        _policy = value.policy;
        final job = value.job;
        if (job != null && job.active) _lastActive = job.id;
        if (job != null && !job.active && _lastActive == job.id) {
          if (job.phase == 'complete' && _mountedViewer) _generation++;
          _lastActive = null;
        }
      });
      if (_hostTooOld &&
          !_controllerBlocked &&
          value.policy.forceHostUpdate &&
          value.automatic &&
          value.canUpdate &&
          value.job == null &&
          _autoRequestedVersion != value.version) {
        _autoRequestedVersion = value.version;
        unawaited(_request());
      }
    } on ORClientFailure {
      // In-flight updates can outlive a failed status read. Keep polling.
    } finally {
      _reading = false;
    }
  }

  bool get _hostTooOld => appVersionBelow(_host?.version, _policy?.minimumHost);
  bool get _controllerBlocked =>
      appVersionBelow(_version, _policy?.minimumController) ||
      (_policy != null && _policy!.protocol != controlProtocolVersion);

  Future<void> _request() async {
    final target = _target;
    if (_requesting || target == null || !_hasMatchingClient) return;
    setState(() {
      _requesting = true;
      _failure = null;
    });
    try {
      final job = await _client!.requestDeviceUpdate(
        target.target,
        sessionToken: target.token,
      );
      if (!mounted) return;
      _lastActive = job.id;
      await _refresh();
    } on ORClientFailure catch (error) {
      if (mounted) {
        setState(
          () =>
              _failure = error.message ?? S.of(context).remoteUpdateUnavailable,
        );
      }
    } finally {
      if (mounted) setState(() => _requesting = false);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    if (_ownsClient) _client?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_client == null) {
      return widget.builder(context, const SessionConnection());
    }
    final s = S.of(context);
    final policy = _policy;
    final host = _host;
    final job = host?.job;
    final serverMismatch =
        policy != null && policy.protocol != controlProtocolVersion;
    final hostMismatch =
        host != null &&
        host.protocol > 0 &&
        host.protocol != controlProtocolVersion;
    final restarting = job?.phase == 'restarting';
    final estimate =
        (job?.restartAt ?? 0) - DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final text = switch (job?.phase) {
      'requested' => s.remoteUpdateRequested,
      'downloading' => s.remoteUpdateDownloading(job?.progress),
      'restarting' =>
        estimate > 0
            ? s.remoteUpdateRestart(estimate)
            : s.remoteUpdateWaiting((30 + estimate).clamp(0, 30).toInt()),
      'failed' => s.remoteUpdateFailure(job?.error),
      _ =>
        _failure ??
            (serverMismatch
                ? s.serverProtocolMismatch(policy.version)
                : _controllerBlocked
                ? s.controllerTooOld(policy?.minimumController)
                : hostMismatch
                ? s.hostProtocolMismatch(host.version)
                : _hostTooOld
                ? s.hostTooOld(host?.version, policy?.minimumHost)
                : null),
    };
    final blocked =
        _controllerBlocked || hostMismatch || _hostTooOld || restarting;
    final enabled = !_opening && (_mountedViewer || !blocked);
    if (enabled) _mountedViewer = true;
    final coversPicture = !enabled || blocked;
    final localUpdate =
        !serverMismatch &&
        _controllerBlocked &&
        context.getInheritedWidgetOfExactType<AppScope>() != null;
    return widget.builder(
      context,
      SessionConnection(
        enabled: enabled,
        generation: _generation,
        notice: coversPicture || text != null
            ? SessionNotice(
                text ?? s.connectingStatus,
                coversPicture: coversPicture,
                opening: text == null,
                busy: _opening || _requesting || job?.active == true,
                progress: job?.phase == 'downloading' ? job?.progress : null,
                actionLabel: localUpdate ? s.checkUpdate : null,
                onAction: localUpdate
                    ? () => unawaited(showUpdateDialog(context))
                    : null,
                onClose: coversPicture ? widget.onExit : null,
              )
            : null,
      ),
    );
  }
}
