// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';

import '../../keyboard.dart';
import '../../strings.dart';
import 'app_launcher.dart';
import 'remote_models.dart';
import 'session_displays.dart';
import 'session_ipc_protocol.dart';
import 'session_ipc_transport.dart';
import 'session_multiscreen.dart';
import 'session_preferences.dart';
import 'session_security.dart';
import 'session_unlock.dart';
import 'session_windows.dart';
import 'stream_stall_monitor.dart';

/// Main-window session coordinator (design doc §3): owns the session's
/// connection state, preferences, security/unlock/display/multiscreen/window
/// state machines, global `showNetworkOverlay`, per-window [WindowStreamStats],
/// and [SessionIpcHub] for child viewports.
class SessionCoordinator extends ChangeNotifier {
  SessionCoordinator({
    required this.deviceName,
    RemoteTarget? remote,
    SessionPreferenceHost? preferenceHost,
    SessionAppLauncher? launcher,
    bool connecting = false,
    bool Function()? foreground,
    VoidCallback? Function(String message, VoidCallback? retry)? onDisplayNotice,
    S Function()? strings,
    String? sessionId,
    DateTime? since,
  }) : sessionId =
           sessionId ??
           'sess-${DateTime.now().microsecondsSinceEpoch}-${identityHashCode(remote)}',
       since = since ?? DateTime.now().subtract(const Duration(minutes: 12, seconds: 48)),
       _remote = remote,
       _connecting = connecting || remote != null,
       _strings = strings ?? (() => S.ofSystem),
       _ownsLauncher = launcher == null,
       launcher = launcher ?? SessionAppLauncher(initial: remote?.launchApp) {
    preferences = SessionPreferences(
      'desktop',
      preferenceHost ?? SessionPreferenceHost.fromTarget(remote),
    );
    security = SessionSecurity(
      preferences: SessionSecurityPreferences(preferences),
    );
    unlock = SessionUnlock(
      remote,
      deviceName: deviceName,
      strings: _strings(),
    );
    displays = SessionDisplays(
      preferences: preferences,
      macHost: _remote?.platform == 'macos',
      onNotice: onDisplayNotice,
    );
    streamStalls = StreamStallMonitor(foreground: foreground ?? () => true);

    multiScreen.device = deviceName.trim().isEmpty ? '远程设备' : deviceName;
    multiScreen.deviceKey = preferences.windowKey;
    multiScreen.saveLayout = (value) => preferences.write('displayWindows', value);
    multiScreen.onScreenStats = (slot, streamStats) {
      _viewportStreamStats['display:$slot'] = streamStats;
      if (ipcHub.attachedViewportIds.contains('display:$slot')) {
        unawaited(ipcHub.pushStats('display:$slot', streamStats, stats.value));
      }
    };

    sharedState = ValueNotifier(_buildSharedState());
    mainViewportState = ValueNotifier(_buildMainViewportState());
    ipcHub = SessionIpcHub(
      sessionId: this.sessionId,
      readShared: () => sharedState.value,
      readViewport: viewportStateFor,
      onCommand: dispatch,
      onViewportAttached: (viewportId, kind, slot, epoch) {
        onChildViewportAttached?.call(viewportId, kind, slot, epoch);
      },
      onViewportMetrics: (viewportId, {
        required width,
        required height,
        required scale,
        required fullScreen,
        required visible,
      }) {
        onChildViewportMetrics?.call(
          viewportId,
          width: width,
          height: height,
          scale: scale,
          fullScreen: fullScreen,
          visible: visible,
        );
      },
      onViewportDetached: (viewportId, reason) {
        onChildViewportDetached?.call(viewportId, reason);
      },
    );

    keyboard.addListener(_onSubStateChanged);
    security.addListener(_onSubStateChanged);
    unlock.addListener(_onSubStateChanged);
    displays.addListener(_onDisplaysChanged);
    multiScreen.addListener(_onSubStateChanged);
    remoteWindows.addListener(_onRemoteWindowsChanged);
    stats.addListener(_onStatsChanged);

    _statsPushTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _pushAllChildStats(),
    );
  }

  static const _cursorLegacyKey = 'session.localCursor';
  static const _networkLegacyKey = 'session.showNetwork';

  final String sessionId;
  final String deviceName;
  final DateTime since;
  final bool _ownsLauncher;
  S Function() _strings;

  late final SessionPreferences preferences;
  late final SessionSecurity security;
  late final SessionUnlock unlock;
  late final SessionDisplays displays;
  final SessionMultiScreen multiScreen = SessionMultiScreen(desktop: true);
  final SessionWindows remoteWindows = SessionWindows(desktop: true, autoPauseMain: false);
  final KeyboardSettings keyboard = KeyboardSettings();
  late final StreamStallMonitor streamStalls;
  final SessionAppLauncher launcher;
  final ValueNotifier<RemoteStats> stats = ValueNotifier(const RemoteStats());

  late final ValueNotifier<SessionSharedState> sharedState;
  late final ValueNotifier<WindowViewportState> mainViewportState;
  late final SessionIpcHub ipcHub;

  final Map<String, WindowStreamStats> _viewportStreamStats = {};
  final Map<String, String> _streamTokens = {};
  Timer? _statsPushTimer;
  bool _disposed = false;

  // --- Session & connection state ---
  RemoteTarget? _remote;
  RemoteTarget? get remote => _remote;
  bool get isLive => _remote != null;
  bool get viewOnly => _remote?.mode == 'view';

  bool _switched = false;
  bool get switched => _switched;

  RemotePhase _phase = RemotePhase.connecting;
  RemotePhase get phase => _phase;

  bool _connecting;
  bool get connecting => _connecting;

  String? _problem;
  String? get problem => _problem;

  String? _assistProblem;
  String? get assistProblem => _assistProblem;

  bool assistPromptOpen = false;

  bool _preferencesReady = false;
  bool get preferencesReady => _preferencesReady;

  bool _controlsReady = false;
  bool get controlsReady => _controlsReady;

  bool _canControl = false;
  bool get canControl => _canControl;

  // --- Shared preferences / controls ---
  bool _showNetworkOverlay = false;
  bool get showNetworkOverlay => _showNetworkOverlay;

  bool _localCursor = true;
  bool get localCursor => _localCursor;

  bool _playSound = true;
  bool get playSound => _playSound;

  bool _smooth = true;
  bool get smooth => _smooth;

  double _previewVolume = 80;
  double get previewVolume => _previewVolume;

  int _lastNonZeroVolume = 80;
  DateTime? _lastVolumeSent;

  int? _preferredBitrate;
  int? get preferredBitrate => _preferredBitrate;

  Size? _preferredStreamLimit;
  Size? get preferredStreamLimit => _preferredStreamLimit;

  // --- Microphone ---
  bool _micAvailable = false;
  bool get micAvailable => _micAvailable;

  bool _micEnabled = false;
  bool get micEnabled => _micEnabled;

  bool _micStarting = false;
  bool get micStarting => _micStarting;

  bool _micInstalling = false;
  bool get micInstalling => _micInstalling;

  String? _micInputUid;
  String? get micInputUid => _micInputUid;

  List<({String uid, String name})> _micInputs = const [];
  List<({String uid, String name})> get micInputs => _micInputs;

  bool get canToggleMic =>
      _micAvailable &&
      !viewOnly &&
      (_phase == RemotePhase.streaming || _micEnabled || _micStarting);

  // --- Keyboard shortcuts ---
  bool? _sendShortcutsHere;
  bool _hookPermissionBlocked = false;
  bool get hookPermissionBlocked => _hookPermissionBlocked;
  bool askedKeyboardPermission = false;

  bool get sendShortcuts =>
      _hookPermissionBlocked ? false : (_sendShortcutsHere ?? keyboard.sendSystemShortcuts);

  // --- Appearance (synced from main window's BuildContext) ---
  bool? _dark;
  int? _accentIndex;
  String? _lang;
  int? _hostProfileIndex;
  bool _macShortcuts = defaultTargetPlatform == TargetPlatform.macOS;
  bool _hasFilesHandler = false;

  // --- UI / host-bridge callbacks bound by main SessionPreviewPage ---
  Future<void> Function(bool enable, {String? inputUid, bool installDriver})? onSetMicrophone;
  VoidCallback? onSendSas;
  ValueChanged<int?>? onSetBitrate;
  ValueChanged<String>? onSetVideoCodec;
  ValueChanged<String>? onSetDisplayMode;
  VoidCallback? onAddVirtualDisplay;
  VoidCallback? onOpenUnlockDialog;
  VoidCallback? onOpenShortcutSettings;
  VoidCallback? onOpenSingleWindowPicker;
  VoidCallback? onOpenFiles;
  VoidCallback? onDisconnect;
  VoidCallback? onTargetReconfigured;
  VoidCallback? onMenuCloseRequested;
  void Function(String message, {bool error, String? actionLabel, VoidCallback? onAction})? onToast;
  void Function(String viewportId, ViewportKind kind, int slot, int epoch)?
  onChildViewportAttached;
  ViewportMetricsHandler? onChildViewportMetrics;
  void Function(String viewportId, String reason)? onChildViewportDetached;

  LocalSessionClient createLocalClient() => LocalSessionClient(this);

  void updateStrings(S Function() strings) {
    _strings = strings;
    unlock.strings = strings();
  }

  void syncRuntimeFlags({
    required bool controlsReady,
    required bool canControl,
    required bool hasFilesHandler,
  }) {
    if (_controlsReady == controlsReady &&
        _canControl == canControl &&
        _hasFilesHandler == hasFilesHandler) {
      return;
    }
    _controlsReady = controlsReady;
    _canControl = canControl;
    _hasFilesHandler = hasFilesHandler;
    _publishStates(notifyChange: false);
  }

  void syncAppearance({
    required bool dark,
    required int accentIndex,
    required String lang,
    required int hostProfileIndex,
    required bool macShortcuts,
  }) {
    multiScreen.syncTheme(
      dark: dark,
      accent: accentIndex,
      lang: lang,
      profile: hostProfileIndex,
    );
    if (_dark == dark &&
        _accentIndex == accentIndex &&
        _lang == lang &&
        _hostProfileIndex == hostProfileIndex &&
        _macShortcuts == macShortcuts) {
      return;
    }
    _dark = dark;
    _accentIndex = accentIndex;
    _lang = lang;
    _hostProfileIndex = hostProfileIndex;
    _macShortcuts = macShortcuts;
    _publishStates(notifyChange: false);
  }

  Future<void> restorePreferences() async {
    await preferences.load();
    if (_disposed) return;
    multiScreen.restoreLayout = preferences.read<String>('displayWindows');
    _syncDisplayTabs();
    _localCursor =
        preferences.read<bool>('localCursor', legacyKey: _cursorLegacyKey) ?? _localCursor;
    _showNetworkOverlay =
        preferences.read<bool>('showNetwork', legacyKey: _networkLegacyKey) ?? _showNetworkOverlay;
    _playSound = preferences.read<bool>('playSound') ?? _playSound;
    _lastNonZeroVolume =
        preferences.read<int>('lastNonZeroVolume')?.clamp(1, 100) ?? _lastNonZeroVolume;
    _preferredBitrate = preferences.read<int>('bitrate') ?? _preferredBitrate;
    _preferredStreamLimit = readStreamResolution(preferences.read<String>('streamLimit'));
    _smooth = preferences.read<bool>('smooth') ?? _smooth;
    final inputUid = preferences.read<String>('microphoneInputUid');
    if (inputUid != null && inputUid.isNotEmpty) _micInputUid = inputUid;
    _preferencesReady = true;
    _publishStates();
  }

  void setPreviewConnected() {
    if (!_connecting) return;
    _connecting = false;
    _publishStates();
  }

  void onPhase(RemotePhase nextPhase, String? message) {
    _phase = nextPhase;
    if (nextPhase == RemotePhase.connecting) _problem = null;
    if (message != null) _problem = message;
    _connecting = nextPhase != RemotePhase.streaming;
    if (nextPhase == RemotePhase.failed || nextPhase == RemotePhase.ended) {
      clearMicrophone();
    } else if (nextPhase != RemotePhase.streaming) {
      setMicrophoneStopped();
    }
    _publishStates();
  }

  void resetForReconnectGeneration() {
    displays.reset();
    stats.value = const RemoteStats();
    _viewportStreamStats.clear();
    _phase = RemotePhase.connecting;
    _connecting = true;
    _problem = null;
    clearMicrophone();
    _publishStates();
  }

  void setAssistProblem(String? problem) {
    _assistProblem = problem;
    _publishStates();
  }

  void applyAssistVerificationCode(String code, {required bool save}) {
    final current = _remote;
    if (current == null) return;
    displays.reset();
    _remote = current.withVerificationCode(code, save: save);
    _phase = RemotePhase.connecting;
    _problem = null;
    _assistProblem = null;
    clearMicrophone();
    onTargetReconfigured?.call();
    _publishStates();
  }

  void toggleViewMode() {
    final current = _remote;
    if (current == null) return;
    displays.reset();
    launcher.reset();
    _remote = current.withMode(viewOnly ? 'control' : 'view');
    _switched = true;
    stats.value = RemoteStats(since: stats.value.since);
    _phase = RemotePhase.connecting;
    _connecting = true;
    clearMicrophone();
    onMenuCloseRequested?.call();
    onTargetReconfigured?.call();
    _publishStates();
  }

  void setShowNetworkOverlay(bool show) {
    if (_showNetworkOverlay == show) {
      onMenuCloseRequested?.call();
      return;
    }
    _showNetworkOverlay = show;
    preferences.write('showNetwork', show, legacyKey: _networkLegacyKey);
    onMenuCloseRequested?.call();
    _publishStates();
  }

  void toggleNetworkOverlay() => setShowNetworkOverlay(!_showNetworkOverlay);

  void setLocalCursor(bool local) {
    _localCursor = local;
    preferences.write('localCursor', local, legacyKey: _cursorLegacyKey);
    onMenuCloseRequested?.call();
    _publishStates();
  }

  void setSmooth(bool on) {
    _smooth = on;
    preferences.write('smooth', on);
    onMenuCloseRequested?.call();
    _publishStates();
  }

  void setPreferredBitrate(int? bitrate) {
    final saved = bitrate ?? 0;
    _preferredBitrate = saved;
    preferences.write('bitrate', saved);
    onMenuCloseRequested?.call();
    onSetBitrate?.call(bitrate);
    _publishStates();
  }

  void setPreferredStreamLimit(Size? limit) {
    _preferredStreamLimit = limit;
    preferences.write('streamLimit', limit == null ? 'auto' : resolutionLabel(limit));
    onMenuCloseRequested?.call();
    _publishStates();
  }

  void toggleSendShortcuts() {
    final send = !sendShortcuts;
    _sendShortcutsHere = send;
    _hookPermissionBlocked = false;
    askedKeyboardPermission = false;
    onMenuCloseRequested?.call();
    _publishStates();
  }

  void onHookUnavailable(String reason) {
    if (reason == 'permission') {
      _hookPermissionBlocked = true;
    } else {
      _sendShortcutsHere = false;
    }
    _publishStates();
  }

  void clearHookPermissionBlock() {
    if (!_hookPermissionBlocked) return;
    _hookPermissionBlocked = false;
    _publishStates();
  }

  // --- Audio & volume ---
  void setVolume(double v, {required bool commit}) {
    final level = v.round().clamp(0, 100);
    if (level > 0) _lastNonZeroVolume = level;
    final wantPlay = level > 0;
    if (_remote == null) {
      _previewVolume = v.clamp(0, 100);
      _playSound = wantPlay;
      if (commit) _savePlayback();
      _publishStates();
      return;
    }
    if (wantPlay != _playSound) _playSound = wantPlay;
    if (security.can('volume')) {
      final now = DateTime.now();
      if (commit ||
          _lastVolumeSent == null ||
          now.difference(_lastVolumeSent!) >= const Duration(milliseconds: 80)) {
        _lastVolumeSent = now;
        security.update(() {}, setVolume: level);
      }
    }
    if (commit) _savePlayback();
    _publishStates();
  }

  void toggleSoundMute() {
    if (_remote == null) {
      if (_playSound && _previewVolume > 0) {
        _lastNonZeroVolume = _previewVolume.round().clamp(1, 100);
        _playSound = false;
      } else {
        _playSound = true;
        if (_previewVolume <= 0) _previewVolume = _lastNonZeroVolume.toDouble();
      }
      _savePlayback();
      _publishStates();
      return;
    }
    final supportsVolume = security.supports != null && security.can('volume');
    final current = security.volume ?? 0;
    final isAudible = _playSound && (!supportsVolume || current > 0);
    if (isAudible) {
      if (supportsVolume && current > 0) _lastNonZeroVolume = current;
      _playSound = false;
      if (supportsVolume) security.update(() {}, setVolume: 0);
    } else {
      final restore = _lastNonZeroVolume.clamp(10, 100);
      _playSound = true;
      if (supportsVolume) security.update(() {}, setVolume: restore);
    }
    _savePlayback();
    _publishStates();
  }

  void _savePlayback() {
    preferences.write('playSound', _playSound);
    preferences.write('lastNonZeroVolume', _lastNonZeroVolume);
  }

  // --- Microphone ---
  void clearMicrophone() {
    _micAvailable = false;
    setMicrophoneStopped();
  }

  void setMicrophoneStopped() {
    _micEnabled = false;
    _micStarting = false;
    _micInstalling = false;
  }

  void onMicrophoneEvent(Map<String, Object?> event, {bool menuOpen = false}) {
    if (_disposed || !ORRemote.microphoneSupported) return;
    switch (event['kind']) {
      case 'microphone-available':
        _micAvailable = true;
        if (menuOpen) unawaited(refreshMicInputs());
        _publishStates();
      case 'microphone-unavailable':
        clearMicrophone();
        _publishStates();
      case 'microphone-setup':
        if (!_micStarting || !_micInstalling) return;
        onToast?.call(
          _strings().micInstallOnHost(
            windows: _remote?.platform == 'windows',
            linux: _remote?.platform == 'linux',
          ),
        );
      case 'microphone-state':
        final enabled = event['enabled'] == true;
        if (enabled && !_micStarting && !_micEnabled) return;
        _micEnabled = enabled;
        _micStarting = false;
        _micInstalling = false;
        _publishStates();
        if (event['error'] case final String error) {
          final s = _strings();
          final install = const {
            'no-virtual-device',
            'windows-virtual-device-missing',
          }.contains(error);
          onToast?.call(
            s.microphoneError(error),
            error: true,
            actionLabel: install ? s.micInstallButton : null,
            onAction: install ? () => toggleMicrophone(installDriver: true) : null,
          );
        }
    }
  }

  void toggleMicrophone({bool installDriver = false}) {
    if (!canToggleMic || onSetMicrophone == null) return;
    final enable = !_micEnabled && !_micStarting;
    if (installDriver && !enable) return;
    onMenuCloseRequested?.call();
    if (enable) {
      _micStarting = true;
      _micInstalling = installDriver;
    } else {
      setMicrophoneStopped();
    }
    _publishStates();
    unawaited(
      onSetMicrophone!(
        enable,
        inputUid: _micInputUid,
        installDriver: installDriver,
      ),
    );
  }

  Future<void> refreshMicInputs() async {
    if (!_micAvailable) return;
    final devices = await ORRemote.microphoneInputs();
    if (!_disposed && _micAvailable) {
      _micInputs = devices;
      _publishStates();
    }
  }

  void selectMicInput(String? uid) {
    if (!canToggleMic || _micInstalling || uid == _micInputUid) return;
    final restart = _micEnabled || _micStarting;
    preferences.write('microphoneInputUid', uid ?? '');
    _micInputUid = uid;
    onMenuCloseRequested?.call();
    if (restart) {
      _micEnabled = false;
      _micStarting = true;
    }
    _publishStates();
    if (restart) {
      unawaited(onSetMicrophone?.call(true, inputUid: uid, installDriver: false));
    }
  }

  String? microphoneUnavailableReason(S s) {
    if (canToggleMic) return null;
    if (_remote?.platform == 'linux') return s.micLinuxUnsupported;
    return viewOnly ? s.micControlOnly : s.micUnsupported;
  }

  // --- Stream tokens & per-window viewport stats ---
  void setStreamToken(String viewportId, String? token) {
    if (token == null || token.isEmpty) {
      _streamTokens.remove(viewportId);
    } else {
      _streamTokens[viewportId] = token;
    }
    if (viewportId == 'main') {
      mainViewportState.value = _buildMainViewportState();
    } else if (ipcHub.attachedViewportIds.contains(viewportId)) {
      final vp = viewportStateFor(viewportId);
      if (vp != null) unawaited(ipcHub.pushViewport(viewportId, vp));
    }
  }

  String? streamTokenFor(String viewportId) => _streamTokens[viewportId];

  void updateViewportStreamStats(String viewportId, WindowStreamStats streamStats) {
    _viewportStreamStats[viewportId] = streamStats;
    if (viewportId == 'main') {
      mainViewportState.value = _buildMainViewportState();
    } else if (ipcHub.attachedViewportIds.contains(viewportId)) {
      unawaited(ipcHub.pushStats(viewportId, streamStats, stats.value));
    }
  }

  WindowStreamStats streamStatsFor(String viewportId) {
    if (viewportId == 'main') {
      final st = stats.value;
      return WindowStreamStats(
        fps: st.fps,
        kbps: st.kbps,
        size: st.size,
        codec: st.codec,
        encoder: st.encoder,
        decoder: st.decoder,
        capture: st.capture,
        frameLatencyMs: st.frameLatencyMs,
        decodeMs: st.decodeMs,
      );
    }
    if (viewportId.startsWith('display:')) {
      final slot = int.tryParse(viewportId.substring('display:'.length)) ?? -1;
      if (slot == 0) return streamStatsFor('main');
      return _viewportStreamStats[viewportId] ??
          multiScreen.screenStats[slot] ??
          const WindowStreamStats();
    }
    if (viewportId.startsWith('window:')) {
      final slot = int.tryParse(viewportId.substring('window:'.length)) ?? -1;
      final ws = remoteWindows.stats[slot];
      final stream = remoteWindows.streams.where((s) => s.slot == slot).firstOrNull;
      if (ws == null && stream == null) {
        return _viewportStreamStats[viewportId] ?? const WindowStreamStats();
      }
      final winFps = (ws?.outputFps ?? 0) > 0
          ? ws!.outputFps
          : (ws?.sentFps ?? ws?.decodeFps ?? ws?.encodeFps);
      final kbps = (ws?.sentBps ?? 0) > 0 ? ws!.sentBps! / 1000.0 : null;
      final enc = (ws?.encoder?.isNotEmpty == true) ? ws!.encoder : stream?.encoder;
      final cod = (ws?.codec?.isNotEmpty == true) ? ws!.codec : stream?.codec;
      final cap = (ws?.capture?.isNotEmpty == true) ? ws!.capture : stream?.capture;
      return WindowStreamStats(
        fps: winFps,
        outputFps: ws?.outputFps,
        kbps: kbps,
        size: ws?.videoSize ??
            (stream != null
                ? Size(
                    stream.effectiveCanvasSize.width * (stream.scale > 0 ? stream.scale : 1.0),
                    stream.effectiveCanvasSize.height * (stream.scale > 0 ? stream.scale : 1.0),
                  )
                : null),
        codec: cod,
        encoder: enc,
        decoder: ws?.decoder,
        capture: cap,
        frameLatencyMs: ws?.frameLatencyMs,
        decodeMs: ws?.decodeMs,
      );
    }
    return _viewportStreamStats[viewportId] ?? const WindowStreamStats();
  }

  WindowViewportState? viewportStateFor(String viewportId) {
    if (viewportId == 'main') return _buildMainViewportState();
    final shared = stats.value;
    if (viewportId.startsWith('display:')) {
      final slot = int.tryParse(viewportId.substring('display:'.length)) ?? -1;
      final tile = multiScreen.tiles.where((t) => t.slot == slot).firstOrNull;
      final displayId = tile?.id;
      final label = displayId != null
          ? (multiScreen.labels[displayId] ?? '屏幕 ${slot + 1}')
          : '屏幕 ${slot + 1}';
      final stream = streamStatsFor(viewportId);
      return WindowViewportState(
        viewportId: viewportId,
        kind: ViewportKind.display,
        slot: slot,
        epoch: multiScreen.epoch,
        displayId: displayId,
        title: label,
        streamToken: _streamTokens[viewportId],
        textureId: tile?.texture,
        streamStats: stream,
        stats: stream.mergeWithShared(shared, isMain: slot == 0),
        remoteLogicalSize: tile?.bounds.size,
        remoteCanvasSize: tile?.bounds.size,
      );
    }
    if (viewportId.startsWith('window:')) {
      final slot = int.tryParse(viewportId.substring('window:'.length)) ?? -1;
      final win = remoteWindows.streams.where((s) => s.slot == slot).firstOrNull;
      if (win == null) return null;
      final item = remoteWindows.windows.where((w) => w.windowId == win.windowId).firstOrNull;
      final iconKey = item?.iconKey ?? 'pid_${win.pid}';
      final iconBytes = remoteWindows.icons[iconKey];
      final stream = streamStatsFor(viewportId);
      return WindowViewportState(
        viewportId: viewportId,
        kind: ViewportKind.appWindow,
        slot: win.slot,
        epoch: win.epoch,
        windowId: win.windowId,
        appName: win.appName,
        title: win.title.isNotEmpty ? win.title : win.appName,
        iconKey: iconKey,
        iconBytes: iconBytes,
        streamToken: _streamTokens[viewportId],
        streamStats: stream,
        stats: stream.mergeWithShared(shared),
        minimized: win.minimized,
        secureDesktop: win.isSecureDesktop,
        remoteLogicalSize: Size(
          win.width > 0 ? win.width.toDouble() : 800,
          win.height > 0 ? win.height.toDouble() : 600,
        ),
        remoteCanvasSize: win.effectiveCanvasSize,
        contentOrigin: Offset(win.contentX.toDouble(), win.contentY.toDouble()),
      );
    }
    return null;
  }

  // --- Command router ---
  Future<void> dispatch(SessionCommand command) async {
    if (_disposed) return;
    switch (command.name) {
      case 'cmd.toggleNetworkOverlay':
        setShowNetworkOverlay(command.args['show'] == true);
      case 'cmd.setViewMode':
        final wantView = command.args['viewOnly'] == true;
        if (wantView != viewOnly) toggleViewMode();
      case 'cmd.setLocalCursor':
        setLocalCursor(command.args['local'] != false);
      case 'cmd.toggleSendShortcuts':
        toggleSendShortcuts();
      case 'cmd.openShortcutSettings':
        onMenuCloseRequested?.call();
        onOpenShortcutSettings?.call();
      case 'cmd.sendSas':
        onMenuCloseRequested?.call();
        onSendSas?.call();
      case 'cmd.audio.microphone':
        toggleMicrophone(installDriver: command.args['installDriver'] == true);
      case 'cmd.audio.micInput':
        selectMicInput(command.args['uid'] as String?);
      case 'cmd.audio.volume':
        final level = (command.args['level'] as num?)?.toDouble() ?? 0;
        setVolume(level, commit: command.args['commit'] == true);
      case 'cmd.audio.toggleMute':
        toggleSoundMute();
      case 'cmd.security.update':
        final privacy = command.args['privacy'] as String?;
        final muted = command.args['muted'];
        final autoLock = command.args['autoLock'];
        final restoreSound = command.args['restoreSound'];
        final vol = (command.args['volume'] as num?)?.toInt();
        security.update(() {
          if (privacy != null) security.privacy = privacy;
          if (muted is bool) security.muted = muted;
          if (autoLock is bool) security.autoLock = autoLock;
          if (restoreSound is bool) security.restoreSound = restoreSound;
        }, setVolume: vol);
      case 'cmd.security.unlock':
        onOpenUnlockDialog?.call();
      case 'cmd.quality.bitrate':
        setPreferredBitrate((command.args['bps'] as num?)?.toInt());
      case 'cmd.quality.streamLimit':
        if (command.args['auto'] == true) {
          setPreferredStreamLimit(null);
        } else {
          final w = (command.args['width'] as num?)?.toDouble();
          final h = (command.args['height'] as num?)?.toDouble();
          if (w != null && h != null && w > 0 && h > 0) {
            setPreferredStreamLimit(Size(w, h));
          }
        }
      case 'cmd.quality.codec':
        if (command.args['codec'] case final String codec) {
          onMenuCloseRequested?.call();
          onSetVideoCodec?.call(codec);
        }
      case 'cmd.quality.smooth':
        setSmooth(command.args['on'] == true);
      case 'cmd.display.select':
        if (command.args['displayId'] case final String id) {
          if (multiScreen.split) {
            multiScreen.selectTab(id);
          } else {
            final target = displays.screens.where((d) => d.id == id).firstOrNull;
            if (target != null) displays.select(target);
          }
        }
      case 'cmd.display.next':
        displays.next();
      case 'cmd.display.addVirtual':
        if (displays.canAdd && !viewOnly) onAddVirtualDisplay?.call();
      case 'cmd.display.remove':
        if (command.args['displayId'] case final String id) {
          final target = displays.screens.where((d) => d.id == id).firstOrNull;
          if (target != null && !displays.busy) displays.remove(target);
        }
      case 'cmd.display.mode':
        if (command.args['modeId'] case final String modeId) {
          onMenuCloseRequested?.call();
          onSetDisplayMode?.call(modeId);
        }
      case 'cmd.multiscreen.mode':
        final name = command.args['mode'] as String?;
        final mode = MultiScreenMode.values.where((m) => m.name == name).firstOrNull;
        if (mode != null && multiScreen.available && !displays.busy) {
          onMenuCloseRequested?.call();
          multiScreen.choose(mode);
        }
      case 'cmd.multiscreen.detach':
        if (command.args['displayId'] case final String id) {
          multiScreen.detach(id);
        }
      case 'cmd.multiscreen.dock':
        if (command.args['displayId'] case final String id) {
          multiScreen.dock(id);
        }
      case 'cmd.window.picker':
        onMenuCloseRequested?.call();
        onOpenSingleWindowPicker?.call();
      case 'cmd.window.focus':
        if ((command.args['slot'] as num?)?.toInt() case final int slot) {
          final epoch = (command.args['epoch'] as num?)?.toInt() ??
              remoteWindows.streams.where((s) => s.slot == slot).firstOrNull?.epoch ??
              0;
          remoteWindows.focusWindow(slot, epoch);
        }
      case 'cmd.window.close':
        if ((command.args['slot'] as num?)?.toInt() case final int slot) {
          final epoch = (command.args['epoch'] as num?)?.toInt() ??
              remoteWindows.streams.where((s) => s.slot == slot).firstOrNull?.epoch ??
              0;
          remoteWindows.closeWindow(slot, epoch);
        }
      case 'cmd.window.returnFullscreen':
        remoteWindows.returnToFullscreen();
      case 'cmd.files.open':
        onMenuCloseRequested?.call();
        onOpenFiles?.call();
      case 'cmd.menu.refresh':
        unawaited(keyboard.load());
        unawaited(refreshMicInputs());
      case 'cmd.disconnect':
        onDisconnect?.call();
    }
  }

  // --- Internal synchronization ---
  void _syncDisplayTabs() {
    multiScreen.updateDisplays(
      {for (final d in displays.screens) d.id: displays.label(S.ofSystem, d)},
      displays.active?.id,
      busy: displays.busy,
    );
  }

  void _onDisplaysChanged() {
    _syncDisplayTabs();
    _publishStates();
  }

  void _onRemoteWindowsChanged() {
    _publishStates();
    for (final vpId in ipcHub.attachedViewportIds.toList()) {
      if (!vpId.startsWith('window:')) continue;
      final vp = viewportStateFor(vpId);
      if (vp != null) unawaited(ipcHub.pushViewport(vpId, vp));
    }
  }

  void _onStatsChanged() {
    multiScreen.rtt = stats.value.rtt;
    mainViewportState.value = _buildMainViewportState();
    sharedState.value = _buildSharedState();
  }

  void _onSubStateChanged() => _publishStates();

  void _pushAllChildStats() {
    if (_disposed || ipcHub.attachedCount == 0) return;
    final shared = stats.value;
    for (final vpId in ipcHub.attachedViewportIds.toList()) {
      unawaited(ipcHub.pushStats(vpId, streamStatsFor(vpId), shared));
    }
  }

  void _publishStates({bool notifyChange = true}) {
    if (_disposed) return;
    final nextShared = _buildSharedState();
    sharedState.value = nextShared;
    mainViewportState.value = _buildMainViewportState();
    unawaited(ipcHub.broadcastShared(nextShared));
    if (notifyChange) notifyListeners();
  }

  SessionSharedState _buildSharedState() {
    final s = _strings();
    final nextShortcut =
        keyboard.local[LocalShortcut.nextDisplay]!
            .caps(mac: _macShortcuts)
            .join(_macShortcuts ? '' : '+');
    final viewShortcut =
        keyboard.local[LocalShortcut.toggleView]!
            .caps(mac: _macShortcuts)
            .join(_macShortcuts ? '' : '+');
    final fullScreenShortcut = LocalShortcut.fullScreen.available
        ? keyboard.local[LocalShortcut.fullScreen]!.caps(mac: false).join('+')
        : 'fn F';
    return SessionSharedState(
      sessionId: sessionId,
      deviceName: deviceName,
      isLive: isLive,
      viewOnly: viewOnly,
      controlsReady: _controlsReady,
      phase: _phase,
      remotePlatform: _remote?.platform,
      canControl: _canControl,
      dark: _dark,
      accentIndex: _accentIndex,
      lang: _lang,
      hostProfileIndex: _hostProfileIndex,
      showNetworkOverlay: _showNetworkOverlay,
      security: SessionSecuritySnapshot.fromSecurity(
        security,
        unlockApplicable: !viewOnly && unlock.applicable,
        unlockLabel: !viewOnly && unlock.applicable ? unlock.label(s) : null,
        unlockVerificationLabel:
            unlock.offersVerification ? unlock.verificationLabel(s) : null,
      ),
      displaysReady: displays.ready,
      displaysBusy: displays.busy,
      displaysCanAdd: displays.canAdd && !viewOnly,
      displaysCapacity: displays.capacity,
      displaysShowProgress: displays.showProgress,
      activeDisplayId: displays.active?.id,
      displays: List.unmodifiable([
        for (final d in displays.screens)
          SessionDisplayItem(
            id: d.id,
            label: displays.label(s, d),
            virtual: d.virtual,
            canRemove: d.canRemove,
            width: d.size.width.round(),
            height: d.size.height.round(),
            primary: d.primary,
            active: d.id == displays.active?.id,
            refreshMilliHz: d.currentMode?.refreshMilliHz,
            scale: d.systemScale,
          ),
      ]),
      multiScreenAvailable: multiScreen.available,
      multiScreenMode: multiScreen.mode,
      multiScreenChanging: multiScreen.changing,
      multiScreenPending: multiScreen.pending,
      multiScreenEpoch: multiScreen.epoch,
      multiScreenOutsideIds: Set.unmodifiable(multiScreen.layout.outside),
      multiScreenSelectedMainId: multiScreen.mainTile?.id ?? displays.active?.id,
      playSound: _playSound,
      previewVolume: _previewVolume,
      micAvailable: _micAvailable,
      micEnabled: _micEnabled,
      micStarting: _micStarting,
      micInstalling: _micInstalling,
      micInputUid: _micInputUid,
      micInputs: List.unmodifiable([
        for (final item in _micInputs)
          MicInputItem(uid: item.uid, name: item.name),
      ]),
      localCursor: _localCursor,
      sendShortcuts: sendShortcuts && !viewOnly,
      nextDisplayShortcut: nextShortcut,
      viewModeShortcut: viewShortcut,
      fullScreenShortcut: fullScreenShortcut,
      preferredBitrate: _preferredBitrate,
      preferredStreamLimit: _preferredStreamLimit,
      smooth: _smooth,
      remoteWindowsAvailable: remoteWindows.available,
      openWindowCount: remoteWindows.streams.length,
      canOpenFiles: _hasFilesHandler && _remote != null && _canControl,
      sharedStats: stats.value,
      since: since,
    );
  }

  WindowViewportState _buildMainViewportState() {
    final mainStream = streamStatsFor('main');
    return WindowViewportState(
      viewportId: 'main',
      kind: ViewportKind.main,
      slot: 0,
      epoch: multiScreen.epoch,
      displayId: multiScreen.mainTile?.id ?? displays.active?.id,
      title: deviceName,
      streamToken: _streamTokens['main'],
      streamStats: mainStream,
      stats: stats.value,
      canFullScreen: true,
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _statsPushTimer?.cancel();
    unawaited(ipcHub.closeSession(reason: 'coordinator_disposed'));
    keyboard.removeListener(_onSubStateChanged);
    security.removeListener(_onSubStateChanged);
    unlock.removeListener(_onSubStateChanged);
    displays.removeListener(_onDisplaysChanged);
    multiScreen.removeListener(_onSubStateChanged);
    remoteWindows.removeListener(_onRemoteWindowsChanged);
    stats.removeListener(_onStatsChanged);
    sharedState.dispose();
    mainViewportState.dispose();
    streamStalls.dispose();
    stats.dispose();
    security.dispose();
    unlock.dispose();
    displays.dispose();
    multiScreen.dispose();
    remoteWindows.dispose();
    if (_ownsLauncher) launcher.dispose();
    keyboard.dispose();
    super.dispose();
  }
}

/// Zero-copy in-memory [SessionViewClient] used by the main session window.
class LocalSessionClient implements SessionViewClient {
  LocalSessionClient(this.coordinator);

  final SessionCoordinator coordinator;

  @override
  ValueListenable<SessionSharedState> get shared => coordinator.sharedState;

  @override
  ValueListenable<WindowViewportState> get viewport => coordinator.mainViewportState;

  @override
  Future<void> dispatch(SessionCommand command) => coordinator.dispatch(command);

  @override
  void reportViewportMetrics({
    required double width,
    required double height,
    required double scale,
    required bool fullScreen,
    required bool visible,
  }) {}

  @override
  Future<void> detach({required String reason}) =>
      coordinator.dispatch(SessionCommand.disconnect());

  @override
  void dispose() {}
}
