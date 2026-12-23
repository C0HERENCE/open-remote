// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

/// Computes the viewport insets to avoid physical screen cutouts (Dynamic Island,
/// notch, punch-hole) on left, right, and top edges. Bottom home-indicator /
/// gesture-bar insets are excluded so iPad and landscape phones never gain extra
/// blank bottom space, while portrait bottom cutouts are cleared by the bottom
/// dock's [SafeArea]. Returns [EdgeInsets.zero] when [avoidObstructions] is off.
@visibleForTesting
EdgeInsets sessionObstructionInsets({
  required EdgeInsets padding,
  required EdgeInsets viewPadding,
  required bool landscape,
  required bool avoidObstructions,
}) {
  if (!avoidObstructions) return EdgeInsets.zero;
  final left = math.max(viewPadding.left, padding.left);
  final right = math.max(viewPadding.right, padding.right);
  final top = math.max(viewPadding.top, padding.top);
  return EdgeInsets.fromLTRB(left, top, right, 0);
}

/// Layout of the session: dock, side panel, stage and remote picture.
extension _SessionStage on _PhoneSessionPageState {
  RemoteStats get _hudStats {
    final activeWin = _remoteWindows.activeMobileStream;
    if (activeWin == null) return _stats;
    return mergeWindowHudStats(
      _stats,
      activeWin,
      _remoteWindows.stats[activeWin.slot],
    );
  }

  Widget _body(BuildContext context, bool landscape) {
    final s = S.of(context);
    final media = MediaQuery.of(context);
    final pad = media.padding;
    final viewPad = media.viewPadding;
    final rawSafe = EdgeInsets.fromLTRB(
      math.max(viewPad.left, pad.left),
      math.max(viewPad.top, pad.top),
      math.max(viewPad.right, pad.right),
      math.max(viewPad.bottom, pad.bottom),
    );
    final viewportInset = sessionObstructionInsets(
      padding: pad,
      viewPadding: viewPad,
      landscape: landscape,
      avoidObstructions: _m.avoidObstructions,
    );
    // Keep landscape right dock and side panel inside the right safe area so
    // notches, Dynamic Island and punch-holes never cover interactive buttons.
    final dockRight = landscape ? rawSafe.right : 0.0;
    final dockTop = landscape ? rawSafe.top : 0.0;
    final keyboardInset = media.viewInsets.bottom;
    final controlsEnabled = _controlAllowed;
    final showShortcutKeys = controlsEnabled && _keyboardFocus.hasFocus && keyboardInset > 0;
    // The portrait dock loses its bottom safe-area padding above the keyboard.
    final coveredDockPadding = !landscape
        ? (media.viewPadding.bottom - pad.bottom).clamp(0.0, keyboardInset)
        : 0.0;
    final coveredHeight =
        keyboardInset - coveredDockPadding + (showShortcutKeys ? _ShortcutKeys.height : 0.0);

    final showAllItem = ORDockItem(
      icon: AppIcons.gridView,
      label: s.showAllWindows,
      onTap: controlsEnabled
          ? () {
              if (_live) {
                _sendCombo(
                  _remoteIsMac ? const ['ControlLeft', 'ArrowUp'] : const ['MetaLeft', 'Tab'],
                );
              } else {
                _showHint(_remoteIsMac ? 'Ctrl + ↑' : 'Win + Tab');
              }
            }
          : null,
    );
    final showDesktopItem = ORDockItem(
      icon: AppIcons.desktop,
      label: s.showDesktop,
      onTap: controlsEnabled
          ? () {
              if (_live) {
                _sendCombo(_remoteIsMac ? const ['F11'] : const ['MetaLeft', 'KeyD']);
              } else {
                _showHint(_remoteIsMac ? 'F11' : 'Win + D');
              }
            }
          : null,
    );
    final keyboardItem = ORDockItem(
      icon: AppIcons.keyboardAlt,
      label: s.keyboard,
      active: controlsEnabled && _keyboardFocus.hasFocus,
      onTap: controlsEnabled
          ? () {
              if (_keyboardFocus.hasFocus) {
                _keyboardFocus.unfocus();
              } else {
                _resetKeyboardSentinel();
                _keyboardFocus.requestFocus();
              }
            }
          : null,
    );
    final opsItem = ORDockItem(
      icon: AppIcons.tune,
      label: s.operations,
      active: _sidePanel,
      onTap: () {
        if (_sidePanel) {
          _closeSidePanel();
        } else {
          _openOperations(context);
        }
      },
    );

    final hideItem = ORDockItem(
      icon: landscape ? AppIcons.doubleArrowRight : AppIcons.doubleArrowDown,
      label: s.hideToolbar,
      onTap: () => _setToolbarShown(false),
    );
    final dockItems = landscape
        ? [opsItem, keyboardItem, showDesktopItem, showAllItem, hideItem]
        : [showAllItem, showDesktopItem, keyboardItem, opsItem, hideItem];
    // Use the full landscape height when typing so square cells keep their size.
    final tabletRail = !_lockPortraitOnExit && media.size.width >= 600;
    final dockHeight = (media.size.shortestSide - dockTop).clamp(
      tabletRail ? 56.0 * dockItems.length : 220.0,
      tabletRail ? 68.0 * dockItems.length : double.infinity,
    );
    final dockWidth = landscape ? dockHeight / dockItems.length : 0.0;
    final pending = _live && !_sessionReady && !_recoveringPicture && !_inPip;
    final visible = pending || _toolbarVisible;
    final sideRight = dockRight + (visible ? dockWidth : 0.0);
    // The dock floats on tablets, so the panel floats beside it.
    final panelGap = media.size.shortestSide >= 600 ? ORSpace.md : 0.0;
    final items = pending
        ? [for (final item in dockItems) ORDockItem(icon: item.icon, label: item.label)]
        : dockItems;
    final sessionDock = ORSessionDock(
      axis: landscape ? Axis.vertical : Axis.horizontal,
      items: items,
    );
    final stage = Focus(
      focusNode: _hardwareFocus,
      autofocus: true,
      onKeyEvent: _onHardwareKey,
      child: Builder(
        builder: (context) => _stage(
          context,
          viewportInset: viewportInset,
          overlayInset: EdgeInsets.fromLTRB(
            rawSafe.left,
            rawSafe.top,
            landscape ? sideRight : rawSafe.right,
            0,
          ),
          keysInset: landscape
              ? EdgeInsets.fromLTRB(rawSafe.left, rawSafe.top, dockRight + dockWidth, 0)
              : EdgeInsets.fromLTRB(rawSafe.left, rawSafe.top, rawSafe.right, 0),
          handleInset: EdgeInsets.fromLTRB(rawSafe.left, rawSafe.top, dockRight, 0),
          toolbarVisible: visible,
          showShortcutKeys: showShortcutKeys,
          coveredHeight: coveredHeight,
        ),
      ),
    );
    // The dock floats over the picture and slides away when hidden.
    Widget sliding(Widget child, Offset hidden) => IgnorePointer(
      ignoring: pending || !visible,
      child: AnimatedSlide(
        duration: ORMotion.normal,
        curve: ORMotion.standard,
        offset: visible ? Offset.zero : hidden,
        child: AnimatedOpacity(duration: ORMotion.normal, opacity: visible ? 1 : 0, child: child),
      ),
    );
    final devices = _peripherals.value;
    return Stack(
      children: [
        Positioned.fill(
          child: landscape
              ? stage
              : Column(
                  children: [
                    Expanded(child: stage),
                    ClipRect(child: sliding(sessionDock, const Offset(0, 1.1))),
                  ],
                ),
        ),
        if (!_lockPortraitOnExit && _hasPeripherals && !_hintDismissed && !_inPip)
          Positioned(
            top: rawSafe.top + 8,
            left: 48,
            right: 48,
            child: Center(
              child: ORSessionGlass(
                borderRadius: BorderRadius.circular(24),
                child: TextButton(
                  onPressed: () => _setState(() => _hintDismissed = true),
                  child: Text(
                    [
                      ?devices.primaryKeyboardName,
                      if (_immersiveMouse.platformCaptured)
                        s.mouseCaptureHint
                      else
                        ?devices.primaryMouseName,
                      '×',
                    ].join(' · '),
                    style: const TextStyle(color: Colors.white),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
          ),
        if (_useSidePanel) ...[
          Positioned.fill(
            right: sideRight,
            child: IgnorePointer(
              ignoring: !_sidePanel,
              child: GestureDetector(
                onTap: _closeSidePanel,
                child: AnimatedOpacity(
                  duration: ORMotion.normal,
                  opacity: _sidePanel ? 1 : 0,
                  child: const ColoredBox(color: Color(0x1A000000)),
                ),
              ),
            ),
          ),
          Positioned(
            top: dockTop + panelGap,
            bottom: panelGap,
            right: sideRight + panelGap,
            child: ClipRect(
              child: IgnorePointer(
                ignoring: !_sidePanel,
                child: AnimatedSlide(
                  duration: ORMotion.normal,
                  curve: ORMotion.standard,
                  offset: _sidePanel ? Offset.zero : const Offset(1.05, 0),
                  child: _OperationsSheet(
                    side: true,
                    session: this,
                    onRotate: () => _m.landscape = !_m.landscape,
                    onExit: () => Navigator.pop(context),
                    onScreenshot: () {
                      _closeSidePanel();
                      unawaited(_takeScreenshot());
                    },
                  ),
                ),
              ),
            ),
          ),
        ],
        if (landscape && !_inPip)
          Positioned(
            top: dockTop,
            bottom: 0,
            right: dockRight,
            child: ClipRect(
              child: sliding(
                LayoutBuilder(
                  builder: (context, box) {
                    final rail = SizedBox(height: dockHeight, child: sessionDock);
                    return box.maxHeight < dockHeight
                        ? SingleChildScrollView(primary: false, child: rail)
                        : Center(widthFactor: 1, child: rail);
                  },
                ),
                const Offset(1.1, 0),
              ),
            ),
          ),
      ],
    );
  }

  Widget _stage(
    BuildContext context, {
    EdgeInsets viewportInset = EdgeInsets.zero,
    EdgeInsets overlayInset = EdgeInsets.zero,
    EdgeInsets keysInset = EdgeInsets.zero,
    EdgeInsets handleInset = EdgeInsets.zero,
    required bool toolbarVisible,
    required bool showShortcutKeys,
    required double coveredHeight,
  }) {
    _stageContext = context;
    final s = S.of(context);
    final t = context.or.text;
    final notice = widget.connection.notice;
    final pending = _live && !_sessionReady && !_recoveringPicture && !_inPip;
    final leftOverlay = overlayInset.left;
    final rightOverlay = overlayInset.right;
    final topOverlay = overlayInset.top;
    final canvas = LayoutBuilder(
      builder: (context, box) {
        final stage = box.biggest;
        final left = viewportInset.left.clamp(0.0, stage.width);
        final right = (stage.width - viewportInset.right).clamp(
          left,
          stage.width,
        );
        final top = viewportInset.top.clamp(0.0, stage.height);
        final bottom = (stage.height - viewportInset.bottom).clamp(
          top,
          stage.height,
        );
        // The picture stays inside the obstruction-free viewport; the floating
        // dock never moves it. Virtual keys stay clear of cutouts and dock.
        final viewport = Rect.fromLTRB(left, top, right, bottom);
        final handleLeft = handleInset.left.clamp(0.0, stage.width);
        final handleRight = (stage.width - handleInset.right).clamp(
          handleLeft,
          stage.width,
        );
        final handleTop = handleInset.top.clamp(0.0, stage.height);
        _vkFullArea = Rect.fromLTRB(
          handleLeft,
          handleTop,
          handleRight,
          stage.height,
        );
        final keysLeft = keysInset.left.clamp(0.0, stage.width);
        final keysRight = (stage.width - keysInset.right).clamp(
          keysLeft,
          stage.width,
        );
        final keysTop = keysInset.top.clamp(0.0, stage.height);
        final keysBottom = (stage.height - keysInset.bottom).clamp(
          keysTop,
          stage.height,
        );
        final keysArea = Rect.fromLTRB(keysLeft, keysTop, keysRight, keysBottom);
        final base = _baseScreenRect(viewport, coveredHeight);
        _lastBaseRect = base;
        _lastStageViewport = viewport;
        _pan = _clampPan(_pan, viewport, base, _zoom);
        if (viewport != _lastViewport) {
          _lastViewport = viewport;
          if (_controlAllowed) {
            _pan = _panToRevealCursor(viewport, base);
          }
        }
        final screen = _pictureAt(base, _zoom, _pan);
        _pictureRect = screen.intersect(viewport);
        void moveCursor(Offset delta) =>
            _moveCursorByPixels(delta, viewport, base);
        final controls = _controlAllowed && !_inPip;
        final showLocalCursor = _usesLocalCursor && _controlAllowed;

        return ClipRect(
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // Trackpad / touch / pinch-zoom surface (the whole stage).
              Positioned.fill(
                child: _trackStageGestures(
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    supportedDevices: const {
                      PointerDeviceKind.touch,
                      PointerDeviceKind.stylus,
                    },
                    onScaleStart: (d) {
                      // Flutter also feeds pan/zoom into ScaleGestureRecognizer,
                      // even with supportedDevices restricted to touch/stylus.
                      _trackpadScale = d.kind == PointerDeviceKind.trackpad;
                      if (_trackpadScale) return;
                      _scaleStartZoom = _zoom;
                      _scaleStartPan = _pan;
                      _scaleStartFocal = d.localFocalPoint;
                      _lastFocal = d.localFocalPoint;
                      _twoFingerGesture = null;
                      _touchDragging = false;
                      if (controls &&
                          _m.touchMode &&
                          !_stageHadMultiplePointers &&
                          d.pointerCount == 1) {
                        _twoFingerTap.reset();
                        final p = _stageToRemote(_stageTouchOrigin, screen);
                        _m.cursor = p;
                        _sendMove(p);
                        _sendButton(0, down: true);
                        _touchDragging = true;
                      }
                    },
                    onScaleUpdate: (d) {
                      if (_trackpadScale) return;
                      if (d.pointerCount >= 2) {
                        if (_touchDragging) {
                          _sendButton(0, down: false);
                          _touchDragging = false;
                        }
                        final travel = d.localFocalPoint - _scaleStartFocal;
                        // Classify once so a scroll cannot turn into a zoom mid-swipe.
                        if (_twoFingerGesture == null) {
                          if (!controls || (d.scale - 1).abs() > 0.08) {
                            _twoFingerGesture = _TwoFingerGesture.zoom;
                          } else if (travel.distance >= 8) {
                            _twoFingerGesture = _TwoFingerGesture.scroll;
                          }
                        }
                        if (_twoFingerGesture != null) {
                          _twoFingerTap.reset();
                        }
                        if (_twoFingerGesture == _TwoFingerGesture.zoom) {
                          final nextZoom = (_scaleStartZoom * d.scale).clamp(
                            1.0,
                            4.0,
                          );
                          final nextPan = _clampPan(
                            _scaleStartPan + travel,
                            viewport,
                            base,
                            nextZoom,
                          );
                          _setState(() {
                            if (nextZoom != _zoom) {
                              _zoomIndicatorTimer?.cancel();
                              _showZoomIndicator = true;
                            }
                            _zoom = nextZoom;
                            _pan = nextZoom <= 1.01 ? Offset.zero : nextPan;
                          });
                        } else if (_twoFingerGesture ==
                            _TwoFingerGesture.scroll) {
                          final delta = d.localFocalPoint - _lastFocal;
                          const scrollGain = 3.5;
                          _sendWheel(
                            (-delta.dx * scrollGain).round(),
                            (-delta.dy * scrollGain).round(),
                          );
                          _lastFocal = d.localFocalPoint;
                        }
                        return;
                      }

                      // Single finger.
                      if (_stageHadMultiplePointers) return;
                      if (!controls) {
                        // In view-only mode, single finger pans when zoomed in.
                        if (_zoom > 1.02) {
                          _setState(
                            () => _pan = _clampPan(
                              _pan + d.focalPointDelta,
                              viewport,
                              base,
                              _zoom,
                            ),
                          );
                        }
                        return;
                      }
                      if (_m.touchMode) {
                        final p = _stageToRemote(d.localFocalPoint, screen);
                        _m.cursor = p;
                        _sendMove(p);
                      } else {
                        moveCursor(d.focalPointDelta);
                      }
                    },
                    onScaleEnd: (_) {
                      if (_trackpadScale) return;
                      if (_twoFingerGesture == _TwoFingerGesture.zoom &&
                          _showZoomIndicator) {
                        _zoomIndicatorTimer?.cancel();
                        _zoomIndicatorTimer = Timer(
                          const Duration(milliseconds: 600),
                          () {
                            if (mounted) {
                              _setState(() => _showZoomIndicator = false);
                            }
                          },
                        );
                      }
                      if (_touchDragging) {
                        _sendButton(0, down: false);
                        _touchDragging = false;
                      }
                    },
                    onTapUp: !controls
                        ? null
                        : (d) {
                            if (_stageHadMultiplePointers) return;
                            if (_m.touchMode) {
                              final p = _stageToRemote(d.localPosition, screen);
                              _m.cursor = p;
                              _sendTapClick(0, at: p);
                            } else {
                              _sendTapClick(0);
                            }
                          },
                    child: const ColoredBox(color: Colors.black),
                  ),
                  holdDrag: controls && !_m.touchMode,
                  screen: screen,
                  moveCursor: moveCursor,
                ),
              ),
              Positioned.fromRect(
                rect: viewport,
                child: ClipRect(
                  key: const ValueKey('phone-session-viewport'),
                  child: _Entrance(
                    key: ValueKey('picture-${!_live || _hasShownPicture}'),
                    completed: _skipEntrance,
                    duration: const Duration(milliseconds: 520),
                    scale: _live ? 1.06 : 1.03,
                    child: _remotePicture(
                      screen.shift(-viewport.topLeft),
                      showLocalCursor: showLocalCursor,
                    ),
                  ),
                ),
              ),
              if (_live)
                Positioned.fill(
                  left: leftOverlay,
                  top: topOverlay,
                  right: rightOverlay,
                  child: _phase == RemotePhase.switching && !_connectionCovered
                      ? (_switchingToControl
                            ? ReconnectOverlay(
                                key: const ValueKey(
                                  'switching-to-control-overlay',
                                ),
                                label: _switchingWaitingApproval && _remote?.isAssist == true
                                    ? s.waitingControlApproval(
                                        widget.deviceName,
                                      )
                                    : s.switchingToControl,
                                delay: Duration.zero,
                              )
                            : const ReconnectOverlay())
                      : AnimatedSwitcher(
                        duration: const Duration(milliseconds: 360),
                        layoutBuilder: (current, previous) => Stack(
                          fit: StackFit.expand,
                          children: [...previous, ?current],
                        ),
                        child: !_sessionReady
                            ? _StatusOverlay(
                                key: ValueKey(
                                  _connectionCovered && notice?.opening != true
                                      ? 'update'
                                      : _phase == RemotePhase.failed || _phase == RemotePhase.ended
                                      ? _phase
                                      : 'connecting',
                                ),
                                deviceName: widget.deviceName,
                                phase: _phase == RemotePhase.waiting && _remote?.isAssist != true
                                    ? RemotePhase.connecting
                                    : _phase,
                                error: _error,
                                detail: _recovery.detail,
                                notice: _connectionCovered && notice?.opening != true ? notice : null,
                                reconnecting: _videoSize != null || widget.connection.generation > 0,
                                diagnosticsLabel: _diagnostics == null && _phase != RemotePhase.failed
                                    ? null
                                    : _copyDiagnosticsLabel,
                                onCopyDiagnostics: () =>
                                    unawaited(_copyDiagnostics()),
                                retryLabel: _assistProblem != null
                                    ? s.connectWithCode
                                    : _offerAutomaticRoute
                                    ? s.useAutomaticRoute
                                    : s.remoteDisplayReconnect,
                                onRetry: _assistProblem != null
                                    ? () => _retryAssistCode(_assistProblem!)
                                    : _offerAutomaticRoute
                                    ? () => _setRelay(false)
                                    : reconnect,
                                onExit: () => Navigator.pop(context),
                              )
                            : const SizedBox.shrink(),
                      ),
                ),
              if (!pending && notice != null && !notice.coversPicture && !_inPip)
                Positioned(
                  top: topOverlay + ORSpace.md,
                  left: leftOverlay + ORSpace.md,
                  right: rightOverlay + ORSpace.md,
                  child: Center(child: SessionNoticeBanner(notice: notice, overPicture: true)),
                ),
              if (_m.stats && !_inPip && (_sessionReady || _recoveringPicture))
                Positioned(
                  left: leftOverlay + ORSpace.md,
                  top: topOverlay + ORSpace.md,
                  child: SessionNetworkOverlay(
                    stats: _live
                        ? _hudStats
                        : sessionNetworkPreviewStats.copyWith(since: _since),
                  ),
                ),
              Positioned(
                top: topOverlay + ORSpace.md,
                left: leftOverlay,
                right: rightOverlay,
                child: IgnorePointer(
                  child: Center(
                    child: AnimatedSwitcher(
                      duration: ORMotion.fast,
                      child: _showZoomIndicator
                          ? _Capsule(
                              key: const ValueKey(
                                'phone-session-zoom-indicator',
                              ),
                              child: Text(
                                '${_zoom.toStringAsFixed(1)}×',
                                style: t.bodyStrong,
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
              if (_remoteWindows.activeMobileStream case final activeWin?)
                if (!_inPip)
                  Positioned(
                    top: topOverlay + ORSpace.sm,
                    left: leftOverlay + ORSpace.md,
                    right: rightOverlay + ORSpace.md,
                    child: Center(
                      child: _Capsule(
                        key: const ValueKey('phone-window-bar'),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            () {
                              final item = _remoteWindows.windows
                                  .where((w) => w.windowId == activeWin.windowId)
                                  .firstOrNull;
                              final key = item?.iconKey ?? 'pid_${activeWin.pid}';
                              final iconBytes = _remoteWindows.icons[key];
                              if (iconBytes != null && iconBytes.isNotEmpty) {
                                return ClipRRect(
                                  borderRadius: BorderRadius.circular(3),
                                  child: Image.memory(
                                    iconBytes,
                                    width: 14,
                                    height: 14,
                                    fit: BoxFit.contain,
                                    gaplessPlayback: true,
                                  ),
                                );
                              }
                              return const Icon(
                                AppIcons.window,
                                size: 14,
                                color: Colors.white70,
                              );
                            }(),
                            const SizedBox(width: 6),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 160),
                              child: Text(
                                activeWin.appName.isNotEmpty ? activeWin.appName : activeWin.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: t.caption.copyWith(color: Colors.white),
                              ),
                            ),
                            if (_remoteWindows.stats[activeWin.slot]?.frameLatencyMs case final lat?) ...[
                              const SizedBox(width: 6),
                              Text(
                                '${lat.round()} ms',
                                style: t.mono.copyWith(color: Colors.white70, fontSize: 11),
                              ),
                            ],
                            const SizedBox(width: 8),
                            GestureDetector(
                              onTap: () => _remoteWindows.returnToFullscreen(),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                  child: Text(
                                    s.returnToFullscreen,
                                    style: t.caption.copyWith(color: Colors.white),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              if (_remoteWindows.activeMobileStream case final activeWin?)
                if (!_inPip && (activeWin.isSecureDesktop || activeWin.minimized))
                  Positioned.fill(
                    child: ColoredBox(
                      color: const Color(0xCC121318),
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.all(ORSpace.lg),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                activeWin.isSecureDesktop
                                    ? s.windowSecureDesktopNotice
                                    : s.windowMinimizedTapHint,
                                textAlign: TextAlign.center,
                                style: t.body.copyWith(color: Colors.white),
                              ),
                              const SizedBox(height: ORSpace.md),
                              ORButton(
                                label: activeWin.isSecureDesktop
                                    ? s.returnToFullscreenAction
                                    : s.windowOpenAction,
                                onPressed: () {
                                  if (activeWin.isSecureDesktop) {
                                    _remoteWindows.returnToFullscreen();
                                  } else {
                                    _remoteWindows.focusWindow(activeWin.slot, activeWin.epoch);
                                  }
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              if (_m.viewOnly && !_switchingToControl)
                Positioned(
                  top: topOverlay + 44,
                  left: leftOverlay,
                  right: rightOverlay,
                  child: Center(
                    child: _Capsule(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            AppIcons.visibility,
                            size: 14,
                            color: Colors.white,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            s.viewOnlyHint,
                            style: t.caption.copyWith(color: Colors.white),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              // Virtual keys from the current layout, or the layout editor.
              if (_vkEditing)
                ..._vkEditorLayer(context, keysArea)
              else if (_sessionReady || _recoveringPicture) ...[
                ..._vkControls(
                  context,
                  keysArea,
                  controls: controls,
                  toolbarVisible: toolbarVisible,
                  moveCursor: moveCursor,
                ),
                if (controls && _vkEditor == null)
                  ..._vkPill(context, keysArea),
                if (_vkEditor != null) ..._vkEditorLayer(context, keysArea),
              ],
              // Keep the editor mounted when the shortcut row appears above it.
              Positioned(
                key: const ValueKey('phone-session-keyboard-input'),
                left: 0,
                bottom: 0,
                width: 1,
                height: 1,
                child: Opacity(
                  opacity: 0,
                  child: TextField(
                    focusNode: _keyboardFocus,
                    controller: _keyboardField,
                    autocorrect: false,
                    // Flutter marks Android fields without suggestions as
                    // visible-password fields, which can switch the system IME.
                    enableSuggestions:
                        defaultTargetPlatform == TargetPlatform.android,
                    enableIMEPersonalizedLearning: false,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) {
                      if (_live && _canControl) _sendKeyTap('Enter');
                      _resetKeyboardSentinel();
                      if (_controlAllowed) _keyboardFocus.requestFocus();
                    },
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
    return Column(
      children: [
        Expanded(child: canvas),
        if (showShortcutKeys)
          Padding(
            padding: EdgeInsets.only(left: leftOverlay, right: rightOverlay),
            child: _ShortcutKeys(
              remoteIsMac: _remoteIsMac,
              activeModifiers: _stickyModifiers,
              onKey: (label, code, isModifier) {
                if (!_live) {
                  _showHint(label);
                } else if (isModifier) {
                  _toggleStickyModifier(code);
                } else {
                  _sendKeyTap(code);
                }
              },
            ),
          ),
      ],
    );
  }

  Widget _remotePicture(Rect screen, {required bool showLocalCursor}) {
    final picture = _held?.viewer ?? _viewer;
    final hdr = _held?.hdr ?? _showHDR;
    final snapshot = _phase == RemotePhase.switching ? _backgroundFrame : null;
    final mobileWindowTex = _remoteWindows.activeMobileTextureId;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        // Remote video texture (or wallpaper placeholder while connecting / in demo).
        Positioned.fromRect(
          rect: screen,
          child: IgnorePointer(
            child:
                _live &&
                    !_connectionCovered &&
                    (mobileWindowTex != null ||
                        snapshot != null ||
                        (picture != null &&
                            (_held != null || _videoSize != null)))
                ? Stack(
                    fit: StackFit.expand,
                    children: [
                      if (mobileWindowTex != null)
                        Texture(
                          textureId: mobileWindowTex,
                          filterQuality: FilterQuality.medium,
                        )
                      else if (snapshot != null)
                        RawImage(image: snapshot, fit: BoxFit.fill)
                      else if ((_held == null ? _multiScreen.merged : _held!.screens) case final layout?)
                        MultiScreenPicture(layout: layout, mainTexture: picture!.textureId)
                      else if (hdr && defaultTargetPlatform == TargetPlatform.iOS)
                        UiKitView(
                          key: ValueKey(picture!.id),
                          viewType: 'openremote_native/hdr',
                          creationParams: picture.id,
                          creationParamsCodec: const StandardMessageCodec(),
                          hitTestBehavior:
                              PlatformViewHitTestBehavior.transparent,
                        )
                      else if (hdr &&
                          defaultTargetPlatform == TargetPlatform.android)
                        PlatformViewLink(
                          key: ValueKey(picture!.id),
                          viewType: 'openremote_native/hdr',
                          surfaceFactory: (context, controller) =>
                              AndroidViewSurface(
                                controller: controller as AndroidViewController,
                                gestureRecognizers: const {},
                                hitTestBehavior:
                                    PlatformViewHitTestBehavior.transparent,
                              ),
                          onCreatePlatformView: (params) =>
                              PlatformViewsService.initExpensiveAndroidView(
                                  id: params.id,
                                  viewType: params.viewType,
                                  layoutDirection: Directionality.of(context),
                                  creationParams: picture.id,
                                  creationParamsCodec:
                                      const StandardMessageCodec(),
                                )
                                ..addOnPlatformViewCreatedListener(
                                  params.onPlatformViewCreated,
                                )
                                ..create(),
                        )
                      else if (picture != null)
                        Texture(
                          textureId: (_held == null ? _colorTextureId : _held!.colorTexture) ?? picture.textureId,
                          filterQuality: FilterQuality.medium,
                        ),
                      if (_m.privacyScreen)
                        ColoredBox(
                          color: Colors.black.withValues(alpha: 0.12),
                          child: Align(
                            alignment: Alignment.topLeft,
                            child: Padding(
                              padding: const EdgeInsets.all(8),
                              child: Icon(
                                AppIcons.shield,
                                color: Colors.white.withValues(alpha: 0.55),
                                size: 18,
                              ),
                            ),
                          ),
                        ),
                    ],
                  )
                : _RemoteDesktop(
                    seed: widget.seed,
                    wallpaper: widget.wallpaper,
                    privacy: _m.privacyScreen,
                    showFakeWindow: !_live,
                  ),
          ),
        ),
        if (showLocalCursor)
          Positioned.fromRect(
            rect: screen,
            child: IgnorePointer(
              child: ClipRect(
                child: ValueListenableBuilder(
                  valueListenable: _m._cursorPosition,
                  builder: (context, position, _) {
                    // Keep the cursor drawable inside the clipped preview.
                    final point = Offset(
                      math.min(
                        position.dx * screen.width,
                        math.max(0.0, screen.width - 1),
                      ),
                      math.min(
                        position.dy * screen.height,
                        math.max(0.0, screen.height - 1),
                      ),
                    );
                    return Stack(
                      children: [
                        _m._cursorShape?.drawAt(screen.size, point) ??
                            Positioned(
                              left: point.dx,
                              top: point.dy,
                              child: const ORRemoteCursor(
                                key: ValueKey('local-cursor-overlay'),
                                size: 20,
                              ),
                            ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
      ],
    );
  }
}
