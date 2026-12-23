// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show Uint8List, kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../keyboard.dart';
import '../strings.dart';
import 'keyboard_settings.dart';
import 'remote_screen.dart';
import 'session/app_launcher.dart';
import 'session/assist_code_prompt.dart';
import 'session/detached_toolbar.dart';
import 'session/session_views.dart';
import 'session/reconnect.dart';
import 'session/session_chrome.dart';
import 'session/session_connection.dart';
import 'session/session_coordinator.dart';
import 'session/session_hint.dart';
import 'session/session_ipc_protocol.dart';
import 'session/session_multiscreen.dart';
import 'session/session_preferences.dart';
import 'session/session_viewport_manager.dart';
import 'session/session_window_shell.dart';
import 'session/session_windows.dart';
import 'session/stream_stall_popup.dart';

export 'session/control_center.dart';
export 'session/session_security.dart';

/// Desktop remote session: main window powered by [SessionCoordinator],
/// [LocalSessionClient], and [SessionWindowShell].
class SessionPreviewPage extends StatefulWidget {
  const SessionPreviewPage({
    super.key,
    this.deviceName = 'WIN-OFFICE-PC',
    this.seed = 0,
    this.wallpaper,
    this.onExit,
    this.onFiles,
    this.leadingInset = 0,
    this.trailing,
    this.menuOpen = true,
    this.connecting = false,
    this.remote,
    this.preferenceHost,
    this.launcher,
    this.connection = const SessionConnection(),
    this.mainWindowId,
    this.bindIpcHandler,
  });
  final String deviceName;
  final int seed;

  /// The remote device's wallpaper (JPEG), shown until its screen streams.
  final Uint8List? wallpaper;
  final VoidCallback? onExit;
  final void Function(RemoteTarget target, bool relayOnly)? onFiles;

  /// Session window with an immersive title bar: room for the macOS traffic
  /// lights on the left, and the Windows caption buttons on the right. The
  /// bar then moves the window.
  final double leadingInset;
  final Widget? trailing;

  /// Whether the control centre starts open (the preview shows it).
  final bool menuOpen;

  /// Start with the "初始化连接" screen: the remote wallpaper, heavily
  /// blurred, with a spinner card. Until the screen streams it lifts after a
  /// moment; then it will wait for the real connection.
  final bool connecting;

  /// A real session: the remote screen streams in place of the wallpaper
  /// and the connecting screen stays up until it does.
  final RemoteTarget? remote;
  final SessionPreferenceHost? preferenceHost;
  final SessionAppLauncher? launcher;
  final SessionConnection connection;
  final String? mainWindowId;
  final void Function(bool Function(String method, Object? arguments)? handler)?
  bindIpcHandler;

  @override
  State<SessionPreviewPage> createState() => _SessionPreviewPageState();
}

class _SessionPreviewPageState extends State<SessionPreviewPage>
    with WidgetsBindingObserver {
  late final SessionCoordinator _coordinator;
  late final LocalSessionClient _localClient;
  late final SessionViewportManager _viewportManager;
  final _shellKey = GlobalKey<SessionWindowShellState>();
  final _menuCloseSignal = ValueNotifier<int>(0);
  var _remoteKey = GlobalKey<RemoteScreenState>();
  Timer? _connectTimer;
  bool _menuOpen = false;
  bool _menuMounted = false;

  final _hdrFloatingBall = GlobalKey();
  final _hdrMicrophoneButton = GlobalKey();
  final _hdrNetworkOverlay = GlobalKey();
  VoidCallback? _dismissDisplayHint;
  final _hdrLaunchNotice = GlobalKey();
  final _hdrReconnect = GlobalKey();
  final _hdrStallNotice = GlobalKey();
  final _hdrSessionNotice = GlobalKey();

  ToolbarHost? _toolbarHost;
  bool _tiled = false;
  bool _autoFull = false;

  Future<void> _retryAssistCode(String problem) async {
    final remote = _coordinator.remote;
    if (remote == null || _coordinator.assistPromptOpen) return;
    _coordinator.setAssistProblem(problem);
    _coordinator.assistPromptOpen = true;
    final result = await showAssistCodePrompt(
      context,
      deviceName: widget.deviceName,
      canSave: remote.fromFavorite,
      save: remote.useFavoriteCode || remote.saveFavoriteCode,
      problem: problem,
    );
    _coordinator.assistPromptOpen = false;
    if (!mounted || result == null) return;
    final (code, save) = result;
    _coordinator.applyAssistVerificationCode(code, save: save);
  }

  void _onLocalShortcut(LocalShortcut shortcut) {
    switch (shortcut) {
      case LocalShortcut.nextDisplay:
        _coordinator.displays.next();
      case LocalShortcut.toggleView:
        _coordinator.toggleViewMode();
      case LocalShortcut.fullScreen:
        unawaited(OpenRemoteNative.toggleFullScreen());
      case LocalShortcut.miniWindow:
      case LocalShortcut.toolbar:
      case LocalShortcut.annotate:
        break;
    }
  }

  void _onHookUnavailable(String reason) {
    if (!mounted) return;
    _coordinator.onHookUnavailable(reason);
    if (reason == 'permission' && !_coordinator.askedKeyboardPermission) {
      _coordinator.askedKeyboardPermission = true;
      unawaited(showKeyboardPermissionDialog(context));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _coordinator.hookPermissionBlocked &&
        mounted) {
      _coordinator.clearHookPermissionBlock();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_menuOpen) _remoteKey.currentState?.focusPicture();
      });
    }
  }

  Future<void> _arrangeMain() async {
    final tile =
        _coordinator.multiScreen.split && _coordinator.multiScreen.layout.tile;
    if (_tiled == tile) return;
    _tiled = tile;
    if (tile) {
      final count = await OpenRemoteNative.monitorCount();
      if (!mounted || !_tiled || count < 2 || OpenRemoteNative.fullScreen.value) {
        return;
      }
      _autoFull = true;
      await OpenRemoteNative.toggleFullScreen();
    } else if (_autoFull) {
      _autoFull = false;
      if (OpenRemoteNative.fullScreen.value) {
        await OpenRemoteNative.toggleFullScreen();
      }
    }
  }

  void _syncAppearanceFromContext() {
    if (!mounted) return;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final accent = ORAccent.values.firstWhere(
      (a) =>
          (dark ? ORColors.dark(a) : ORColors.light(a)).accent ==
          context.or.colors.accent,
      orElse: () => ORAccent.blue,
    );
    final profileIdx = ORPlatformScope.of(context).host.index;
    final langCode = Localizations.localeOf(context).languageCode;
    final macShortcuts = Theme.of(context).platform == TargetPlatform.macOS;
    _coordinator.syncAppearance(
      dark: dark,
      accentIndex: accent.index,
      lang: langCode,
      hostProfileIndex: profileIdx,
      macShortcuts: macShortcuts,
    );
    _viewportManager.syncAppearance({
      'mode': dark ? ThemeMode.dark.name : ThemeMode.light.name,
      'accent': accent.name,
      'lang': langCode,
    });
  }

  Map<String, Object?> _toolbarRequest(String command) {
    if (command == 'center') {
      unawaited(_coordinator.dispatch(SessionCommand.refreshMenuContext()));
    }
    if (command == 'mic-off' &&
            (_coordinator.micEnabled || _coordinator.micStarting) ||
        command == 'mic-on' &&
            !_coordinator.micEnabled &&
            !_coordinator.micStarting) {
      _coordinator.toggleMicrophone();
    }
    if (command == 'add' &&
        _coordinator.displays.canAdd &&
        !_coordinator.viewOnly) {
      unawaited(_coordinator.displays.addWithDialog(context));
    }
    for (final mode in MultiScreenMode.values) {
      if (command == mode.name &&
          _coordinator.multiScreen.available &&
          !_coordinator.displays.busy) {
        _coordinator.multiScreen.choose(mode);
      }
    }
    _syncAppearanceFromContext();
    final dark = Theme.of(context).brightness == Brightness.dark;
    final accent = ORAccent.values.firstWhere(
      (a) =>
          (dark ? ORColors.dark(a) : ORColors.light(a)).accent ==
          context.or.colors.accent,
      orElse: () => ORAccent.blue,
    );
    final profileIdx = ORPlatformScope.of(context).host.index;
    final langCode = Localizations.localeOf(context).languageCode;
    final st = _coordinator.stats.value;
    final windowStats = <int, Map<String, Object?>>{};
    for (final entry in _coordinator.remoteWindows.stats.entries) {
      final ws = entry.value;
      final stream = _coordinator.remoteWindows.streams
          .where((s) => s.slot == entry.key)
          .firstOrNull;
      final winFps = (ws.outputFps ?? 0) > 0
          ? ws.outputFps
          : (ws.sentFps ?? ws.decodeFps);
      final enc = ws.encoder;
      final cod = ws.codec;
      windowStats[entry.key] = {
        'fps': ?winFps,
        'sentBps': ?ws.sentBps,
        'frameLatencyMs': ?ws.frameLatencyMs,
        'videoWidth': ?ws.videoWidth,
        'videoHeight': ?ws.videoHeight,
        'decoder': ?ws.decoder,
        'encoder': (enc != null && enc.isNotEmpty)
            ? enc
            : (stream?.encoder ?? ''),
        'codec': (cod != null && cod.isNotEmpty) ? cod : (stream?.codec ?? ''),
      };
    }
    final windowIcons = <int, Uint8List>{};
    for (final stream in _coordinator.remoteWindows.streams) {
      final item = _coordinator.remoteWindows.windows
          .where((w) => w.windowId == stream.windowId)
          .firstOrNull;
      final key = item?.iconKey ?? 'pid_${stream.pid}';
      final bytes = _coordinator.remoteWindows.icons[key];
      if (bytes != null && bytes.isNotEmpty) {
        windowIcons[stream.slot] = bytes;
      }
    }
    return {
      'device': _coordinator.viewOnly
          ? '${_coordinator.multiScreen.device} · ${S.of(context).viewMode}'
          : _coordinator.multiScreen.device,
      'profile': profileIdx,
      'dark': dark,
      'accent': accent.index,
      'lang': langCode,
      'warning': _coordinator.security.needsAttention,
      'mic': _coordinator.micEnabled,
      'micStarting': _coordinator.micStarting,
      'canMic': _coordinator.canToggleMic,
      'add': _coordinator.displays.canAdd && !_coordinator.viewOnly,
      'layout':
          _coordinator.multiScreen.available && !_coordinator.displays.busy,
      'mode': _coordinator.multiScreen.mode.name,
      'virtualIds': [
        for (final d in _coordinator.displays.screens)
          if (d.virtual) d.id,
      ],
      'since': (st.since ?? _coordinator.since).millisecondsSinceEpoch,
      'route': st.route,
      'protocol': st.protocol,
      'address': st.address,
      'remoteType': st.remoteType,
      'fps': st.fps,
      'kbps': st.kbps,
      'rtt': st.rtt,
      'loss': st.loss,
      'sizeWidth': st.size?.width,
      'sizeHeight': st.size?.height,
      'codec': st.codec,
      'encoder': st.encoder,
      'decoder': st.decoder,
      'frameLatencyMs': st.frameLatencyMs,
      'windowStats': windowStats,
      'windowIcons': windowIcons,
      'buttons': ORWindowChrome.linuxButtons?.value,
    };
  }

  List<ORMenuEntry>? _buildMainDisplayMenu(
    BuildContext context,
    S s,
    SessionSharedState shared,
    WindowViewportState viewport,
    VoidCallback closeMenu,
  ) {
    if (_coordinator.remote == null) return null;
    final mac = Theme.of(context).platform == TargetPlatform.macOS;
    final nextShortcut = _coordinator.keyboard.local[LocalShortcut.nextDisplay]!
        .caps(mac: mac)
        .join(mac ? '' : '+');
    return _coordinator.displays.menu(
      s,
      stats: _coordinator.stats.value,
      nextShortcut: nextShortcut,
      control: !_coordinator.viewOnly,
      multiScreen: _coordinator.multiScreen,
      onMultiScreen: (mode) {
        closeMenu();
        _coordinator.multiScreen.choose(mode);
      },
      onResolution: (choice) {
        closeMenu();
        unawaited(
          _coordinator.displays.chooseResolution(
            context,
            choice,
            (mode) => _remoteKey.currentState?.setDisplayMode(mode),
          ),
        );
      },
      onPhysicalMode: (mode) {
        closeMenu();
        _remoteKey.currentState?.setDisplayMode(mode);
      },
      onCustomResolution: (screen) {
        closeMenu();
        unawaited(_coordinator.displays.customResolution(context, screen));
      },
    );
  }

  @override
  void initState() {
    super.initState();
    _menuOpen = widget.menuOpen;
    _menuMounted = widget.menuOpen;
    WidgetsBinding.instance.addObserver(this);
    _coordinator = SessionCoordinator(
      deviceName: widget.deviceName,
      remote: widget.remote,
      preferenceHost: widget.preferenceHost,
      launcher: widget.launcher,
      connecting: widget.connecting,
      foreground: () =>
          widget.connection.enabled &&
          (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
              AppLifecycleState.resumed,
      onDisplayNotice: (message, retry) {
        if (!mounted) return null;
        return _dismissDisplayHint = showSessionHint(
          context,
          message,
          kind: SessionHintKind.error,
          actionLabel: retry == null ? null : S.of(context).retry,
          onAction: retry == null
              ? null
              : () {
                  if (mounted) retry();
                },
        );
      },
    );
    _localClient = _coordinator.createLocalClient();
    _viewportManager = SessionViewportManager(
      coordinator: _coordinator,
      mainWindowId: widget.mainWindowId,
    );
    _coordinator.onChildViewportAttached =
        _viewportManager.handleViewportAttached;
    _coordinator.onChildViewportDetached =
        _viewportManager.handleViewportDetached;
    widget.bindIpcHandler?.call(_viewportManager.handleWindowMethod);

    _coordinator.onSetMicrophone = (enable, {inputUid, installDriver = false}) {
      final screen = _remoteKey.currentState;
      if (screen == null) return Future.value();
      return screen.setMicrophone(
        enable,
        inputUid: inputUid,
        installDriver: installDriver,
      );
    };
    _coordinator.onSendSas = () => _remoteKey.currentState?.sendSas();
    _coordinator.onSetBitrate = (bps) => _remoteKey.currentState?.setBitrate(bps);
    _coordinator.onSetVideoCodec = (codec) =>
        _remoteKey.currentState?.setVideoCodec(codec);
    _coordinator.onSetDisplayMode = (mode) =>
        _remoteKey.currentState?.setDisplayMode(mode);
    _coordinator.onAddVirtualDisplay = () {
      if (mounted) unawaited(_coordinator.displays.addWithDialog(context));
    };
    _coordinator.onOpenUnlockDialog = () {
      if (mounted) _coordinator.unlock.show(context);
    };
    _coordinator.onOpenShortcutSettings = () {
      if (mounted) unawaited(showShortcutExceptionsDialog(context, _coordinator.keyboard));
    };
    _coordinator.onOpenSingleWindowPicker = () {
      if (mounted) {
        unawaited(
          showRemoteWindowPickerDialog(context, _coordinator.remoteWindows),
        );
      }
    };
    _coordinator.onOpenFiles = () {
      final remote = _coordinator.remote;
      if (widget.onFiles != null &&
          remote != null &&
          _remoteKey.currentState?.canControl == true) {
        widget.onFiles!(remote, _coordinator.stats.value.route == 'relay');
      }
    };
    _coordinator.onDisconnect = widget.onExit;
    _coordinator.onTargetReconfigured = () {
      if (mounted) {
        setState(() {
          _remoteKey = GlobalKey<RemoteScreenState>();
        });
      }
    };
    _coordinator.onMenuCloseRequested = () {
      if (mounted) _menuCloseSignal.value++;
    };
    _coordinator.onToast = (message, {error = false, actionLabel, onAction}) {
      if (!mounted) return;
      final screen = _remoteKey.currentState;
      showSessionHint(
        context,
        message,
        kind: error ? SessionHintKind.error : SessionHintKind.info,
        actionLabel: actionLabel,
        onAction: onAction == null
            ? null
            : () {
                if (_remoteKey.currentState == screen) onAction();
              },
      );
    };

    _coordinator.multiScreen.addListener(_arrangeMain);
    if (_coordinator.multiScreen.desktop && !kIsWeb) {
      if (usesSessionViews) {
        _coordinator.multiScreen.mountViewport = mountSessionView;
      } else {
        _toolbarHost = ToolbarHost(
          _toolbarRequest,
          menu: () =>
              _shellKey.currentState?.buildControlCenterEntries(
                context,
                S.of(context),
                _coordinator.sharedState.value,
                _coordinator.mainViewportState.value,
                OpenRemoteNative.fullScreen.value,
              ) ??
              const [],
        );
        _coordinator.multiScreen.toolbarPort = _toolbarHost!.name;
      }
    }

    unawaited(OpenRemoteNative.watchFullScreen());
    unawaited(_coordinator.keyboard.load());
    unawaited(_coordinator.restorePreferences());
    if (_coordinator.connecting && widget.remote == null) {
      _connectTimer = Timer(const Duration(milliseconds: 1500), () {
        if (mounted) _coordinator.setPreviewConnected();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _coordinator.updateStrings(() => S.of(context));
    _syncAppearanceFromContext();
  }

  @override
  void didUpdateWidget(covariant SessionPreviewPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _coordinator.onDisconnect = widget.onExit;
    if (oldWidget.mainWindowId != widget.mainWindowId) {
      _viewportManager.mainWindowId = widget.mainWindowId;
    }
    if (oldWidget.bindIpcHandler != widget.bindIpcHandler) {
      oldWidget.bindIpcHandler?.call(null);
      widget.bindIpcHandler?.call(_viewportManager.handleWindowMethod);
    }
    if (oldWidget.connection.generation == widget.connection.generation) return;
    _remoteKey = GlobalKey<RemoteScreenState>();
    _menuCloseSignal.value++;
    _coordinator.resetForReconnectGeneration();
  }

  @override
  void dispose() {
    widget.bindIpcHandler?.call(null);
    WidgetsBinding.instance.removeObserver(this);
    _connectTimer?.cancel();
    _dismissDisplayHint?.call();
    _coordinator.multiScreen.removeListener(_arrangeMain);
    _viewportManager.dispose();
    _toolbarHost?.dispose();
    _menuCloseSignal.dispose();
    _localClient.dispose();
    _coordinator.dispose();
    super.dispose();
  }

  /// This window's refresh rate caps the requested host cadence. If the
  /// viewer cannot report it, use the cadence advertised by the host.
  int? _displayFrameRate(BuildContext context) {
    final rate = View.maybeOf(context)?.display.refreshRate ?? 0;
    if (rate < 50) return null;
    int? best;
    for (final n in sessionFrameRates) {
      if (n <= rate + 1) best = n;
    }
    return best;
  }

  Widget? _connectionCover(BuildContext context) {
    final notice = widget.connection.notice;
    final opening = notice?.opening == true;
    if (notice?.coversPicture == true && !opening) {
      return SessionConnectingCover(
        key: const ValueKey('session-update-cover'),
        wallpaper: widget.wallpaper,
        seed: widget.seed,
        label: notice!.label,
        busy: notice.busy,
        progress: notice.progress,
        action: notice.onAction == null && notice.onClose == null
            ? null
            : SessionNoticeActions(
                notice: notice,
                closeLabel: S.of(context).close,
              ),
      );
    }
    if (!_coordinator.connecting && !opening) return null;
    if (_coordinator.phase == RemotePhase.switching) {
      return ReconnectOverlay(badgeKey: _hdrReconnect);
    }
    final s = S.of(context);
    final ended =
        _coordinator.phase == RemotePhase.failed ||
        _coordinator.phase == RemotePhase.ended;
    return SessionConnectingCover(
      // One card from the first check to the first picture. A new key for every
      // step made it flash.
      key: ValueKey(ended ? _coordinator.phase : 'session-connecting'),
      wallpaper: widget.wallpaper,
      seed: widget.seed,
      label: switch (_coordinator.phase) {
        RemotePhase.switching => s.reconnectingSession,
        RemotePhase.waiting when _coordinator.remote?.isAssist == true =>
          s.waitingApproval,
        RemotePhase.failed =>
          connectionMessage(_coordinator.problem ?? s.remoteFailed),
        RemotePhase.ended => _coordinator.problem ?? s.remoteEnded,
        _ =>
          widget.connection.generation > 0
              ? s.reconnectingSession
              : s.connectingTo(widget.deviceName),
      },
      busy: !ended,
      action: ended ? _failureActions(context) : null,
    );
  }

  Widget _failureActions(BuildContext context) {
    final s = S.of(context);
    final problem = _coordinator.assistProblem;
    final rawProblem = _coordinator.problem;
    final detail =
        _remoteKey.currentState?.recoveryDetail ??
        (rawProblem != null && connectionMessage(rawProblem) != rawProblem
            ? rawProblem
            : null);
    final close = ORButton(
      label: s.close,
      size: ORButtonSize.small,
      variant: ORButtonVariant.secondary,
      onPressed: widget.onExit,
    );
    if (problem == null && _coordinator.remote == null) return close;
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: ORSpace.sm,
      runSpacing: ORSpace.sm,
      children: [
        close,
        if (detail != null)
          ORButton(
            label: '详情',
            size: ORButtonSize.small,
            onPressed: () => showConnectionDetail(context, detail),
          ),
        ORButton(
          label: problem == null ? s.remoteDisplayReconnect : s.connectWithCode,
          size: ORButtonSize.small,
          onPressed: problem == null
              ? () => _remoteKey.currentState?.reconnect()
              : () => unawaited(_retryAssistCode(problem)),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final host = _toolbarHost;
    final session = ListenableBuilder(
      listenable: Listenable.merge([
        _coordinator,
        OpenRemoteNative.fullScreen,
      ]),
      builder: (context, _) => _buildSession(context),
    );
    if (usesSessionViews && _coordinator.multiScreen.desktop) {
      return SessionViews(coordinator: _coordinator, child: session);
    }
    if (host == null || _viewportManager.enabled) return session;
    return ListenableBuilder(
      listenable: Listenable.merge([
        _coordinator.stats,
        _coordinator.security,
        _coordinator.displays,
        _coordinator.multiScreen,
        _coordinator.unlock,
        _coordinator.remoteWindows,
        _coordinator.keyboard,
        _coordinator,
      ]),
      child: session,
      builder: (context, child) {
        if (!_viewportManager.enabled) host.publish();
        return child!;
      },
    );
  }

  Widget _buildSession(BuildContext context) {
    final s = S.of(context);
    final full = OpenRemoteNative.fullScreen.value;
    final isLive = widget.remote != null;
    final notice = widget.connection.notice;
    final cover = _connectionCover(context);
    final controlsReady = !isLive || cover == null;
    final canControl = _remoteKey.currentState?.canControl == true;
    final showTitleBar = !full || (cover != null && cover is! ReconnectOverlay);

    if (_coordinator.controlsReady != controlsReady ||
        _coordinator.canControl != canControl) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _coordinator.syncRuntimeFlags(
          controlsReady: controlsReady,
          canControl: _remoteKey.currentState?.canControl == true,
          hasFilesHandler: widget.onFiles != null,
        );
      });
    }

    return SessionWindowShell(
      key: _shellKey,
      client: _localClient,
      wallpaper: widget.wallpaper,
      seed: widget.seed,
      leadingInset: widget.leadingInset,
      trailing: widget.trailing,
      initialMenuOpen: widget.menuOpen,
      controlsReadyOverride: controlsReady,
      videoOpaqueReady:
          _coordinator.preferencesReady && widget.connection.enabled,
      connectionCover: cover,
      connectionStatusLabel:
          _coordinator.phase == RemotePhase.failed ||
              _coordinator.phase == RemotePhase.ended ||
              notice?.busy == false
          ? s.disconnectedStatus
          : s.connectingStatus,
      securityOverride: _coordinator.security,
      unlockOverride: _coordinator.unlock,
      displayMenuBuilder: _buildMainDisplayMenu,
      screenPixels: _coordinator.displays.desktopSize(_coordinator.stats.value),
      onExit: widget.onExit,
      onMenuOpenChanged: (open) {
        if (_menuOpen != open) {
          setState(() => _menuOpen = open);
        }
      },
      onMenuMountedChanged: (shown) {
        if (_menuMounted != shown) {
          setState(() => _menuMounted = shown);
        }
      },
      onPictureFocusRequested: () {
        if (mounted && !_menuOpen) _remoteKey.currentState?.focusPicture();
      },
      menuOpenOverride: _menuCloseSignal,
      hdrFloatingBallKey: _hdrFloatingBall,
      hdrMicrophoneButtonKey: _hdrMicrophoneButton,
      hdrNetworkOverlayKey: _hdrNetworkOverlay,
      videoBuilder: (context, shared, viewport, _) {
        if (!isLive ||
            !_coordinator.preferencesReady ||
            !widget.connection.enabled ||
            _coordinator.remote == null) {
          return null;
        }
        return ExcludeFocus(
          excluding: notice?.coversPicture == true,
          child: RemoteScreen(
            key: _remoteKey,
            target: _coordinator.remote!,
            launcher: _coordinator.launcher,
            stats: _coordinator.stats,
            reconnecting: _coordinator.switched,
            onPhase: (phase, message) {
              if (!mounted) return;
              _coordinator.onPhase(phase, message);
            },
            streamStalls: _coordinator.streamStalls,
            onMicrophoneEvent: (event) => _coordinator.onMicrophoneEvent(
              event,
              menuOpen: _menuOpen,
            ),
            onAssistCodeError: (problem) => unawaited(_retryAssistCode(problem)),
            localCursor: _coordinator.localCursor,
            muted: !_coordinator.playSound,
            preferredBitrate: _coordinator.preferredBitrate,
            preferredLimit: _coordinator.preferredStreamLimit,
            smooth: _coordinator.smooth,
            preferredFps: _displayFrameRate(context),
            security: _coordinator.security,
            unlock: _coordinator.unlock,
            displays: _coordinator.displays,
            multiScreen: _coordinator.multiScreen,
            remoteWindows: _coordinator.remoteWindows,
            keyboard: _coordinator.keyboard,
            sendShortcuts: _coordinator.sendShortcuts && controlsReady,
            onLocalShortcut: _onLocalShortcut,
            onHookUnavailable: _onHookUnavailable,
            hideWindowsHdr:
                _menuOpen ||
                _menuMounted ||
                cover != null && cover is! ReconnectOverlay,
            windowsHdrExclusions: [
              _hdrFloatingBall,
              _hdrMicrophoneButton,
              _hdrNetworkOverlay,
              sessionHintKey,
              _hdrLaunchNotice,
              _hdrStallNotice,
              _hdrReconnect,
              _hdrSessionNotice,
            ],
          ),
        );
      },
      extraOverlays: [
        if (notice != null && !notice.coversPicture)
          Positioned(
            top: showTitleBar ? 58 : ORSpace.md,
            left: ORSpace.md,
            right: ORSpace.md,
            child: Center(
              child: SessionNoticeBanner(key: _hdrSessionNotice, notice: notice, overPicture: true),
            ),
          ),
        Positioned.fill(
          child: SessionLaunchNotice(
            launcher: _coordinator.launcher,
            noticeKey: _hdrLaunchNotice,
          ),
        ),
        if (isLive)
          Positioned(
            top: showTitleBar ? 58 : ORSpace.md,
            left: ORSpace.md,
            right: ORSpace.md,
            child: StreamStallPopup(
              monitor: _coordinator.streamStalls,
              hostPlatform: _coordinator.remote?.platform,
              cardKey: _hdrStallNotice,
            ),
          ),
      ],
    );
  }
}
