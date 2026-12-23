// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

/// Live viewer lifecycle, viewer events, cursor shape and video quality.
extension _SessionViewer on _PhoneSessionPageState {
  void _chooseMultiScreen(MultiScreenMode mode) {
    _releaseAllInput();
    _setState(() {
      _multiScreen.choose(mode);
      _zoom = 1;
      _pan = Offset.zero;
    });
  }

  // Live remote viewer lifecycle ---------------------------------------------

  Future<void> _startViewer() async {
    _statsTracker.cancelFrameStats();
    final t = _remote;
    if (t == null || !widget.connection.enabled) return;
    final switching = _recovery.active || _switchingToControl;
    _streamStalls.beginConnection(rebuilding: switching);
    _diagnostics?.mark('viewerStart');
    _qualityReady = false;
    _requestedStreamFormat = null;
    _qualityRetry?.cancel();
    _qualityRetry = null;
    _qualityResponseTimeout?.cancel();
    _qualityChange = null;
    _requestedBitrate = null;
    _qualityRetries = 0;
    _setCursorShape(null);
    _displays.reset();
    _multiScreen.bind(null);
    _remoteWindows.bind(null);
    _streamStalls.setMainVideoPaused(false);
    _hostSupports = null;
    _securityPreferences.reset();
    _controlGranted = null;
    _keyboardFocus.unfocus();
    _clipboard?.close();
    _clipboard = null;
    _clearMicrophone();
    _setState(() {
      _phase = switching ? RemotePhase.switching : RemotePhase.connecting;
      _error = null;
      _assistProblem = null;
      _videoSize = null;
      _stats = const RemoteStats();
      _showHDR = false;
      _colorTextureId = null;
      _codecRequest = null;
      _trueColorHardware = null;
      _colorFeedback.value = null;
    });
    try {
      final viewer = await ORRemoteViewer.start(
        server: t.server,
        token: t.token,
        source: t.source,
        target: t.target,
        assistTarget: t.assistTarget,
        verifyCode: t.verifyCode,
        useFavoriteCode: t.useFavoriteCode,
        saveFavoriteCode: t.saveFavoriteCode,
        mode: t.mode,
        relayOnly: _relayOnly,
        observeStartup: _diagnostics != null,
        observeStreamHealth: true,
        recovering: _recovery.active,
      );
      if (!mounted || _phase == RemotePhase.failed) {
        unawaited(viewer.stop());
        return;
      }
      _diagnostics?.mark('viewerHandleReady');
      _viewer = viewer;
      _multiScreen.bind(viewer);
      _remoteWindows.bind(viewer);
      _unlock.bind(viewer);
      _clipboard = SessionClipboard(
        viewer,
        active: () =>
            mounted &&
            _canControl &&
            !_displays.busy &&
            !_inPip &&
            _phase == RemotePhase.streaming &&
            (WidgetsBinding.instance.lifecycleState ??
                    AppLifecycleState.resumed) ==
                AppLifecycleState.resumed,
      )..setSyncEnabled(_m.syncClipboard);
      viewer.setMuted(!_m.sound);
      unawaited(viewer.setSmooth(_m.smooth));
      _events = viewer.events.listen(_onViewerEvent);
      final device = _remote?.target;
      if (device != null) SessionControl.attach(device, this);
      _setState(() {});
    } on PlatformException catch (e) {
      if (!mounted) return;
      if (_recovery.active) {
        _recovery.detail = e.message ?? e.code;
        _hostReconnectTimer = Timer(_recovery.next(), () => unawaited(_retryViewer()));
        return;
      }
      _recovery.end();
      _switchingToControl = false;
      _switchingWaitingApproval = false;
      _diagnostics?.mark('viewerStartFailed');
      _launcher.handle(const {'kind': 'error'}, null);
      _setState(() {
        _phase = RemotePhase.failed;
        _error = e.message ?? '无法启动远控组件 (${e.code})';
      });
    } on MissingPluginException {
      if (!mounted) return;
      _recovery.end();
      _switchingToControl = false;
      _switchingWaitingApproval = false;
      _diagnostics?.mark('viewerStartFailed');
      _launcher.handle(const {'kind': 'error'}, null);
      _setState(() {
        _phase = RemotePhase.failed;
        _error = '当前平台暂不支持原生串流';
      });
    }
  }

  Future<void> _retryViewer({bool keepSwitching = false}) async {
    if (_restartingViewer) return;
    _restartingViewer = true;
    _hostReconnectTimer?.cancel();
    _hostReconnectTimer = null;
    if (_diagnostics != null) {
      _diagnostics = SessionDiagnostics()..mark('retry');
    }
    _launcher.reset();
    _releaseAllInput();
    unawaited(_events?.cancel());
    _events = null;
    _stopSessionMicrophone();
    final old = _viewer;
    final switching = _recovery.active || _switchingToControl || keepSwitching;
    if (_recovery.active && old != null && _videoSize != null) {
      _held = RetainedPicture(
        old,
        _videoSize!,
        _showHDR,
        colorTexture: _colorTextureId,
        multiScreen: _multiScreen,
      );
    }
    _viewer = null;
    _unlock.bind(null);
    _clipboard?.close();
    _clipboard = null;
    _setState(() => _phase = switching ? RemotePhase.switching : RemotePhase.connecting);
    try {
      try {
        if (old != _held?.viewer) await old?.stop();
      } on PlatformException {
        // A failed viewer may already have been removed by the native side.
      } on MissingPluginException {
        // Let startup report an unavailable plugin.
      }
      if (mounted && _phase != RemotePhase.failed) await _startViewer();
    } finally {
      _restartingViewer = false;
    }
  }

  bool get _inBackground => const {
    AppLifecycleState.paused,
    AppLifecycleState.hidden,
  }.contains(WidgetsBinding.instance.lifecycleState);

  void _expireRecovery() {
    if (!mounted) return;
    _hostReconnectTimer?.cancel();
    _hostReconnectTimer = null;
    // Nobody is watching: reconnect on return instead of failing now.
    _resumeRejoin = _inBackground && _remote?.isAssist == false;
    unawaited(_events?.cancel());
    _events = null;
    unawaited(_viewer?.stop());
    _viewer = null;
    _releaseRefreshRate();
    _clipboard?.close();
    if (_resumeRejoin) {
      _manualReconnect = true;
      _hostReconnectAttempt = null;
      _setState(() {
        _phase = RemotePhase.switching;
        _clearMicrophone();
      });
      return;
    }
    _setState(() {
      _phase = RemotePhase.failed;
      _error = ReconnectWindow.timeout;
      _clearMicrophone();
    });
  }

  bool _isAccountHostUnavailable(Map<String, Object?> event) {
    if (_manualReconnect &&
        (event['errorCode'] == 'account_host_busy' ||
            event['error'] == '该设备当前有传入会话')) {
      return false;
    }
    if (event['errorCode']
        case 'account_host_unavailable' || 'account_host_busy') {
      return true;
    }
    // A route switch also has to recover against older signaling servers.
    return event['errorCode'] == null &&
        const {'对方尚未开启同账号控制', '该设备当前有传入会话'}.contains(event['error']);
  }

  bool _retryAfterHostReconnect() {
    final attempt = _hostReconnectAttempt;
    if (attempt == null ||
        attempt >= _PhoneSessionPageState._hostReconnectDelays.length) {
      return false;
    }
    _hostReconnectAttempt = attempt + 1;
    _hostReconnectTimer = Timer(
      Duration(
        milliseconds: _manualReconnect
            ? const [500, 1000, 2000, 4000, 4000][attempt]
            : _PhoneSessionPageState._hostReconnectDelays[attempt],
      ),
      () => unawaited(_retryViewer()),
    );
    return true;
  }

  bool get _offerAutomaticRoute =>
      _relayOnly &&
      const {
        '服务器未配置可用的 TURN 中转',
        '信令服务器不支持指定安全中转',
        '没有找到可用的直连或中继路径',
      }.contains(_error);

  Future<void> _retryAssistCode(String problem) async {
    final remote = _remote;
    if (remote == null || _assistPromptOpen) return;
    _assistPromptOpen = true;
    final result = await showAssistCodePrompt(
      context,
      deviceName: widget.deviceName,
      canSave: remote.fromFavorite,
      save: remote.useFavoriteCode || remote.saveFavoriteCode,
      problem: problem,
    );
    _assistPromptOpen = false;
    if (!mounted || result == null) return;
    final (code, save) = result;
    _remote = remote.withVerificationCode(code, save: save);
    await _retryViewer();
  }

  String _nextChangeId() => _changeIds.next();

  void _onViewerEvent(Map<String, Object?> e) {
    if (!mounted || _hostReconnectTimer != null || _resumeRejoin) return;
    if (_awdlNotice.receive(e)) {
      _awdlNotice.show(context, overPicture: true);
      return;
    }
    _streamStalls.event(
      e,
      adjusting:
          _displays.busy ||
          _qualityChange != null ||
          _stats.pending ||
          _stats.codecPending,
    );
    final device = _remote?.target;
    if (device != null) SessionControl.event(device, e);
    if (_unlock.receive(_viewer, e)) return;
    _diagnostics?.event(e);
    if (SessionDiagnostics.enabled &&
        defaultTargetPlatform == TargetPlatform.android &&
        _diagnostics != null &&
        (e['kind'] == 'video-surface-first' ||
            e['kind'] == 'video-output-first' ||
            e['kind'] == 'host-startup')) {
      debugPrintSynchronously('ORConnect ${jsonEncode(_diagnostics!.startupTrace())}');
    }
    final clipboard = _clipboard;
    final clipboardWasAvailable = clipboard?.syncAvailable;
    clipboard?.onEvent(e);
    if (clipboard?.syncAvailable != clipboardWasAvailable) {
      _m.update(() {});
    }
    _launcher.handle(e, _viewer);
    _displays.handle(e);
    final previousMultiScreen = _multiScreen.merged?.epoch;
    if (_multiScreen.receive(e)) {
      if (previousMultiScreen != _multiScreen.merged?.epoch) {
        _releaseAllInput();
        _zoom = 1;
        _pan = Offset.zero;
      }
      final state = e['multiscreen'];
      if (e['error'] is String || state is Map && state['error'] is String) {
        _showError(S.of(context).multiScreenUnavailable);
      }
      _setState(() {});
      return;
    }
    final previousWindowSlot = _remoteWindows.activeMobileStream?.slot;
    final previousWindowEpoch = _remoteWindows.activeMobileStream?.epoch;
    if (_remoteWindows.receive(e)) {
      _streamStalls.setMainVideoPaused(_remoteWindows.mainPaused);
      final nextWin = _remoteWindows.activeMobileStream;
      if (nextWin?.slot != previousWindowSlot || nextWin?.epoch != previousWindowEpoch) {
        _releaseAllInput();
        _zoom = 1;
        _pan = Offset.zero;
      }
      if (e['kind'] == 'window-error' && e['error'] is String) {
        _showError(e['error'] as String);
      } else if (e['kind'] == 'window-closed') {
        final name = (e['appName'] as String?)?.isNotEmpty == true
            ? e['appName'] as String
            : ((e['title'] as String?) ?? '');
        if (name.isNotEmpty) {
          _showHint(S.of(context).windowClosedNotice(name));
        }
      }
      _setState(() {});
      return;
    }
    switch (e['kind']) {
      case 'state':
        switch (e['state']) {
          case 'waiting':
            _hostReconnectAttempt = null;
            if (_switchingToControl) {
              _setState(() => _switchingWaitingApproval = true);
            } else if (!_recovery.active) {
              _setState(() => _phase = RemotePhase.waiting);
            }
          case 'recovering':
            if (_micOn || _micChanging) unawaited(_setMicrophone(false));
            _recovery.begin(_expireRecovery);
            _setState(() {
              _stats = resetStatsForRecovery(_statsTracker, _stats);
            });
            _releaseAllInput();
            _setState(() => _phase = _recovery.active ? RemotePhase.switching : RemotePhase.connecting);
          case 'connected':
            _displays.waitForList();
            if (_videoSize != null) {
              _recovery.end();
              _setState(() => _phase = RemotePhase.streaming);
              _syncCursorVisibility();
            }
        }
      case 'accepted':
        _hostReconnectAttempt = null;
        final grantedControl = e['mode'] == 'control';
        _controlGranted = grantedControl;
        final wasSwitching = _switchingToControl;
        if (wasSwitching) _switchingWaitingApproval = false;
        if (!grantedControl && _remote?.mode == 'control') {
          _controlRefusedByHost = true;
        } else if (grantedControl) {
          _controlRefusedByHost = false;
        }
        if (_videoSize == null) {
          _phase = (_recovery.active || _switchingToControl)
              ? RemotePhase.switching
              : RemotePhase.connecting;
        }
        _m.update(() {
          if (grantedControl && wasSwitching) {
            _m.viewOnly = false;
          } else if (!grantedControl) {
            _m.viewOnly = true;
          }
        });
        if (wasSwitching && !grantedControl) {
          _showHint(S.of(context).switchToControlViewOnly);
        }
        _syncCursorVisibility();
        _restoreSecurityPreferences();
      case 'video-size':
        if (!_receivedFirstFrame) {
          _receivedFirstFrame = true;
          widget.onFirstFrame?.call();
        }
        _recovery.end();
        _recovery.detail = null;
        _switchingToControl = false;
        _switchingWaitingApproval = false;
        _displays.waitForList();
        final (size, nextStats) = applyVideoSizeEvent(_stats, e);
        final firstFrame = _phase != RemotePhase.streaming;
        _setState(() {
          _videoSize = size;
          _phase = RemotePhase.streaming;
          _stats = nextStats;
        });
        if (firstFrame) _syncCursorVisibility();
      case 'cursor-state':
        _receiveCursorShape(e['cursor']);
      case 'picture-in-picture':
        _setState(() => _inPip = e['active'] == true);
        _streamStalls.check();
      case 'route':
        _statsTracker.applyRoute(e);
      case 'video-adapted':
        showAdaptationNotice(context, e, fixedSize: _requestedStreamFormat?.fixedSize ?? false);
        _setState(() => _stats = applyQualityOrVideoEvent(_stats, e));
        _syncRefreshRate();
      case 'quality-ready':
      case 'video-applied':
        final ready = e['kind'] == 'quality-ready';
        _setState(() => _stats = applyQualityOrVideoEvent(_stats, e));
        if (ready) {
          _qualityReady = true;
          _applyVideoQuality();
        } else {
          _finishVideoQuality(e);
        }
        _syncRefreshRate();
      case 'mode-applied':
        _setState(() => _stats = applyModeAppliedEvent(_stats, e));
        _applyVideoQuality();
      case 'capture-state':
        _setState(() => _stats = applyCaptureStateEvent(_stats, e));
      case 'display-list':
      case 'display-confirmed':
      case 'display-error':
        _applyVideoQuality();
      case 'mode-error':
        _setState(() => _stats = _stats.copyWith(pending: false));
        _applyVideoQuality();
        _showError(e['error'] as String? ?? S.of(context).remoteFailed);
      case 'session-error':
        _showError(e['error'] as String? ?? S.of(context).remoteFailed);
      case 'video-error':
      case 'quality-error':
        if (e['kind'] == 'video-error') {
          _setState(() => _stats = _stats.copyWith(pending: false));
        }
        if (!_finishVideoQuality(e)) {
          _showError(e['error'] as String? ?? S.of(context).remoteFailed);
        }
      case 'microphone-unavailable':
        _m.update(_clearMicrophone);
      case 'microphone-available':
        _setState(() => _micAvailable = true);
        _m.update(() {});
      case 'microphone-setup':
        if (_micChanging) _m.update(() => _micInstalling = true);
      case 'microphone-state':
      case 'microphone-error':
        final enabled = e['enabled'] == true;
        if (enabled && !_micChanging && !_micOn) return;
        _setState(() {
          _micChanging = _micInstalling = false;
          _micOn = enabled;
        });
        _m.update(() {});
        if (e['error'] case final String error) {
          _showError(S.of(context).microphoneError(error));
        }
      case 'quality-applied':
        final bitrate = (e['bitrate'] as num?)?.toInt();
        _setState(() => _stats = _stats.copyWith(bitrate: () => bitrate));
        _finishVideoQuality(e);
      case 'color-track':
        _statsTracker.clearLocalStats();
        _setState(() {
          _showHDR = e['codec'] == 'h265-hdr';
          _colorTextureId = (e['textureId'] as num?)?.toInt();
        });
      case 'codec-options':
        _setState(() {
          if (e['trueColorHardware'] case final bool supported) {
            _trueColorHardware = supported;
          }
          _stats = _stats.applyCodecEvent(e);
        });
      case 'codec-applied':
      case 'codec-error':
        final fallback = e['id'] == 'color-fallback';
        final request = _codecRequest;
        if (!fallback && request != null && e['id'] != request.id) break;
        final color = fallback ? _stats.codec : request?.color;
        _setState(() {
          _codecRequest = null;
          _stats = _stats
              .applyCodecEvent(e)
              .copyWith(clearLocalFrameStats: true);
        });
        if (e['kind'] == 'codec-error') {
          final s = S.of(context);
          if (color != null) {
            final message = _colorSwitchError(s, color, e['error']);
            _colorFeedback.value = (color: color, message: message);
            _showError(message);
          } else {
            _showError(s.videoCodecError);
          }
        }
        _applyVideoQuality();
      case 'decoder':
        _setState(
          () => _stats = _stats.copyWith(decoder: e['decoder'] as String?),
        );
      case 'frame-stats':
        _statsTracker.applyHostFrameStats(e, displaysBusy: _displays.busy);
      case 'local-frame-stats':
        _statsTracker.applyLocalFrameStats(e, displaysBusy: _displays.busy);
      case 'session-state':
        final st = e['session'];
        if (st is Map) {
          final sup = st['supports'];
          _hostSupports = sup is List ? sup.whereType<String>().toSet() : {};
          _hostVirtualDisplay = st['virtualDisplay'] == true;
          _applySecurity((
            privacy: st['privacy'] as String? ?? 'off',
            lockOnEnd: st['lockOnEnd'] == true,
            muted: st['muted'] == true,
            restoreSound: st['restoreSound'] != false,
          ));
          _restoreSecurityPreferences();
        }
      case 'error':
        _stopSessionMicrophone();
        if (_remote?.isAssist == false && _recovery.retry(e, background: _inBackground) &&
            (_manualReconnect || _recovery.active || e['errorCode'] != 'account_host_unavailable' || _hostReconnectAttempt == null)) {
          _releaseAllInput();
          _recovery.begin(_expireRecovery);
          _recovery.detail = e['error'] as String?;
          _manualReconnect = true;
          _hostReconnectAttempt = null;
          _setState(() => _phase = RemotePhase.switching);
          if (_inBackground) {
            _resumeRejoin = true;
          } else {
            _hostReconnectTimer = Timer(_recovery.next(immediate: e['errorCode'] == 'session_rejoin'), () => unawaited(_retryViewer()));
          }
          return;
        }
        _recovery.end();
        _recovery.detail = null;
        final hostUnavailable =
            _hostReconnectAttempt != null && _isAccountHostUnavailable(e);
        if (hostUnavailable && _retryAfterHostReconnect()) return;
        final wasSwitching = _switchingToControl;
        _switchingToControl = false;
        _switchingWaitingApproval = false;
        _hostReconnectAttempt = null;
        _releaseAllInput();
        _releaseRefreshRate();
        _clipboard?.close();
        final problem = _remote?.isAssist == true
            ? assistCodeError(context, e)
            : null;
        final rawError = e['error'] as String?;
        final switchError =
            wasSwitching && rawError == '被控端拒绝连接或确认超时'
            ? S.of(context).switchToControlDenied
            : null;
        _setState(() {
          _phase = RemotePhase.failed;
          _error = hostUnavailable
              ? S.of(context).routeHostUnavailable
              : problem ?? switchError ?? rawError ?? '连接失败';
          _assistProblem = problem;
        });
        if (problem != null) unawaited(_retryAssistCode(problem));
      case 'ended':
        _recovery.end();
        _switchingToControl = false;
        _switchingWaitingApproval = false;
        _awdlNotice.close();
        _multiScreen.bind(null);
        _releaseAllInput();
        _setCursorShape(null);
        _releaseRefreshRate();
        _setState(() {
          if (_phase != RemotePhase.failed) _phase = RemotePhase.ended;
          _stopSessionMicrophone();
        });
    }
    restoreDisplaysIfReady(
      _displays,
      e,
      ready:
          _canControl &&
          _phase == RemotePhase.streaming &&
          !_stats.pending && !_stats.codecPending &&
          _qualityChange == null &&
          _qualityRetry == null,
    );
  }

  void _syncCursorVisibility() {
    final local = _usesLocalCursor;
    if (!local) _setCursorShape(null);
    _viewer?.streamRemoteCursor(local);
    if (_controlGranted == true) _viewer?.showRemoteCursor(!local);
  }

  void _setCursorShape(_CursorShape? shape) {
    if (_m._cursorShape != shape) _m.update(() => _m._cursorShape = shape);
  }

  void _receiveCursorShape(Object? payload) {
    if (!_usesLocalCursor ||
        payload is! Map ||
        payload['available'] != true) {
      return;
    }

    final image = payload['png'];
    final width = payload['width'], height = payload['height'];
    final hotX = payload['hotX'], hotY = payload['hotY'];
    if (image is! String ||
        image.length > 7400 ||
        width is! num ||
        height is! num ||
        hotX is! num ||
        hotY is! num ||
        width <= 0 ||
        height <= 0) {
      return;
    }
    final size = Size(width.toDouble(), height.toDouble());
    final hotspot = Offset(hotX.toDouble(), hotY.toDouble());
    final previous = _m._cursorShape;
    if (previous != null &&
        previous.encoded == image &&
        previous.size == size &&
        previous.hotspot == hotspot) {
      return;
    }
    try {
      final bytes = previous != null && previous.encoded == image
          ? previous.bytes
          : base64Decode(image);
      _setCursorShape(_CursorShape(image, bytes, size, hotspot));
    } on FormatException {
      // Keep the current local cursor if the host image could not be decoded.
    }
  }

  String _trueColorUnavailable(S s) {
    if (_trueColorHardware == false) return s.androidTrueColorUnavailable;
    return _remoteIsMac
        ? s.macHostTrueColorUnavailable
        : s.trueColorUnavailable;
  }

  String _colorSwitchError(S s, String color, Object? error) => switch (error) {
    '两端不支持此编码' =>
      color == 'h265-444' ? _trueColorUnavailable(s) : s.hdrUnavailable,
    '视频设置不可用或另一项切换正在进行' => s.videoColorBusy,
    '编码器切换超时' => s.videoColorSwitchTimeout,
    '无法发送编码切换请求' => s.videoColorSendError,
    '主控端无法继续显示此色彩模式' => s.videoColorOutputError,
    _ => s.videoColorError,
  };

  void _setVideoCodec(String preference, {String? feedbackColor}) {
    final viewer = _viewer;
    if (viewer == null || _stats.codecPending) return;
    final color =
        feedbackColor ??
        switch (preference) {
          'normal' || 'h265-444' || 'h265-hdr' => preference,
          _ when _stats.usesColorStream => 'normal',
          _ => null,
        };
    if (preference == 'h265-444' &&
        !_stats.codecOptions.containsKey(preference)) {
      _showError(_trueColorUnavailable(S.of(context)));
      return;
    }
    if (!_stats.canSelectCodec(preference) ||
        _qualityChange != null ||
        (color != null && _displays.busy)) {
      if (color != null) {
        final message = S.of(context).videoColorBusy;
        _colorFeedback.value = (color: color, message: message);
        _showHint(message);
      }
      return;
    }
    _releaseAllInput();
    final id = _nextChangeId();
    _codecRequest = (id: id, color: color);
    _colorFeedback.value = null;
    _setState(() => _stats = _stats.copyWith(codecPending: true));
    _streamStalls.settingsChanged();
    viewer.setVideoCodec(id, preference);
  }

  void _applyVideoQuality() {
    final viewer = _viewer;
    if (viewer == null ||
        !_qualityReady ||
        _displays.busy ||
        _stats.pending ||
        _stats.codecPending ||
        _qualityChange != null ||
        _qualityRetry != null) {
      return;
    }
    final format = preferredStreamFormat(
      saved: _m.streamLimit,
      screen: _displays.desktopSize(_stats),
      extendedSizes: _stats.extendedSizes,
      fps: streamDisplayFrameRate(_preferredFrameRate, _displays.refreshMilliHz),
    );
    var changeFormat = _stats.formatReady && format != _requestedStreamFormat;
    if (changeFormat && _requestedStreamFormat == null && !format.fixedSize &&
        format.limit == _stats.limit && format.fps == _stats.targetFps) {
      _requestedStreamFormat = format;
      changeFormat = false;
    }
    final targetBitrate = _m.bitrateMbps == null
        ? automaticBitrateLimit(_stats.maxBitrate)
        : math.min(_m.bitrateMbps! * 1000000, _stats.maxBitrate);
    final changeBitrate =
        (_m.bitrateMbps != null || _requestedBitrate != null) &&
        _requestedBitrate != targetBitrate;
    if (!changeFormat && !changeBitrate) {
      return;
    }

    final id = _nextChangeId();
    _streamStalls.settingsChanged();
    _qualityChange = (
      id: id,
      revision: _qualityRevision,
      bitrate: changeFormat ? null : targetBitrate,
      format: changeFormat ? format : null,
    );
    _qualityResponseTimeout = Timer(
      Duration(seconds: changeFormat ? 32 : 12),
      () {
        if (!mounted || _qualityChange?.id != id) return;
        _qualityChange = null;
        _showError(S.of(context).videoQualityTimeout);
      },
    );
    // The host applies only one encoder change at a time. Read the latest
    // selection again after each acknowledgement before sending another step.
    if (changeFormat) {
      _diagnostics?.requestVideoFormat();
      viewer.setVideoFormat(id, format.limit.width.toInt(), format.limit.height.toInt(),
        format.fps, fixedSize: format.fixedSize);
    } else {
      viewer.setBitrate(id, targetBitrate);
    }
  }

  /// Asks the window for the display mode that matches the stream's frame
  /// rate (the plugin picks the highest mode ≤ it). Without this ColorOS keeps
  /// a full-screen video window at 60 Hz.
  void _syncRefreshRate() {
    final fps = _stats.targetFps;
    if (fps == null || fps <= 0 || fps == _requestedRefreshRate) return;
    _requestedRefreshRate = fps;
    unawaited(OpenRemoteNative.preferRefreshRate(fps));
  }

  /// The session is over: the window goes back to the system's choice.
  void _releaseRefreshRate() {
    if (_requestedRefreshRate == 0) return;
    _requestedRefreshRate = 0;
    unawaited(OpenRemoteNative.preferRefreshRate(0));
  }

  bool _finishVideoQuality(Map<String, Object?> event) {
    final change = _qualityChange;
    if (change == null || event['id'] != change.id) return false;
    _qualityResponseTimeout?.cancel();
    _qualityChange = null;
    final failed =
        event['kind'] == 'video-error' || event['kind'] == 'quality-error';
    final error = event['error'] as String?;
    if (failed &&
        event['fatal'] != true &&
        _qualityRetries < 16 &&
        isRetryableBusyEvent(event)) {
      _qualityRetries++;
      _qualityRetry = Timer(const Duration(milliseconds: 500), () {
        _qualityRetry = null;
        if (mounted) _applyVideoQuality();
      });
      return true;
    }
    _qualityRetries = 0;
    if (failed &&
        (change.revision == _qualityRevision || event['fatal'] == true)) {
      _showError(error ?? S.of(context).remoteFailed);
      return true;
    }
    if (!failed) {
      if (change.format != null) _requestedStreamFormat = change.format;
      if (change.bitrate != null) _requestedBitrate = change.bitrate;
    }
    _applyVideoQuality();
    return true;
  }

  void _sendHostSession() {
    final viewer = _viewer;
    if (viewer == null || !_canConfigureSecurity) return;
    viewer.setSession(
      _nextChangeId(),
      privacy: _m.privacyMode,
      lockOnEnd: _m.lockOnEnd,
      muted: _m.muteRemote,
      restoreSound: _m.restoreSound,
      virtualDisplay: _hostVirtualDisplay,
    );
  }
}
