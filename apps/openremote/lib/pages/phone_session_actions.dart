// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

/// Security, microphone, screenshot, relay and toolbar actions.
extension _SessionActions on _PhoneSessionPageState {
  bool get _canConfigureSecurity =>
      _controlGranted == true &&
      !_m.viewOnly &&
      _viewer != null &&
      _hostSupports != null &&
      _phase != RemotePhase.failed &&
      _phase != RemotePhase.ended;

  bool _canSet(String capability) =>
      !_m.viewOnly &&
      (!_live || (_canConfigureSecurity && _hostSupports!.contains(capability)));

  String? _securityAvailability(S s) {
    if (!_live) return null;
    if (_phase == RemotePhase.failed || _phase == RemotePhase.ended) {
      return s.sessionSecurityDisconnected;
    }
    if (_controlGranted == false) {
      return _needsControlUpgrade
          ? s.sessionSecurityViewMode
          : s.switchToControlViewOnly;
    }
    if (_m.viewOnly) return s.sessionSecurityViewMode;
    if (_controlGranted == null) return s.sessionSecurityWaitingForControl;
    if (_hostSupports == null) return s.sessionSecurityWaitingForCapabilities;
    if (!_hostSupports!.any(
      const {'privacy', 'lock', 'mute', 'volume'}.contains,
    )) {
      return s.unsupportedOnRemote;
    }
    return null;
  }

  bool get _needsControlUpgrade =>
      _live &&
      _m.viewOnly &&
      _controlGranted == false &&
      !_controlRefusedByHost &&
      _remote?.mode == 'view';

  void _toggleViewOnly() {
    if (_switchingToControl || _restartingViewer) return;
    if (!_live || _controlGranted == true) {
      _m.update(() => _m.viewOnly = !_m.viewOnly);
      _restoreSecurityPreferences();
      return;
    }
    if (_controlGranted == null) {
      _showHint(S.of(context).sessionSecurityWaitingForControl);
      return;
    }
    if (_controlRefusedByHost || _remote?.mode == 'control') {
      _showHint(S.of(context).switchToControlViewOnly);
      return;
    }
    if (_phase != RemotePhase.streaming) {
      _showError(S.of(context).sessionSecurityDisconnected);
      return;
    }
    unawaited(_switchToControl());
  }

  Future<void> _switchToControl() async {
    final remote = _remote;
    if (remote == null || _switchingToControl || _restartingViewer) return;
    _switchingToControl = true;
    _switchingWaitingApproval = false;
    _controlRefusedByHost = false;
    _manualReconnect = false;
    _hostReconnectAttempt = remote.isAssist ? null : 0;

    final current = _viewer;
    final currentSize = _videoSize;
    if (currentSize != null) _retainedSize = currentSize;
    if (current != null && currentSize != null) {
      await _captureBackground(current);
    }
    if (!mounted || !_switchingToControl) return;

    _remote = remote.withMode('control');
    _setState(() => _phase = RemotePhase.switching);
    await _retryViewer(keepSwitching: true);
  }

  SessionSecurityOptions get _securityOptions => (
    privacy: _m.privacyMode,
    lockOnEnd: _m.lockOnEnd,
    muted: _m.muteRemote,
    restoreSound: _m.restoreSound,
  );

  void _applySecurity(SessionSecurityOptions options) {
    _m.update(() {
      _m.privacyScreen = options.privacy != 'off';
      _m.privacyMode = options.privacy;
      _m.lockOnEnd = options.lockOnEnd;
      _m.muteRemote = options.muted;
      _m.restoreSound = options.restoreSound;
    });
  }

  void _restoreSecurityPreferences() {
    if (!_canConfigureSecurity) return;
    final restored = _securityPreferences.restore(
      _securityOptions,
      _hostSupports,
    );
    if (restored == null) return;
    _applySecurity(restored);
    _sendHostSession();
  }

  void _changeSecurity(VoidCallback edit) {
    final before = _securityOptions;
    _m.update(edit);
    if (_canConfigureSecurity) {
      _securityPreferences.remember(before, _securityOptions);
    }
    _sendHostSession();
  }

  void _setClipboardSync(bool enabled) {
    _m.update(() => _m.syncClipboard = enabled);
    _clipboard?.setSyncEnabled(enabled);
  }

  void _clearMicrophone() {
    _micAvailable = _micOn = _micChanging = _micInstalling = false;
    _micRequest = null;
  }

  void _stopSessionMicrophone() {
    // A reconnect may retain the old viewer for its last picture. Stop audio
    // immediately and invalidate any permission prompt still in flight.
    if (_micOn || _micChanging) _viewer?.setMicrophone(false).ignore();
    _clearMicrophone();
  }

  Future<void> _setMicrophone(bool enabled) async {
    final viewer = _viewer;
    if (viewer == null ||
        (enabled && (!_micAvailable || !_canControl || _micChanging))) {
      return;
    }
    final request = _micRequest = Object();
    _m.update(() {
      _micChanging = enabled;
      _micInstalling = false;
      if (!enabled) _micOn = false;
    });
    var waitingForHost = false;
    try {
      if (enabled && _PhoneSessionPageState._isMobileOS) {
        final allowed = await _PhoneSessionPageState._sessionWindow
            .invokeMethod<bool>('requestMicrophone');
        if (!mounted ||
            viewer != _viewer ||
            !_canControl ||
            _micRequest != request) {
          return;
        }
        if (allowed != true) {
          denied("mic","viewer");
          _showError(
            S.of(context).microphoneError('microphone-permission-denied'),
          );
          return;
        }
      }
      await viewer.setMicrophone(enabled);
      waitingForHost = enabled;
    } on PlatformException catch (error) {
      if (mounted && viewer == _viewer) {
        _showError(error.message ?? S.of(context).operationUnavailable);
      }
    } on MissingPluginException {
      if (mounted && viewer == _viewer) {
        _showError(S.of(context).operationUnavailable);
      }
    } finally {
      if (!waitingForHost &&
          mounted &&
          viewer == _viewer &&
          _micRequest == request) {
        _m.update(() => _micChanging = _micInstalling = false);
      }
    }
  }

  Future<void> _refreshMobileInputs() async {
    if (!_PhoneSessionPageState._isMobileOS) return;
    try {
      final capabilities = await _PhoneSessionPageState._sessionWindow
          .invokeMapMethod<String, Object?>('capabilities');
      if (mounted) _applyPeripheralsMap(capabilities ?? const {});
    } on MissingPluginException {
      // Preview runners have no mobile window.
    } on PlatformException {
      if (mounted) _applyPeripheralsMap(const {});
    }
  }

  Future<void> _openAccessibilitySettings() async {
    if (!_PhoneSessionPageState._isMobileOS ||
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    try {
      await _PhoneSessionPageState._sessionWindow.invokeMethod<void>(
        'openAccessibilitySettings',
      );
    } on MissingPluginException {
      // No native window in widget tests.
    } on PlatformException {
      if (mounted) _showError(S.of(context).operationUnavailable);
    }
  }

  Future<void> _openSharedKeyboardSettings(
    BuildContext panelContext, {
    required bool side,
  }) async {
    if (side) {
      _closeSidePanel();
    } else {
      Navigator.pop(panelContext);
    }
    _modalOpen = true;
    _syncMobileInputState();
    try {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => MobileKeyboardSettingsPage(
            settings: _keyboardSettings,
            mobileSettings: _mobileInput,
          ),
        ),
      );
    } finally {
      _modalOpen = false;
      await _keyboardSettings.load();
      await _mobileInput.load();
      _syncMobileInputState();
    }
  }

  Future<void> _showAccessibilityDisclosure(BuildContext dialogContext) async {
    final s = S.of(dialogContext);
    _modalOpen = true;
    _syncMobileInputState();
    try {
      final proceed = await showOUDialog<bool>(
        dialogContext,
        builder: (ctx) => ORDialog(
          title: s.accessibilityDisclosureTitle,
          width: 360,
          actions: [
            ORButton(
              label: s.cancel,
              variant: ORButtonVariant.ghost,
              onPressed: () => Navigator.pop(ctx, false),
            ),
            ORButton(
              label: s.openSystemSettings,
              variant: ORButtonVariant.primary,
              onPressed: () => Navigator.pop(ctx, true),
            ),
          ],
          child: Text(
            s.accessibilityDisclosureBody,
            style: ctx.or.text.body.copyWith(color: ctx.or.colors.textSecondary),
          ),
        ),
      );
      if (proceed == true && mounted) {
        _mobileInput.update(() => _mobileInput.fullKeyboardControl = true);
        await _openAccessibilitySettings();
      }
    } finally {
      _modalOpen = false;
      _syncMobileInputState();
    }
  }

  Future<void> _enterPictureInPicture(
    BuildContext panelContext,
    bool side,
  ) async {
    if (_videoSize == null) return;
    final s = S.of(panelContext);
    if (side) {
      _closeSidePanel();
    } else {
      Navigator.pop(panelContext);
    }
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      final rect = _pictureRect;
      final stage = _stageContext?.findRenderObject();
      final viewer = _viewer;
      final bool? ok;
      if (defaultTargetPlatform == TargetPlatform.iOS &&
          rect != null &&
          stage is RenderBox &&
          viewer != null) {
        final origin = stage.localToGlobal(rect.topLeft);
        ok = await viewer.enterPictureInPicture(
          x: origin.dx,
          y: origin.dy,
          width: rect.width,
          height: rect.height,
        );
      } else {
        ok = await _PhoneSessionPageState._sessionWindow.invokeMethod<bool>(
          'pictureInPicture',
        );
      }
      if (mounted && ok != true) _showError(s.operationUnavailable);
    } on PlatformException catch (error) {
      if (mounted) _showError(error.message ?? s.operationUnavailable);
    } on MissingPluginException {
      if (mounted) _showError(s.operationUnavailable);
    }
  }

  Future<void> _takeScreenshot() async {
    final viewer = _viewer;
    final s = S.of(context);
    if (viewer == null || _videoSize == null) {
      _showHint(s.noRemoteFrame);
      return;
    }
    try {
      final frame = await viewer.screenshot();
      if (!mounted || viewer != _viewer) return;
      await _PhoneSessionPageState._sessionWindow.invokeMethod<void>(
        'shareScreenshot',
        frame.png,
      );
    } on PlatformException catch (error) {
      if (mounted) {
        _showError(
          error.code == 'no_frame'
              ? s.noRemoteFrame
              : error.message ?? s.operationUnavailable,
        );
      }
    } on MissingPluginException {
      if (mounted) _showError(s.operationUnavailable);
    }
  }

  Future<void> _setRelay(bool enabled) async {
    if (!_live || _restartingViewer || _relayOnly == enabled) return;
    if (_viewer == null && _phase == RemotePhase.connecting) return;
    _manualReconnect = false;
    _hostReconnectAttempt = _remote?.isAssist == false ? 0 : null;
    _m.update(() => _relayOnly = enabled);
    await _retryViewer();
  }

  bool get _canLockNow =>
      _live &&
      _canControl &&
      const {'macos', 'windows'}.contains(_remote?.platform);

  void _lockDesktop() {
    if (_canLockNow) {
      _releaseAllInput();
      if (_hostSupports?.contains('lock-now') == true) {
        _viewer?.input({'kind': 'lock-now'});
        return;
      }
      _sendCombo(
        _remoteIsMac
            ? const ['ControlLeft', 'MetaLeft', 'KeyQ']
            : const ['MetaLeft', 'KeyL'],
      );
    }
  }

  void _resetPicture() {
    _zoomIndicatorTimer?.cancel();
    _setState(() {
      _zoom = 1;
      _pan = Offset.zero;
      _showZoomIndicator = false;
    });
  }

  /// Shows or collapses the toolbar. The choice is remembered for the host,
  /// the same as picking it under toolbar visibility.
  void _setToolbarShown(bool shown) {
    if (!shown) _sidePanel = false;
    _m.updateOptions(() => _m.toolbarVisibility = shown ? 'always' : 'hidden');
  }

  void _closeSidePanel() {
    _setState(() => _sidePanel = false);
    _syncMobileInputState();
  }

  void _backFromPanel() {
    if (_panel.value == _SessionPanel.controls) {
      _closeSidePanel();
    } else {
      _panel.value = _panel.value.parent;
    }
  }

  void _openOperations(BuildContext context) {
    _panel.value = _SessionPanel.controls;
    _releaseAllInput();
    unawaited(_refreshMobileInputs());
    if (_useSidePanel) {
      _setState(() => _sidePanel = true);
      _syncMobileInputState();
      return;
    }
    _bottomSheetOpen = true;
    _syncMobileInputState();
    unawaited(
      showModalBottomSheet<void>(
        constraints: const BoxConstraints(maxWidth: 540),
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        barrierColor: Colors.black.withValues(alpha: 0.2),
        builder: (sheet) {
          final panel = _OperationsSheet(
            session: this,
            onRotate: () {
              // Close the bottom sheet; landscape uses the side panel instead.
              Navigator.pop(context);
              _m.landscape = !_m.landscape;
            },
            onExit: () {
              Navigator.pop(context);
              Navigator.pop(context);
            },
            onScreenshot: () {
              Navigator.pop(context);
              unawaited(_takeScreenshot());
            },
          );
          if (MediaQuery.sizeOf(sheet).shortestSide < 600) return panel;
          // A tablet has room to leave the dock in view. Tapping it closes the
          // panel like the rest of the picture does.
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: panel),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => Navigator.pop(sheet),
                child: SizedBox(
                  width: double.infinity,
                  height:
                      ORSpace.md + ORSessionDock.barHeight + MediaQuery.paddingOf(sheet).bottom,
                ),
              ),
            ],
          );
        },
      ).whenComplete(() {
        _bottomSheetOpen = false;
        if (mounted) _syncMobileInputState();
      }),
    );
  }
}
