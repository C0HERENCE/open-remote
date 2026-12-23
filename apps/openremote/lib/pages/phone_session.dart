// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui show Image;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../awdl_notice.dart';
import '../keyboard.dart';
import '../logging/environment.dart' show denied;
import '../mobile_input.dart';
import '../mobile_orientation.dart';
import '../remote_keys.dart';
import '../ui_refresh.dart';
import '../virtual_keys.dart';
import '../strings.dart';
import 'keyboard_settings.dart';
import 'session/session_displays.dart';
import 'session/session_windows.dart';
import 'session/session_multiscreen.dart';
import 'session/virtual_display_editor.dart';

import 'remote_screen.dart';
import '../ctl/session_control.dart';
import 'session/assist_code_prompt.dart';
import 'session/app_launcher.dart';
import 'session/network_overlay.dart';
import 'session/remote_stats_tracker.dart';
import 'session/session_hint.dart';
import 'session/session_protocol.dart';
import 'session/session_diagnostics.dart';
import 'session/session_clipboard.dart';
import 'session/session_unlock.dart';
import 'session/session_chrome.dart' show SessionConnectingCard;
import 'session/session_connection.dart';
import 'session/session_preferences.dart';
import 'session/session_security.dart';
import 'session/reconnect.dart';
import 'session/stream_stall_monitor.dart';
import 'session/stream_stall_popup.dart';

part 'phone_session_actions.dart';
part 'phone_session_input.dart';
part 'phone_session_panels.dart';
part 'phone_session_stage.dart';
part 'phone_session_viewer.dart';
part 'phone_session_widgets.dart';
part 'phone_keys.dart';
part 'phone_keys_editor.dart';
part 'phone_keys_style.dart';

enum _TwoFingerGesture { scroll, zoom }

/// Tracks a two-finger tap alongside the scroll and pinch recognizer.
class _TwoFingerTap {
  static const _maxTapDuration = Duration(milliseconds: 280);

  final _origins = <int, Offset>{};
  Duration? _started;

  void down(PointerDownEvent event, {required bool first}) {
    if (first) {
      _origins.clear();
      _started = event.timeStamp;
    }
    if (_started == null) return;
    if (event.kind != PointerDeviceKind.touch || _origins.length == 2) {
      reset();
      return;
    }
    _origins[event.pointer] = event.localPosition;
  }

  void move(PointerEvent event) {
    final origin = _origins[event.pointer];
    if (origin != null &&
        (event.localPosition - origin).distance > kTouchSlop) {
      reset();
    }
  }

  Offset? up(PointerUpEvent event, {required bool last}) {
    move(event);
    if (!last) return null;
    final started = _started;
    if (started == null ||
        _origins.length != 2 ||
        event.timeStamp - started > _maxTapDuration) {
      reset();
      return null;
    }

    final center = (_origins.values.first + _origins.values.last) / 2;
    reset();
    return center;
  }

  void reset() {
    _started = null;
    _origins.clear();
  }
}

/// Everything the phone session page and its operations sheet share.
class PhoneSessionModel extends ChangeNotifier {
  PhoneSessionModel({
    bool landscape = false,
    this.viewOnly = false,
    this.onOptionsChanged,
  }) : _landscape = landscape; // ignore: prefer_initializing_formals

  final VoidCallback? onOptionsChanged;

  bool _landscape;
  bool get landscape => _landscape;
  set landscape(bool v) => updateOptions(() => _landscape = v);

  /// Position produced by local input, as a fraction of the remote screen.
  final _cursorPosition = ValueNotifier(const Offset(0.46, 0.42));
  Offset get cursor => _cursorPosition.value;
  set cursor(Offset position) => _cursorPosition.value = position;

  bool touchMode = false;
  bool drawCursorLocally = true;
  _CursorShape? _cursorShape;
  bool sound = true;
  bool microphoneInToolbar = false;
  bool viewOnly;
  bool stats = false;
  bool privacyScreen = false;
  bool muteRemote = true;
  String privacyMode = 'off';
  bool lockOnEnd = false;
  bool restoreSound = true;
  bool syncClipboard = false;
  bool avoidObstructions = true;
  String toolbarVisibility = 'always';
  bool forwardHardware = true;
  Size? streamLimit;
  int? bitrateMbps;
  // 流畅优先: every decoded frame in order (ORRemoteViewer.setSmooth); iOS and Android.
  bool smooth = true;

  bool get needsAttention => !privacyScreen;
  bool get _usesLocalCursor => drawCursorLocally && !touchMode && !viewOnly;

  void update(VoidCallback f) => _set(f);

  void updateOptions(VoidCallback f) {
    _set(f);
    onOptionsChanged?.call();
  }

  void moveCursor(Offset deltaFraction) {
    final p = cursor + deltaFraction;
    cursor = Offset(p.dx.clamp(0.0, 1.0), p.dy.clamp(0.0, 1.0));
  }

  void _set(VoidCallback f) {
    f();
    notifyListeners();
  }

  @override
  void dispose() {
    _cursorPosition.dispose();
    super.dispose();
  }
}

/// Phone controlling a computer. Black stage with the remote screen fitted
/// in, a pointer driven like a trackpad, virtual keys from the chosen layout
/// floating over it, and a dock with the four main entries. Everything else lives
/// in the "操作" sheet.
class PhoneSessionPage extends StatefulWidget {
  const PhoneSessionPage({
    super.key,
    required this.deviceName,
    this.seed = 0,
    this.wallpaper,
    this.remote,
    this.preferenceHost,
    this.viewOnly = false,
    this.landscape = false,
    this.virtualKeysLayout,
    this.openOperations = false,
    this.onFirstFrame,
    this.connectionClock,
    this.launcher,
    this.onRestart,
    this.onShutdown,
    this.onFiles,
    this.connection = const SessionConnection(),
  });
  final String deviceName;
  final int seed;

  /// The remote device's wallpaper (JPEG), shown until its screen streams.
  final Uint8List? wallpaper;

  /// When non-null, starts a real native remote viewer session; null keeps
  /// the design-review preview desktop.
  final RemoteTarget? remote;
  final VoidCallback? onFirstFrame;
  final SessionPreferenceHost? preferenceHost;
  final SessionAppLauncher? launcher;
  final SessionConnection connection;
  final Future<void> Function(BuildContext)? onRestart;
  final Future<void> Function(BuildContext)? onShutdown;
  final Future<void> Function(BuildContext, bool relayOnly)? onFiles;
  final bool viewOnly;
  final bool landscape;

  /// Review helpers: start with this virtual keys layout / the operations
  /// sheet open.
  final String? virtualKeysLayout;
  final bool openOperations;
  final Stopwatch? connectionClock;

  @override
  State<PhoneSessionPage> createState() => _PhoneSessionPageState();
}

class _PhoneSessionPageState extends State<PhoneSessionPage>
    with WidgetsBindingObserver
    implements CtlScreen {
  // `open-remote ctl` (Android test builds serve it; see ctl_server_io.dart).
  @override
  ORRemoteViewer? get viewer => _viewer;
  @override
  RemotePhase get phase => _phase;
  @override
  void reconnect() {
    if (_phase != RemotePhase.failed && _phase != RemotePhase.ended) return;
    _hostReconnectAttempt = _remote?.isAssist == false ? 0 : null;
    _recovery.detail = null;
    _manualReconnect = true;
    unawaited(_retryViewer());
  }
  @override
  String? get error => _error;
  @override
  bool get canControl => _canControl && _phase == RemotePhase.streaming;
  @override
  Size? get videoSize => _videoSize;
  @override
  ValueListenable<RemoteStats>? get ctlStats => _statsValue;
  @override
  SessionMultiScreen? get ctlMultiScreen => _multiScreen;
  @override
  SessionSecurity? get ctlSecurity => null;
  @override
  SessionWindows? get ctlWindows => _remoteWindows;
  @override
  String get ctlMode => _remote?.mode ?? 'control';
  final _changeIds = SessionChangeIds('m');

  @override
  void setVideoFormat(Size limit, int fps, {bool fixedSize = false}) {
    if (requestSessionVideoFormat(
      viewer: _viewer,
      stats: _stats,
      displays: _displays,
      streamStalls: _streamStalls,
      changeIds: _changeIds,
      limit: limit,
      fixedSize: fixedSize,
      fps: fps,
      checkCodecAndDisplays: false,
    )) {
      _stats = _stats.copyWith(pending: true);
    }
  }

  @override
  void setDisplayMode(String mode) {
    if (requestSessionDisplayMode(
      viewer: _viewer,
      stats: _stats,
      displays: _displays,
      streamStalls: _streamStalls,
      changeIds: _changeIds,
      mode: mode,
      busyExtra: _qualityChange != null,
    )) {
      _stats = _stats.copyWith(pending: true);
    }
  }

  @override
  SessionDisplays? get ctlDisplays => _displays;

  @override
  String? setDisplayTiming(int width, int height, int refreshMilliHz) =>
      configureSessionDisplayTiming(_displays, width, height, refreshMilliHz);

  @override
  void setBitrate(int? bitrate) {
    final viewer = _viewer;
    if (viewer == null) return;
    _streamStalls.settingsChanged();
    viewer.setBitrate(_changeIds.next(), bitrate ?? defaultSessionBitrate);
  }

  static const _sentinel = '\u200B';
  late final _unlock = SessionUnlock(
    widget.remote,
    deviceName: widget.deviceName,
    strings: S.ofSystem,
  );
  static const _sessionWindow = MethodChannel('openremote/session_window');

  late final _m = PhoneSessionModel(
    landscape: widget.landscape,
    viewOnly: widget.viewOnly || widget.remote?.mode == 'view',
    onOptionsChanged: _savePreferences,
  );
  late final _preferences = SessionPreferences(
    'phone',
    widget.preferenceHost ?? SessionPreferenceHost.fromTarget(widget.remote),
  );
  late final _securityPreferences = SessionSecurityPreferences(_preferences);
  late bool _preferencesReady = !_preferences.hasHost;
  bool _qualityReady = false;

  /// Keep the phone's existing refresh cap for decoding and presentation.
  double _screenRefreshRate = 0;
  int get _preferredFrameRate => defaultSessionFrameRate(_screenRefreshRate);
  StreamFormat? _requestedStreamFormat;

  /// Refresh rate last asked of the window for this session (0: none).
  int _requestedRefreshRate = 0;
  ({String id, int revision, int? bitrate, StreamFormat? format})? _qualityChange;
  int? _requestedBitrate;
  int _qualityRevision = 0;
  int _qualityRetries = 0;
  Timer? _qualityRetry;
  Timer? _qualityResponseTimeout;
  late final _statsTracker = RemoteStatsTracker(
    update: (transform) {
      if (mounted) _setState(() => _stats = transform(_stats));
    },
  );
  final _since = DateTime.now();
  SessionDiagnostics? _diagnostics;
  late final _streamStalls = StreamStallMonitor(
    foreground: () =>
        !_inPip &&
        widget.connection.enabled &&
        (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
            AppLifecycleState.resumed,
  );
  final _keyboardFocus = FocusNode();
  final _hardwareFocus = FocusNode();
  int _hardwareButtons = 0;
  final _keyboardField = TextEditingController(text: _sentinel);
  bool _resettingKeyboard = false;
  bool _keyboardWasVisible = false;
  final _awdlNotice = AWDLNotice();
  VoidCallback? _dismissHint;
  late final _launcher =
      widget.launcher ?? SessionAppLauncher(initial: widget.remote?.launchApp);

  // Live remote viewer session (null in preview/test mode).
  ORRemoteViewer? _viewer;
  final _multiScreen = SessionMultiScreen();
  final _remoteWindows = SessionWindows(desktop: false);
  StreamSubscription<Map<String, Object?>>? _events;
  final _phaseValue = ValueNotifier(RemotePhase.connecting);
  RemotePhase get _phase => _phaseValue.value;
  // A viewer can be replaced many times within a single page.
  bool _hasShownPicture = false;
  bool _skipEntrance = false;

  set _phase(RemotePhase value) {
    if (value == RemotePhase.failed && _phase != value) {
      _streamStalls.recordErrorPage();
    }
    if (value == RemotePhase.streaming) _hasShownPicture = true;
    if (_hasShownPicture && value != RemotePhase.streaming) _skipEntrance = true;
    if (value != RemotePhase.switching) _releasePicture();
    _phaseValue.value = value;
  }

  RetainedPicture? _held;
  Size? _retainedSize;
  ui.Image? _backgroundFrame;
  int _captureGeneration = 0;
  Timer? _discardBackground;
  bool _leavingForeground = false;
  bool _switchingToControl = false;
  bool _switchingWaitingApproval = false;
  bool _controlRefusedByHost = false;

  void _releasePicture() {
    _held?.release();
    _held = null;
    _retainedSize = null;
    _discardBackground?.cancel();
    _captureGeneration++;
    _backgroundFrame?.dispose();
    _backgroundFrame = null;
  }

  // A mobile surface may be reclaimed before the network callback arrives.
  // Decode outside the global image cache and discard late results.
  Future<void> _captureBackground(ORRemoteViewer viewer) async {
    final generation = ++_captureGeneration;
    try {
      final frame = await viewer.screenshot();
      if (!mounted || generation != _captureGeneration) return;
      final image = await decodeImageFromList(frame.png);
      if (!mounted || generation != _captureGeneration) {
        image.dispose();
        return;
      }
      setState(() {
        _backgroundFrame?.dispose();
        _backgroundFrame = image;
      });
    } on Exception {
      // No readable SDR buffer. Keep using the registered native picture.
    }
  }
  String? _error;
  String? _assistProblem;
  bool _assistPromptOpen = false;
  bool _receivedFirstFrame = false;
  late RemoteTarget? _remote = widget.remote;
  bool _showHDR = false;
  ({String id, String? color})? _codecRequest;
  bool? _trueColorHardware;
  final _colorFeedback = ValueNotifier<({String color, String message})?>(null);
  int? _colorTextureId;
  Size? _videoSize;
  Rect? _pictureRect;
  bool? _controlGranted;
  SessionClipboard? _clipboard;
  bool _hostVirtualDisplay = false;
  Set<String>? _hostSupports;
  final _statsValue = ValueNotifier(const RemoteStats());
  RemoteStats get _stats => _statsValue.value;
  set _stats(RemoteStats value) => _statsValue.value = value;
  late final _displays = SessionDisplays(
    preferences: _preferences,
    macHost: _remoteIsMac,
    onNotice: _showError,
  );
  final _panel = ValueNotifier(_SessionPanel.controls);
  final _mobileInputs = ValueNotifier(const <String, Object?>{});
  final _peripherals = ValueNotifier(const MobilePeripheralsState());
  final _keyboardSettings = KeyboardSettings();
  final _mobileInput = MobileInputSettings();
  late final _immersiveMouse = ImmersiveMouseController(
    settingEnabled: _mobileInput.immersiveMouse,
    forwardHardware: _m.forwardHardware,
    onCaptureDesiredChanged: _applyPointerCapture,
  );
  late final _mobileKeyPipeline = MobileKeyPipeline(
    keyboardSettings: _keyboardSettings,
    mobileSettings: _mobileInput,
    viewerOs: defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android',
    hostOs: widget.remote?.platform,
  );
  bool _mouseSeenByPointer = false;
  int _capturedButtons = 0;
  bool _bottomSheetOpen = false;
  bool _modalOpen = false;
  bool _appForeground = true;
  bool _lastForcesLocalCursor = false;
  bool _lastFullKeyboardActive = false;
  bool _lastIosHardwareKeyCapture = false;
  bool _mobileInputSyncScheduled = false;
  Rect _lastBaseRect = Rect.zero;
  Rect _lastStageViewport = Rect.zero;
  late bool _relayOnly = widget.remote?.relayOnly ?? false;
  bool _restartingViewer = false;
  final _recovery = ReconnectWindow();
  bool _manualReconnect = false;
  bool _resumeRejoin = false;
  int? _hostReconnectAttempt;
  Timer? _hostReconnectTimer;
  static const _hostReconnectDelays = [250, 500, 1000, 2000, 4000];
  bool _micAvailable = false;
  bool _micOn = false;
  bool _micChanging = false;
  bool _micInstalling = false;
  Object? _micRequest;
  bool _inPip = false;

  bool get _connectionCovered =>
      widget.connection.notice?.coversPicture == true;

  /// A pending compatibility check, connection or restart leaves controls disabled.
  bool get _sessionReady =>
      !_live || (_phase == RemotePhase.streaming && !_connectionCovered);

  bool get _recoveringPicture =>
      _hasShownPicture && _phase == RemotePhase.switching && !_connectionCovered;

  /// Whether the dock is on screen. It always floats over the picture, so
  /// showing or hiding it never moves the remote screen.
  bool get _toolbarVisible =>
      !_inPip &&
      (_sessionReady || _recoveringPicture) &&
      (_sidePanel ||
          _m.toolbarVisibility == 'always' ||
          (_m.toolbarVisibility == 'external' && !_hasPeripherals) ||
          (_m.toolbarVisibility == 'mapping' && !_vkVisible));

  // Viewport pinch-zoom & pan state.
  double _zoom = 1.0;
  bool _showZoomIndicator = false;
  Timer? _zoomIndicatorTimer;
  Offset _pan = Offset.zero;
  double _scaleStartZoom = 1.0;
  Offset _scaleStartPan = Offset.zero;
  Offset _scaleStartFocal = Offset.zero;
  final _stagePointers = <int>{};
  final _twoFingerTap = _TwoFingerTap();
  Offset _stageTouchOrigin = Offset.zero;
  bool _stageHadMultiplePointers = false;
  _TwoFingerGesture? _twoFingerGesture;
  bool _touchDragging = false;
  bool _pointerDragging = false;
  Offset _pointerDragOffset = Offset.zero;
  Offset _lastFocal = Offset.zero;

  // Multi-touch mouse / keyboard state.
  // A chord, another on-screen control, and physical input can hold the same key.
  final _heldButtons = <int, Set<Object>>{};
  final _heldKeys = <String, Set<Object>>{};
  final _joystickKeys = <String, Set<String>>{};
  final _stickyModifiers = <String>{};

  // Virtual keys.
  VKLibrary _vkLibrary = VKLibrary();
  String _vkLayoutId = vkStandardId;
  bool _vkVisible = true;
  double _vkOpacity = 0.85;

  /// Vertical center of the layout tab on the left edge, 0..1.
  double _vkTabY = 0.3;
  bool _vkMenuOpen = false;
  bool _vkLibraryOpen = false;
  _VKEditor? _vkEditor;

  /// The whole stage, for controls placed over the dock's strip.
  Rect _vkFullArea = Rect.zero;
  final _vkLatched = <String>{};
  Rect? _lastViewport;

  static bool get _isMobileOS =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  bool get _live => widget.remote != null;
  bool get _controlAllowed =>
      !_m.viewOnly &&
      !_connectionCovered &&
      (!_live ||
          (_remote?.mode != 'view' &&
              _phase == RemotePhase.streaming &&
              _controlGranted == true &&
              _viewer != null &&
              _videoSize != null));
  bool get _canControl => _controlAllowed && !_vkEditing && !_vkLibraryOpen;
  bool get _usesLocalCursor =>
      _m._usesLocalCursor || _immersiveMouse.forcesLocalCursor;
  bool get _remoteIsMac => widget.remote?.platform == 'macos';

  @override
  void initState() {
    super.initState();
    UiRefresh.instance.enterSession();
    if (SessionDiagnostics.enabled && widget.remote != null) {
      _diagnostics = SessionDiagnostics(clock: widget.connectionClock)
        ..mark('pageOpened');
    }
    WidgetsBinding.instance.addObserver(this);
    _m.addListener(_onModel);
    _mobileInput.addListener(_onMobileInputChanged);
    _keyboardSettings.addListener(_onMobileInputChanged);
    _immersiveMouse.addListener(_onImmersiveMouseChanged);
    unawaited(_keyboardSettings.load());
    unawaited(_mobileInput.load());
    unawaited(_refreshMobileInputs());
    unawaited(_loadScreenRefreshRate());
    _displays.send = (command) {
      if (displayMutationKinds.contains(command['kind'])) {
        _streamStalls.settingsChanged();
        _statsTracker.cancelFrameStats();
        _setState(
          () => _stats = _stats.copyWith(
            clearHostFrameStats: true,
            clearLocalFrameStats: true,
          ),
        );
        _releaseAllInput();
      }
      _viewer?.displayCommand(command);
    };
    if (_isMobileOS) {
      _sessionWindow.setMethodCallHandler((call) async {
        if (!mounted) return;
        switch (call.method) {
          case 'pictureInPictureChanged':
            setState(() => _inPip = call.arguments == true);
            _streamStalls.check();
            _syncMobileInputState();
          case 'peripheralsChanged':
            if (call.arguments is Map) {
              _applyPeripheralsMap(call.arguments as Map<Object?, Object?>);
            }
          case 'pointerCaptureChanged':
            final captured = call.arguments == true;
            if (!captured && _capturedButtons != 0) {
              for (final (bit, button) in const [
                (1, 0),
                (2, 1),
                (4, 2),
                (8, 3),
                (16, 4),
              ]) {
                if ((_capturedButtons & bit) != 0) {
                  _sendButton(button, down: false, source: 'captured');
                }
              }
              _capturedButtons = 0;
            }
            _immersiveMouse.update(platformCaptured: captured);
          case 'capturedPointer':
            _onCapturedPointer(call.arguments);
          case 'accessibilityKey':
            _onNativeHardwareKey(call.arguments);
        }
      });
    }
    _keyboardFocus.addListener(() {
      setState(() {});
      _syncMobileInputState();
    });
    _keyboardField.addListener(_onKeyboardChanged);
    if (widget.virtualKeysLayout case final String id) _vkLayoutId = id;
    unawaited(_vkLoad());
    if (_preferencesReady) {
      _beginSession();
    } else {
      unawaited(_restorePreferences());
    }
  }

  @override
  void didUpdateWidget(covariant PhoneSessionPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final connection = widget.connection;
    if (_connectionCovered &&
        oldWidget.connection.notice?.coversPicture != true) {
      _releaseAllInput();
      _keyboardFocus.unfocus();
      _sidePanel = false;
    }
    if (!_live || !_preferencesReady || _orientationRestored) return;
    if (connection.generation != oldWidget.connection.generation) {
      unawaited(_retryViewer());
    } else if (connection.enabled && !oldWidget.connection.enabled) {
      unawaited(_startViewer());
    }
  }

  /// Reads the phone's presentation limit, which may arrive after connection.
  Future<void> _loadScreenRefreshRate() async {
    final rate = await OpenRemoteNative.maxRefreshRate();
    if (!mounted || rate <= 0) return;
    _screenRefreshRate = rate;
    _applyVideoQuality();
  }

  Future<void> _restorePreferences() async {
    await _preferences.load();
    if (!mounted || _orientationRestored) return;
    final saved = _preferences.read<String>('options');
    if (saved != null) {
      try {
        final options = jsonDecode(saved);
        if (options is Map<String, dynamic>) {
          _restoreOptions(options);
        }
      } on FormatException {
        // Fall back to the session defaults.
      }
    }
    setState(() => _preferencesReady = true);
    _beginSession();
  }

  void _restoreOptions(Map<String, dynamic> options) {
    if (options['landscape'] case final bool value) _m._landscape = value;
    if (options['touchMode'] case final bool value) _m.touchMode = value;
    if (options['drawCursorLocally'] case final bool value) {
      _m.drawCursorLocally = value;
    }
    if (options['sound'] case final bool value) _m.sound = value;
    if (options['microphoneInToolbar'] case final bool value) {
      _m.microphoneInToolbar = value;
    }
    if (options['stats'] case final bool value) _m.stats = value;
    if (options['avoidObstructions'] case final bool value) {
      _m.avoidObstructions = value;
    }
    if (options['forwardHardware'] case final bool value) {
      _m.forwardHardware = value;
    }
    if (options['toolbarVisibility'] case final String value
        when const {'always', 'mapping', 'external', 'hidden'}.contains(value)) {
      _m.toolbarVisibility = value;
    }
    if (options['virtualKeys'] case final Map keys) {
      if (keys['layout'] case final String id) _vkLayoutId = id;
      if (keys['visible'] case final bool visible) _vkVisible = visible;
      if (keys['tab'] case final num y when y.isFinite) {
        _vkTabY = y.toDouble().clamp(0.0, 1.0);
      }
    }
    // Older preferences stored the resolution and bitrate in one preset.
    final (legacyLimit, legacyBitrate) = switch (options['quality']) {
      'smooth' => (const Size(1280, 720), 2),
      'std' => (const Size(1920, 1080), 5),
      'hd' => (const Size(2560, 1600), 8),
      'ultra' => (const Size(3840, 2400), 14),
      'orig' => (RemoteStats.original, defaultSessionBitrate ~/ 1000000),
      _ => (null, null),
    };
    _m.streamLimit = readStreamResolution(options['streamLimit'] ?? legacyLimit);
    if (options['smooth'] case final bool smooth) _m.smooth = smooth;
    final bitrate = options.containsKey('bitrateMbps')
        ? options['bitrateMbps']
        : options['customBitrate'] == true
        ? options['customMbps']
        : legacyBitrate;
    if (bitrate is int && mobileBitratesMbps.contains(bitrate)) {
      _m.bitrateMbps = bitrate;
    }
    _lastSound = _m.sound;
    _lastTouchMode = _m.touchMode;
    _lastDrawCursorLocally = _m.drawCursorLocally;
    _lastVideoSettings = (_m.streamLimit, _m.bitrateMbps);
  }

  void _savePreferences() {
    if (!_preferences.hasHost) return;
    _preferences.write(
      'options',
      jsonEncode({
        'landscape': _m.landscape,
        'touchMode': _m.touchMode,
        'drawCursorLocally': _m.drawCursorLocally,
        'sound': _m.sound,
        'microphoneInToolbar': _m.microphoneInToolbar,
        'stats': _m.stats,
        'smooth': _m.smooth,
        'avoidObstructions': _m.avoidObstructions,
        'forwardHardware': _m.forwardHardware,
        'toolbarVisibility': _m.toolbarVisibility,
        if (_m.streamLimit case final limit?)
          'streamLimit': [limit.width.toInt(), limit.height.toInt()],
        'bitrateMbps': _m.bitrateMbps,
        'virtualKeys': {
          'layout': _vkLayoutId,
          'visible': _vkVisible,
          'tab': _vkTabY,
        },
      }),
    );
  }

  void _beginSession() {
    _applyOrientation();
    unawaited(_setStatusBar(hidden: true));
    if (_live && widget.connection.enabled) {
      unawaited(_startViewer());
    }
    if (widget.openOperations) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openOperations(_stageContext ?? context);
      });
    }
  }

  late bool _lastLandscape = widget.landscape;
  bool _orientationRestored = false;
  bool _lockPortraitOnExit = false;
  bool _lastSound = true;
  bool _lastTouchMode = false;
  bool _lastDrawCursorLocally = true;
  late bool _lastViewOnly = widget.viewOnly || widget.remote?.mode == 'view';
  (Size?, int?) _lastVideoSettings = (null, null);

  void _onModel() {
    if (_m.landscape != _lastLandscape) _applyOrientation();
    if (_m.sound != _lastSound) {
      _lastSound = _m.sound;
      _viewer?.setMuted(!_m.sound);
    }
    if (_m.touchMode != _lastTouchMode || _m.viewOnly != _lastViewOnly) {
      _lastTouchMode = _m.touchMode;
      _lastViewOnly = _m.viewOnly;
      _releaseAllInput();
      if (_m.viewOnly) {
        _keyboardFocus.unfocus();
      }
      if (_m.viewOnly && (_micOn || _micChanging)) {
        unawaited(_setMicrophone(false));
      }
      _syncCursorVisibility();
    }
    if (_m.drawCursorLocally != _lastDrawCursorLocally) {
      _lastDrawCursorLocally = _m.drawCursorLocally;
      _syncCursorVisibility();
    }
    final videoSettings = (_m.streamLimit, _m.bitrateMbps);
    if (videoSettings != _lastVideoSettings) {
      _lastVideoSettings = videoSettings;
      _qualityRevision++;
      _qualityRetries = 0;
      _applyVideoQuality();
    }
    _syncMobileInputState();
    setState(() {});
  }

  void _onMobileInputChanged() {
    _syncMobileInputState();
    if (mounted) setState(() {});
  }

  void _onImmersiveMouseChanged() {
    final forces = _immersiveMouse.forcesLocalCursor;
    if (forces != _lastForcesLocalCursor) {
      _lastForcesLocalCursor = forces;
      _syncCursorVisibility();
    }
    if (mounted) setState(() {});
  }

  void _applyPeripheralsMap(Map<Object?, Object?> raw) {
    final next = <String, Object?>{};
    for (final entry in raw.entries) {
      if (entry.key is String) next[entry.key as String] = entry.value;
    }
    _mobileInputs.value = next;
    final hadPeripherals = _hasPeripherals;
    _peripherals.value = MobilePeripheralsState.fromNative(
      raw,
      isIOS: defaultTargetPlatform == TargetPlatform.iOS,
    );
    if (!hadPeripherals) _hintDismissed = false;
    if (mounted) setState(() {});
    _syncMobileInputState();
  }

  void _syncMobileInputState() {
    _mobileKeyPipeline.hostOs = _remote?.platform;
    _mobileKeyPipeline.detectedLayout =
        _peripherals.value.detectedKeyboardLayout;
    _mobileKeyPipeline.syncSettings();

    final overlayOpen =
        _sidePanel ||
        _bottomSheetOpen ||
        _modalOpen ||
        _vkEditing ||
        _vkLibraryOpen ||
        _keyboardFocus.hasFocus;
    final controllable = _canControl && _sessionReady && !_inPip;

    _immersiveMouse.update(
      settingEnabled: _mobileInput.immersiveMouse,
      forwardHardware: _m.forwardHardware,
      mouseConnected: _peripherals.value.hasMouse || _mouseSeenByPointer,
      sessionControllable: controllable,
      appForeground: _appForeground,
      overlayOpen: overlayOpen,
    );

    final wantFullKeyboard =
        defaultTargetPlatform == TargetPlatform.android &&
        _mobileInput.fullKeyboardControl &&
        _peripherals.value.accessibilityEnabled &&
        _m.forwardHardware &&
        controllable &&
        _appForeground &&
        !overlayOpen;
    if (wantFullKeyboard != _lastFullKeyboardActive) {
      _lastFullKeyboardActive = wantFullKeyboard;
      _setFullKeyboardNative(wantFullKeyboard);
    }

    final wantIosKeys =
        defaultTargetPlatform == TargetPlatform.iOS &&
        _m.forwardHardware &&
        controllable &&
        _appForeground &&
        !overlayOpen;
    if (wantIosKeys != _lastIosHardwareKeyCapture) {
      _lastIosHardwareKeyCapture = wantIosKeys;
      _setIosHardwareKeyCapture(wantIosKeys);
    }
  }

  void _scheduleMobileInputSync() {
    if (_mobileInputSyncScheduled) return;
    _mobileInputSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _mobileInputSyncScheduled = false;
      if (mounted) _syncMobileInputState();
    });
  }
  void _applyPointerCapture(bool want) {
    if (!_isMobileOS) return;
    unawaited(
      _sessionWindow
          .invokeMethod<void>('setPointerCapture', want)
          .catchError((_) {}),
    );
  }

  void _setFullKeyboardNative(bool enabled) {
    if (!_isMobileOS || defaultTargetPlatform != TargetPlatform.android) return;
    unawaited(
      _sessionWindow
          .invokeMethod<void>('setFullKeyboardControl', enabled)
          .catchError((_) {}),
    );
  }

  void _setIosHardwareKeyCapture(bool enabled) {
    if (!_isMobileOS || defaultTargetPlatform != TargetPlatform.iOS) return;
    unawaited(
      _sessionWindow
          .invokeMethod<void>('setHardwareKeyboardCapture', enabled)
          .catchError((_) {}),
    );
  }

  void _applyOrientation() {
    _lastLandscape = _m.landscape;
    if (!_orientationRestored && (!_isMobileOS || _lockPortraitOnExit)) {
      unawaited(_setSessionOrientation(_lastLandscape));
    }
  }

  void _restoreOrientation() {
    if (_orientationRestored) return;
    _orientationRestored = true;
    unawaited(_setSessionOrientation(null));
  }

  Future<void> _setSessionOrientation(bool? landscape) async {
    if (!_isMobileOS) return;
    if (defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _sessionWindow.invokeMethod<void>(
          'setSessionOrientation',
          landscape,
        );
        return;
      } on MissingPluginException {
        // Keep the Flutter orientation policy in preview environments.
      }
    }
    await SystemChrome.setPreferredOrientations(switch (landscape) {
      true => const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ],
      false => const [DeviceOrientation.portraitUp],
      null => _lockPortraitOnExit ? const [DeviceOrientation.portraitUp] : const [],
    });
  }

  /// Hides the navigation bar too while the phone is held sideways, in sticky
  /// immersive mode: a swipe from the edge first only shows the system bars,
  /// so it takes a second swipe to go home.
  void _setImmersive(bool on) {
    if (!_isMobileOS || defaultTargetPlatform != TargetPlatform.android) return;
    if (_immersive == on) return;
    _immersive = on;
    unawaited(
      _sessionWindow.invokeMethod<void>('immersive', on).catchError((_) {}),
    );
  }

  bool? _immersive;

  Future<void> _setStatusBar({required bool hidden}) async {
    if (!_isMobileOS) return;
    if (defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _sessionWindow.invokeMethod<void>('hideStatusBar', hidden);
      } on MissingPluginException {
        // No native window in widget tests.
      }
    } else {
      await SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.manual,
        overlays: hidden
            ? const [SystemUiOverlay.bottom]
            : SystemUiOverlay.values,
      );
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _lockPortraitOnExit = locksPortraitOutsideSession(View.of(context).display);
    _unlock.strings = S.of(context);
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    // The platform can dismiss the keyboard while the editor still has focus.
    if (_keyboardWasVisible && !keyboardVisible && _keyboardFocus.hasFocus) {
      _keyboardFocus.unfocus();
    }
    _keyboardWasVisible = keyboardVisible;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _streamStalls.check();
    _appForeground = state == AppLifecycleState.resumed;
    _syncMobileInputState();
    if (state != AppLifecycleState.resumed) {
      if (state == AppLifecycleState.inactive &&
          _viewer != null && _videoSize != null &&
          _phase == RemotePhase.streaming && !_leavingForeground) {
        _leavingForeground = true;
        _discardBackground?.cancel();
        unawaited(_captureBackground(_viewer!));
      }
      _releaseAllInput();
      if (state == AppLifecycleState.paused && (_micOn || _micChanging)) {
        unawaited(_setMicrophone(false));
      }
    } else {
      _leavingForeground = false;
      // Allow a queued network change to arrive just after resume.
      _discardBackground?.cancel();
      _discardBackground = Timer(const Duration(seconds: 2), () {
        if (mounted && !_recovery.active && !_switchingToControl) _releasePicture();
      });
      if (_recovery.active || _resumeRejoin) _recovery.renew(_expireRecovery);
      if (_resumeRejoin) {
        _resumeRejoin = false;
        unawaited(_retryViewer());
      }
      unawaited(_keyboardSettings.load());
      unawaited(_mobileInput.load());
      unawaited(_refreshMobileInputs());
      unawaited(_setStatusBar(hidden: true));
      if (_immersive case final on?) {
        _immersive = null;
        _setImmersive(on);
      }
    }
  }

  @override
  void dispose() {
    final device = _remote?.target;
    if (device != null) SessionControl.detach(device, this);
    WidgetsBinding.instance.removeObserver(this);
    _mobileInput.removeListener(_onMobileInputChanged);
    _keyboardSettings.removeListener(_onMobileInputChanged);
    _immersiveMouse.removeListener(_onImmersiveMouseChanged);
    _applyPointerCapture(false);
    _setFullKeyboardNative(false);
    _setIosHardwareKeyCapture(false);
    _immersiveMouse.releaseAll();
    _restoreOrientation();
    _setImmersive(false);
    unawaited(_setStatusBar(hidden: false));
    _awdlNotice.close();
    _dismissHint?.call();
    _zoomIndicatorTimer?.cancel();
    _qualityRetry?.cancel();
    _qualityResponseTimeout?.cancel();
    _statsTracker.cancelAll();
    _releasePicture();
    _recovery.end();
    _hostReconnectTimer?.cancel();
    _streamStalls.dispose();
    if (_isMobileOS) _sessionWindow.setMethodCallHandler(null);
    _releaseAllInput();
    _releaseRefreshRate();
    UiRefresh.instance.leaveSession();
    unawaited(_events?.cancel());
    _stopSessionMicrophone();
    final viewer = _viewer;
    _viewer = null;
    _clipboard?.close();
    if (viewer != null) unawaited(viewer.stop());
    _keyboardField.removeListener(_onKeyboardChanged);
    _keyboardFocus.dispose();
    _hardwareFocus.dispose();
    _keyboardField.dispose();
    _m.dispose();
    _mobileInput.dispose();
    _keyboardSettings.dispose();
    _immersiveMouse.dispose();
    _peripherals.dispose();
    _unlock.dispose();
    _displays.dispose();
    _multiScreen.dispose();
    _remoteWindows.dispose();
    _statsValue.dispose();
    _colorFeedback.dispose();
    _phaseValue.dispose();
    _panel.dispose();
    _mobileInputs.dispose();
    if (widget.launcher == null) _launcher.dispose();
    super.dispose();
  }

  String get _copyDiagnosticsLabel =>
      Localizations.localeOf(context).languageCode == 'zh'
      ? '复制连接诊断'
      : 'Copy connection diagnostics';

  Future<void> _copyDiagnostics() async {
    final report = (_diagnostics ?? SessionDiagnostics()).report(
      connectionTimeline: _streamStalls.connectionTimeline,
      viewerPlatform: defaultTargetPlatform.name,
      hostPlatform: _remote?.platform,
    );
    await Clipboard.setData(ClipboardData(text: report));
    if (mounted) {
      _showHint(
        Localizations.localeOf(context).languageCode == 'zh'
            ? '已复制连接诊断'
            : 'Connection diagnostics copied',
        kind: SessionHintKind.success,
      );
    }
  }

  VoidCallback? _showHint(
    String text, {
    SessionHintKind kind = SessionHintKind.info,
    VoidCallback? retry,
  }) {
    if (!mounted) return null;
    return _dismissHint = showSessionHint(
      context,
      text,
      kind: kind,
      actionLabel: retry == null ? null : S.of(context).retry,
      onAction: retry == null
          ? null
          : () {
              if (mounted) retry();
            },
    );
  }

  VoidCallback? _showError(String text, [VoidCallback? retry]) =>
      _showHint(text, kind: SessionHintKind.error, retry: retry);

  ORAccent _accentOf(BuildContext context) {
    final c = context.or.colors;
    return ORAccent.values.firstWhere(
      (a) =>
          a.resolve(Brightness.light) == c.accent ||
          a.resolve(Brightness.dark) == c.accent,
      orElse: () => ORAccent.blue,
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_sidePanel && _vkEditor == null && !_vkLibraryOpen,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          // Apply the app orientation as the route starts to close.
          _restoreOrientation();
        } else if (_vkLibraryOpen) {
          _vkCloseLibrary();
        } else if (_vkEditor case final editor?) {
          if (editor.trying) {
            _vkSetTrying(false);
          } else {
            unawaited(_vkCancel());
          }
        } else if (_sidePanel) {
          _backFromPanel();
        }
      },
      child: _buildSession(context),
    );
  }

  Widget _buildSession(BuildContext context) {
    if (!_preferencesReady) return const ColoredBox(color: Colors.black);
    final size = MediaQuery.sizeOf(context);
    final realLandscape = size.width > size.height;
    final landscape =
        realLandscape || (_m.landscape && (!_isMobileOS || _lockPortraitOnExit));
    // Browsers and desktops cannot rotate; turn the page instead so the
    // landscape layout can still be reviewed.
    final simulate = _m.landscape && !realLandscape && !_isMobileOS;

    _landscapeNow = landscape;
    // Portrait always opens the panel from the bottom, on tablets too.
    _useSidePanel = landscape && (size.width >= 600 || _lockPortraitOnExit);
    if (!_useSidePanel && _sidePanel) _sidePanel = false;
    _setImmersive(realLandscape && !_inPip);
    _scheduleMobileInputSync();

    return Theme(
      data: ORTheme.build(
        brightness: Brightness.dark,
        accent: _accentOf(context),
      ),
      child: Builder(
        builder: (context) {
          final page = Stack(
            fit: StackFit.expand,
            children: [
              ExcludeFocus(
                excluding: _vkLibraryOpen,
                child: IgnorePointer(
                  ignoring: _vkLibraryOpen || _recoveringPicture,
                  child: _body(context, landscape),
                ),
              ),
              SessionLaunchNotice(launcher: _launcher),
              if (_live && !_inPip)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: SafeArea(
                    minimum: const EdgeInsets.all(ORSpace.md),
                    bottom: false,
                    child: StreamStallPopup(
                      monitor: _streamStalls,
                      hostPlatform: _remote?.platform,
                    ),
                  ),
                ),
              // The layout library slides up over the session.
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 280),
                reverseDuration: const Duration(milliseconds: 200),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                layoutBuilder: (current, previous) => Stack(
                  fit: StackFit.expand,
                  children: [...previous, ?current],
                ),
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: SlideTransition(
                    position: Tween(
                      begin: const Offset(0, 0.04),
                      end: Offset.zero,
                    ).animate(animation),
                    child: child,
                  ),
                ),
                child: _vkLibraryOpen
                    ? _VKLibraryPage(
                        key: const ValueKey('vk-library-page'),
                        session: this,
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          );
          return Scaffold(
            backgroundColor: Colors.black,
            body: simulate ? RotatedBox(quarterTurns: 1, child: page) : page,
          );
        },
      ),
    );
  }

  bool _sidePanel = false;
  bool _landscapeNow = false;
  bool _useSidePanel = false;
  bool _hintDismissed = false;
  bool get _hasPeripherals => _peripherals.value.hasMouse || _peripherals.value.hasKeyboard;
  bool _trackpadScale = false;
  Offset _trackpadRemainder = Offset.zero;

  BuildContext? _stageContext;

  Future<void> _vkLoad() async {
    final library = await VKLibrary.load();
    double? opacity;
    try {
      opacity = (await SharedPreferences.getInstance()).getDouble(
        VKLibrary.opacityKey,
      );
    } catch (_) {
      // Keep the default opacity.
    }
    if (!mounted) return;
    setState(() {
      _vkLibrary = library;
      if (opacity != null && opacity.isFinite) {
        _vkOpacity = opacity.clamp(0.2, 1.0);
      }
    });
  }

  /// Lets the session's part-file extensions rebuild the page.
  void _setState(VoidCallback fn) => setState(fn);
}
