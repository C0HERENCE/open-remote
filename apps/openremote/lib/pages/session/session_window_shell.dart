// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart'
    show Uint8List, ValueListenable, defaultTargetPlatform, kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../../strings.dart';
import 'control_center.dart';
import 'desktop_layout.dart';
import 'floating_ball.dart';
import 'network_overlay.dart';
import 'reconnect.dart';
import 'remote_models.dart';
import 'security_popover.dart';
import 'session_chrome.dart';
import 'session_ipc_protocol.dart';
import 'session_ipc_transport.dart';
import 'session_multiscreen.dart';
import 'session_security.dart';
import 'session_toolbar.dart';
import 'session_unlock.dart';

typedef SessionVideoBuilder = Widget? Function(
  BuildContext context,
  SessionSharedState shared,
  WindowViewportState viewport,
  bool showTitleBar,
);

typedef SessionDisplayMenuBuilder = List<ORMenuEntry>? Function(
  BuildContext context,
  S s,
  SessionSharedState shared,
  WindowViewportState viewport,
  VoidCallback closeMenu,
);

/// Unified session window shell (design doc §2 & §3).
///
/// Rendered identically by the main session window (`ViewportKind.main`),
/// split multi-screen child windows (`ViewportKind.display`), and single-window
/// remote app child windows (`ViewportKind.appWindow`).
class SessionWindowShell extends StatefulWidget {
  const SessionWindowShell({
    super.key,
    required this.client,
    this.videoBuilder,
    this.wallpaper,
    this.seed = 0,
    this.leadingInset = 0,
    this.trailing,
    this.initialMenuOpen = false,
    this.controlsReadyOverride,
    this.videoOpaqueReady = true,
    this.connectionCover,
    this.connectionStatusLabel,
    this.extraOverlays = const [],
    this.securityOverride,
    this.unlockOverride,
    this.displayMenuBuilder,
    this.screenPixels,
    this.onExit,
    this.onToggleFullScreen,
    this.onMenuOpenChanged,
    this.onMenuMountedChanged,
    this.onPictureFocusRequested,
    this.fullScreenListenable,
    this.hdrFloatingBallKey,
    this.hdrMicrophoneButtonKey,
    this.hdrNetworkOverlayKey,
    this.menuOpenOverride,
  });

  final SessionViewClient client;
  final SessionVideoBuilder? videoBuilder;
  final Uint8List? wallpaper;
  final int seed;
  final double leadingInset;
  final Widget? trailing;
  final bool initialMenuOpen;
  final bool? controlsReadyOverride;
  final bool videoOpaqueReady;
  final Widget? connectionCover;
  final String? connectionStatusLabel;
  final List<Widget> extraOverlays;

  /// Optional live [SessionSecurity] / [SessionUnlock] supplied directly by the
  /// main window coordinator. Child windows omit these and use a synchronized
  /// proxy backed by [SessionSharedState.security] and [SessionCommand].
  final SessionSecurity? securityOverride;
  final SessionUnlock? unlockOverride;
  final SessionDisplayMenuBuilder? displayMenuBuilder;
  final Size? screenPixels;

  final VoidCallback? onExit;
  final VoidCallback? onToggleFullScreen;
  final ValueChanged<bool>? onMenuOpenChanged;
  final ValueChanged<bool>? onMenuMountedChanged;
  final VoidCallback? onPictureFocusRequested;
  final ValueListenable<bool>? fullScreenListenable;

  final GlobalKey? hdrFloatingBallKey;
  final GlobalKey? hdrMicrophoneButtonKey;
  final GlobalKey? hdrNetworkOverlayKey;

  /// Optional imperative menu-close trigger managed by parent (e.g. coordinator).
  final ValueListenable<int>? menuOpenOverride;

  @override
  State<SessionWindowShell> createState() => SessionWindowShellState();
}

class SessionWindowShellState extends State<SessionWindowShell> {
  late bool _menuOpen = widget.initialMenuOpen;
  late bool _menuMounted = widget.initialMenuOpen;
  Offset? _ball;
  final _selectedDisplayTab = GlobalKey();
  String? _scrolledDisplay;

  late final ValueNotifier<RemoteStats> _viewportStatsNotifier = ValueNotifier(
    widget.client.viewport.value.stats,
  );
  late final SessionSecurity _proxySecurity = SessionSecurity()
    ..send = _sendProxySecurity;

  ValueListenable<bool> get _fullScreen =>
      widget.fullScreenListenable ?? OpenRemoteNative.fullScreen;

  bool get menuOpen => _menuOpen;
  bool get menuMounted => _menuMounted;

  void closeMenu({bool restoreFocus = true}) {
    if (!_menuOpen) return;
    setState(() => _menuOpen = false);
    widget.onMenuOpenChanged?.call(false);
    if (restoreFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_menuOpen) widget.onPictureFocusRequested?.call();
      });
    }
  }

  void setMenuOpen(bool open) {
    if (_menuOpen == open) return;
    setState(() {
      _menuOpen = open;
      if (open && _fullScreen.value) _scrolledDisplay = null;
    });
    widget.onMenuOpenChanged?.call(open);
    if (open) {
      unawaited(widget.client.dispatch(SessionCommand.refreshMenuContext()));
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_menuOpen) widget.onPictureFocusRequested?.call();
      });
    }
  }

  void _sendProxySecurity(SessionSecurity sec, {int? volume}) {
    unawaited(
      widget.client.dispatch(
        SessionCommand.updateSecurity(
          privacy: sec.privacy,
          muted: sec.muted,
          autoLock: sec.autoLock,
          restoreSound: sec.restoreSound,
          volume: volume,
        ),
      ),
    );
  }

  void _syncProxySecurity() {
    if (widget.securityOverride != null) return;
    final snap = widget.client.shared.value.security;
    final wire = snap.toWireState();
    _proxySecurity.apply(wire);
    if (snap.supports == null) _proxySecurity.supports = null;
  }

  void _onViewportChanged() {
    final next = widget.client.viewport.value.stats;
    if (_viewportStatsNotifier.value != next) {
      _viewportStatsNotifier.value = next;
    }
  }

  void _onSharedChanged() {
    _syncProxySecurity();
  }

  void _onFullScreenChanged() {
    if (!mounted) return;
    setState(() {
      _menuOpen = false;
      _scrolledDisplay = null;
    });
    widget.onMenuOpenChanged?.call(false);
  }

  void _onMenuCloseSignal() {
    if (mounted) closeMenu();
  }

  void _toggleFullScreen() {
    closeMenu(restoreFocus: false);
    if (widget.onToggleFullScreen != null) {
      widget.onToggleFullScreen!();
    } else {
      unawaited(OpenRemoteNative.toggleFullScreen());
    }
  }

  @override
  void initState() {
    super.initState();
    _syncProxySecurity();
    widget.client.shared.addListener(_onSharedChanged);
    widget.client.viewport.addListener(_onViewportChanged);
    _fullScreen.addListener(_onFullScreenChanged);
    widget.menuOpenOverride?.addListener(_onMenuCloseSignal);
  }

  @override
  void didUpdateWidget(covariant SessionWindowShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.client != widget.client) {
      oldWidget.client.shared.removeListener(_onSharedChanged);
      oldWidget.client.viewport.removeListener(_onViewportChanged);
      widget.client.shared.addListener(_onSharedChanged);
      widget.client.viewport.addListener(_onViewportChanged);
      _syncProxySecurity();
      _onViewportChanged();
    }
    if (oldWidget.fullScreenListenable != widget.fullScreenListenable) {
      (oldWidget.fullScreenListenable ?? OpenRemoteNative.fullScreen)
          .removeListener(_onFullScreenChanged);
      _fullScreen.addListener(_onFullScreenChanged);
    }
    if (oldWidget.menuOpenOverride != widget.menuOpenOverride) {
      oldWidget.menuOpenOverride?.removeListener(_onMenuCloseSignal);
      widget.menuOpenOverride?.addListener(_onMenuCloseSignal);
    }
  }

  @override
  void dispose() {
    widget.client.shared.removeListener(_onSharedChanged);
    widget.client.viewport.removeListener(_onViewportChanged);
    _fullScreen.removeListener(_onFullScreenChanged);
    widget.menuOpenOverride?.removeListener(_onMenuCloseSignal);
    _viewportStatsNotifier.dispose();
    _proxySecurity.dispose();
    super.dispose();
  }

  SessionSecurity get _effectiveSecurity =>
      widget.securityOverride ?? _proxySecurity;

  String? _microphoneUnavailable(S s, SessionSharedState shared) {
    if (shared.canToggleMic) return null;
    if (shared.remotePlatform == 'linux') return s.micLinuxUnsupported;
    return shared.viewOnly ? s.micControlOnly : s.micUnsupported;
  }

  Widget _microphoneButton(S s, SessionSharedState shared) => Tooltip(
    message:
        _microphoneUnavailable(s, shared) ??
        (shared.micStarting
            ? s.cancelMic
            : shared.micEnabled
            ? s.closeMic
            : s.openMic),
    child: SessionBarChip(
      onTap: shared.canToggleMic
          ? () {
              closeMenu(restoreFocus: false);
              unawaited(widget.client.dispatch(SessionCommand.toggleMicrophone()));
            }
          : null,
      child: Icon(
        shared.micEnabled ? AppIcons.mic : AppIcons.micOff,
        size: 18,
        color: shared.micEnabled
            ? context.or.colors.online
            : context.or.colors.textSecondary,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.client.shared,
        widget.client.viewport,
        _fullScreen,
        _effectiveSecurity,
      ]),
      builder: (context, _) => _buildShell(
        context,
        widget.client.shared.value,
        widget.client.viewport.value,
        _fullScreen.value,
      ),
    );
  }

  Widget _buildShell(
    BuildContext context,
    SessionSharedState shared,
    WindowViewportState viewport,
    bool full,
  ) {
    final s = S.of(context);
    final c = context.or.colors;
    final t = context.or.text;
    final cover = widget.connectionCover;
    final controlsReady =
        widget.controlsReadyOverride ??
        (!shared.isLive || (shared.controlsReady && cover == null));
    final nativeBackdrop = context.or.platform.nativeBackdrop;
    final opaqueVideo =
        !nativeBackdrop && !kIsWeb && shared.isLive && widget.videoOpaqueReady;
    final showTitleBar = !full || (cover != null && cover is! ReconnectOverlay);
    final video = widget.videoBuilder?.call(context, shared, viewport, showTitleBar);

    return ColoredBox(
      color: nativeBackdrop ? Colors.transparent : Colors.black,
      child: Stack(
        children: [
          Positioned.fill(
            top: showTitleBar && nativeBackdrop ? 46 : 0,
            child: GestureDetector(
              onTap: () => closeMenu(),
              child: shared.isLive
                  ? const ColoredBox(color: Colors.black)
                  : ORWallpaper(
                      seed: widget.seed,
                      image: widget.wallpaper == null
                          ? null
                          : MemoryImage(widget.wallpaper!),
                    ),
            ),
          ),
          if (video != null)
            Positioned.fill(
              top: showTitleBar ? 46 : 0,
              child: ColoredBox(color: Colors.black, child: video),
            ),
          if (showTitleBar)
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: SessionToolbar(
                height: 46,
                opaqueVideo: opaqueVideo,
                leading: widget.leadingInset,
                trailing: widget.trailing,
                device: shared.viewOnly
                    ? '${shared.deviceName} · ${s.viewMode}'
                    : shared.deviceName,
                controlsReady: controlsReady,
                security: _effectiveSecurity,
                warning: () => _effectiveSecurity.needsAttention,
                onSecurity: (anchor) => showOUPopover<void>(
                  anchor,
                  alignRight: false,
                  builder: (_) => SessionSecurityPopover(
                    state: _effectiveSecurity,
                    unlock: widget.unlockOverride,
                    onUnlock: shared.viewOnly
                        ? null
                        : widget.unlockOverride != null
                        ? () => widget.unlockOverride!.show(context)
                        : shared.security.unlockApplicable
                        ? () => unawaited(
                            widget.client.dispatch(
                              SessionCommand.openUnlockDialog(),
                            ),
                          )
                        : null,
                  ),
                ),
                tabs: (compact) => !controlsReady
                    ? Row(
                        children: [
                          Flexible(
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: SessionTab(
                                icon: AppIcons.desktop,
                                label: s.sessionDisplays,
                                selected: true,
                                muted: true,
                              ),
                            ),
                          ),
                          if (!compact && cover is! ReconnectOverlay) ...[
                            const SizedBox(width: ORSpace.sm),
                            Text(
                              widget.connectionStatusLabel ??
                                  (shared.phase == RemotePhase.failed ||
                                          shared.phase == RemotePhase.ended
                                      ? s.disconnectedStatus
                                      : s.connectingStatus),
                              style: t.label.copyWith(color: c.textSecondary),
                            ),
                          ],
                        ],
                      )
                    : _buildTabs(context, s, shared, viewport),
                signal: !controlsReady
                    ? null
                    : (compact) => ValueListenableBuilder(
                          valueListenable: _viewportStatsNotifier,
                          builder: (context, stats, _) => Builder(
                            builder: (anchor) => SessionSignal(
                              stats: stats,
                              isLive: shared.isLive,
                              since: shared.since,
                              compact: compact,
                              onTap: () => showSessionNetworkPopover(
                                anchor,
                                isLive: shared.isLive,
                                stats: _viewportStatsNotifier,
                              ),
                            ),
                          ),
                        ),
                microphone: controlsReady
                    ? _microphoneButton(s, shared)
                    : null,
                menuOpen: _menuOpen,
                onCenter: controlsReady ? () => setMenuOpen(!_menuOpen) : null,
              ),
            ),
          if (controlsReady)
            Positioned.fill(
              child: LayoutBuilder(
                builder: (context, box) =>
                    _overlays(context, s, shared, viewport, box.biggest, full),
              ),
            ),
          if (controlsReady && full && (shared.micEnabled || shared.micStarting))
            Positioned(
              top: ORSpace.lg,
              right: ORSpace.md,
              child: ORGlass(
                key: widget.hdrMicrophoneButtonKey,
                child: _microphoneButton(s, shared),
              ),
            ),
          if (controlsReady && shared.showNetworkOverlay)
            Positioned(
              right: ORSpace.md,
              bottom: ORSpace.md,
              child: shared.isLive
                  ? ValueListenableBuilder(
                      key: widget.hdrNetworkOverlayKey,
                      valueListenable: _viewportStatsNotifier,
                      builder: (context, st, _) => SessionNetworkOverlay(
                        stats: st,
                        showAutoQuality: true,
                      ),
                    )
                  : SessionNetworkOverlay(
                      key: widget.hdrNetworkOverlayKey,
                      stats: sessionNetworkPreviewStats.copyWith(since: shared.since),
                      showAutoQuality: true,
                    ),
            ),
          if (cover != null || shared.isLive)
            Positioned.fill(
              // Siblings above come and go while connecting.
              key: const ValueKey('session-connection-cover'),
              top: showTitleBar ? 46 : 0,
              child: cover is ReconnectOverlay
                  ? cover
                  : AnimatedSwitcher(
                      duration: ORMotion.slow,
                      layoutBuilder: (current, previous) => Stack(
                        fit: StackFit.expand,
                        children: [...previous, ?current],
                      ),
                      child: cover ?? const SizedBox.shrink(),
                    ),
            ),
          ...widget.extraOverlays,
        ],
      ),
    );
  }

  Widget _detachableTab(
    BuildContext context,
    SessionSharedState shared,
    SessionDisplayItem display,
    Widget tab,
  ) {
    if (!shared.multiScreenAvailable ||
        shared.displaysBusy ||
        shared.multiScreenChanging ||
        shared.multiScreenOutsideIds.length >= shared.displays.length - 1) {
      return tab;
    }
    final bounds = Offset.zero & MediaQuery.sizeOf(context);
    return Builder(
      builder: (anchor) => GestureDetector(
        onSecondaryTapUp: (_) async {
          final open = await showOUPopover<bool>(
            anchor,
            alignRight: false,
            builder: (ctx) => ORMenuPanel(
              width: 196,
              entries: [
                ORMenuItem(
                  icon: AppIcons.openInNew,
                  label: S.of(ctx).openDisplayWindow,
                  onTap: () => Navigator.pop(ctx, true),
                ),
              ],
            ),
          );
          if (mounted && open == true) {
            unawaited(widget.client.dispatch(SessionCommand.detachDisplay(display.id)));
          }
        },
        child: Draggable<String>(
          data: display.id,
          dragAnchorStrategy: pointerDragAnchorStrategy,
          feedback: ORGlass.popover(
            padding: const EdgeInsets.symmetric(
              horizontal: ORSpace.md,
              vertical: ORSpace.sm,
            ),
            child: DefaultTextStyle(
              style: context.or.text.label.copyWith(
                color: context.or.colors.textPrimary,
              ),
              child: Text(display.label),
            ),
          ),
          onDragEnd: (e) {
            if (mounted && DesktopLayout.shouldDetach(bounds, e.offset)) {
              unawaited(
                widget.client.dispatch(SessionCommand.detachDisplay(display.id)),
              );
            }
          },
          child: tab,
        ),
      ),
    );
  }

  Widget _buildMultiScreenMenuButton(
    BuildContext context,
    S s,
    SessionSharedState shared,
  ) {
    final c = context.or.colors;
    return Builder(
      builder: (anchor) => Tooltip(
        message: s.multiScreen,
        child: SessionBarChip(
          onTap: shared.displaysBusy
              ? null
              : () => showOUPopover<void>(
                    anchor,
                    alignRight: false,
                    builder: (ctx) => ORMenuPanel(
                      width: 210,
                      entries: [
                        ORMenuHeader(s.multiScreen),
                        ORMenuItem(
                          label: s.switchDesktopTabs,
                          checked:
                              shared.multiScreenMode == MultiScreenMode.single,
                          onTap: () {
                            Navigator.pop(ctx);
                            unawaited(
                              widget.client.dispatch(
                                SessionCommand.setMultiScreenMode(
                                  MultiScreenMode.single,
                                ),
                              ),
                            );
                          },
                        ),
                        ORMenuItem(
                          label: s.combineDesktop,
                          checked:
                              shared.multiScreenMode == MultiScreenMode.merged,
                          onTap: () {
                            Navigator.pop(ctx);
                            unawaited(
                              widget.client.dispatch(
                                SessionCommand.setMultiScreenMode(
                                  MultiScreenMode.merged,
                                ),
                              ),
                            );
                          },
                        ),
                        ORMenuItem(
                          label: s.splitScreens,
                          checked:
                              shared.multiScreenMode == MultiScreenMode.split,
                          onTap: () {
                            Navigator.pop(ctx);
                            unawaited(
                              widget.client.dispatch(
                                SessionCommand.setMultiScreenMode(
                                  MultiScreenMode.split,
                                ),
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
          child: Icon(
            shared.isSplit ? AppIcons.viewQuilt : AppIcons.gridView,
            size: 17,
            color: shared.displaysBusy ? c.textTertiary : c.textSecondary,
          ),
        ),
      ),
    );
  }

  Widget _buildTabs(
    BuildContext context,
    S s,
    SessionSharedState shared,
    WindowViewportState viewport,
  ) {
    final c = context.or.colors;
    if (viewport.kind == ViewportKind.appWindow) {
      final iconBytes = viewport.iconBytes;
      final label = viewport.title.isNotEmpty
          ? viewport.title
          : (viewport.appName.isNotEmpty ? viewport.appName : s.openSingleWindow);
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: SessionTabStrip(
              child: Row(
                children: [
                  SessionTab(
                    leading: iconBytes != null && iconBytes.isNotEmpty
                        ? ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: Image.memory(
                              iconBytes,
                              width: 16,
                              height: 16,
                              fit: BoxFit.contain,
                              gaplessPlayback: true,
                            ),
                          )
                        : null,
                    icon: (iconBytes == null || iconBytes.isEmpty)
                        ? AppIcons.window
                        : null,
                    label: label,
                    selected: true,
                    maxLabelWidth: 220,
                  ),
                ],
              ),
            ),
          ),
          Tooltip(
            message: s.returnToFullscreenAction,
            child: SessionBarChip(
              onTap: () => unawaited(
                widget.client.dispatch(
                  SessionCommand.returnWindowToFullscreen(viewport.slot),
                ),
              ),
              child: Icon(AppIcons.fullscreen, size: 17, color: c.textSecondary),
            ),
          ),
        ],
      );
    }

    if (viewport.kind == ViewportKind.display) {
      final disp = shared.displays
          .where((d) => d.id == viewport.displayId)
          .firstOrNull;
      final label = disp?.label ??
          (viewport.title.isNotEmpty ? viewport.title : '屏幕 ${viewport.slot + 1}');
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: SessionTabStrip(
              child: Row(
                children: [
                  SessionTab(
                    icon: disp?.virtual == true
                        ? AppIcons.addToQueue
                        : AppIcons.desktop,
                    label: label,
                    selected: true,
                    trailing: viewport.displayId != null
                        ? Tooltip(
                            message: s.switchDesktopTabs,
                            child: SessionBarChip(
                              onTap: () => unawaited(
                                widget.client.detach(reason: 'docked_to_main'),
                              ),
                              child: Icon(
                                AppIcons.close,
                                size: 14,
                                color: c.textSecondary,
                              ),
                            ),
                          )
                        : null,
                  ),
                ],
              ),
            ),
          ),
          if (shared.multiScreenAvailable)
            _buildMultiScreenMenuButton(context, s, shared),
          if (shared.displaysCapacity > 0 && !shared.viewOnly)
            Tooltip(
              message: s.addVirtualDisplay,
              child: SessionBarChip(
                onTap: shared.displaysCanAdd
                    ? () => unawaited(
                        widget.client.dispatch(SessionCommand.addVirtualDisplay()),
                      )
                    : null,
                child: Icon(
                  AppIcons.add,
                  size: 18,
                  color: shared.displaysCanAdd ? c.textSecondary : c.textTertiary,
                ),
              ),
            ),
          if (shared.displaysShowProgress || shared.multiScreenPending)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: ORSpace.xs),
              child: SizedBox.square(
                dimension: 12,
                child: ORLoading(strokeWidth: 1.5),
              ),
            ),
        ],
      );
    }

    // Main window tabs.
    final selected = shared.multiScreenSelectedMainId ?? shared.activeDisplayId;
    if (selected != _scrolledDisplay) {
      _scrolledDisplay = selected;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_selectedDisplayTab.currentContext case final tab?) {
          unawaited(
            Scrollable.ensureVisible(
              tab,
              duration: ORMotion.fast,
              alignment: 0.5,
            ),
          );
        }
      });
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: SessionTabStrip(
            child: Row(
              children: [
                if (!shared.displaysReady)
                  SessionTab(
                    icon: AppIcons.desktop,
                    label: s.display1,
                    selected: true,
                  ),
                for (final display in shared.displays)
                  if (!shared.isSplit ||
                      !shared.multiScreenOutsideIds.contains(display.id))
                    _detachableTab(
                      context,
                      shared,
                      display,
                      SessionTab(
                        key: display.id == selected
                            ? _selectedDisplayTab
                            : ValueKey(display.id),
                        icon: display.virtual
                            ? AppIcons.addToQueue
                            : AppIcons.desktop,
                        label: display.label,
                        selected: display.id == selected,
                        onTap: shared.displaysBusy
                            ? null
                            : () => unawaited(
                                widget.client.dispatch(
                                  SessionCommand.selectDisplay(display.id),
                                ),
                              ),
                        trailing: display.virtual &&
                                !shared.viewOnly &&
                                display.canRemove
                            ? Tooltip(
                                message: s.closeVirtualDisplay,
                                child: SessionBarChip(
                                  onTap: shared.displaysBusy
                                      ? null
                                      : () => unawaited(
                                          widget.client.dispatch(
                                            SessionCommand.removeDisplay(
                                              display.id,
                                            ),
                                          ),
                                        ),
                                  child: Icon(
                                    AppIcons.close,
                                    size: 14,
                                    color: shared.displaysBusy
                                        ? c.textTertiary
                                        : c.textSecondary,
                                  ),
                                ),
                              )
                            : null,
                      ),
                    ),
              ],
            ),
          ),
        ),
        if (shared.multiScreenAvailable)
          _buildMultiScreenMenuButton(context, s, shared),
        if ((shared.displaysCapacity > 0 && !shared.viewOnly) || !shared.isLive)
          Tooltip(
            message: s.addVirtualDisplay,
            child: SessionBarChip(
              onTap: shared.displaysCanAdd
                  ? () => unawaited(
                      widget.client.dispatch(SessionCommand.addVirtualDisplay()),
                    )
                  : null,
              child: Icon(
                AppIcons.add,
                size: 18,
                color: shared.displaysCanAdd ? c.textSecondary : c.textTertiary,
              ),
            ),
          ),
        if (shared.displaysShowProgress || shared.multiScreenPending)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: ORSpace.xs),
            child: SizedBox.square(
              dimension: 12,
              child: ORLoading(strokeWidth: 1.5),
            ),
          ),
      ],
    );
  }

  List<ORMenuEntry>? _buildFallbackDisplayEntries(
    S s,
    SessionSharedState shared,
  ) {
    if (!shared.isLive) return null;
    final current = shared.displays
        .where((d) => d.id == shared.activeDisplayId)
        .firstOrNull;
    return [
      ORMenuItem(
        label: s.currentDisplay,
        shortcut: current?.label ?? s.display1,
        enabled: !shared.displaysBusy && shared.displays.isNotEmpty,
        children: [
          for (final d in shared.displays)
            ORMenuItem(
              label: d.label,
              checked: d.id == shared.activeDisplayId,
              onTap: () {
                closeMenu();
                unawaited(widget.client.dispatch(SessionCommand.selectDisplay(d.id)));
              },
            ),
        ],
      ),
      if (shared.multiScreenAvailable)
        ORMenuItem(
          label: s.multiScreen,
          enabled: !shared.displaysBusy,
          children: [
            ORMenuItem(
              label: s.switchDesktopTabs,
              checked: shared.multiScreenMode == MultiScreenMode.single,
              onTap: () {
                closeMenu();
                unawaited(
                  widget.client.dispatch(
                    SessionCommand.setMultiScreenMode(MultiScreenMode.single),
                  ),
                );
              },
            ),
            ORMenuItem(
              label: s.combineDesktop,
              checked: shared.multiScreenMode == MultiScreenMode.merged,
              onTap: () {
                closeMenu();
                unawaited(
                  widget.client.dispatch(
                    SessionCommand.setMultiScreenMode(MultiScreenMode.merged),
                  ),
                );
              },
            ),
            ORMenuItem(
              label: s.splitScreens,
              checked: shared.multiScreenMode == MultiScreenMode.split,
              onTap: () {
                closeMenu();
                unawaited(
                  widget.client.dispatch(
                    SessionCommand.setMultiScreenMode(MultiScreenMode.split),
                  ),
                );
              },
            ),
          ],
        ),
      if (shared.displays.length > 1)
        ORMenuItem(
          label: s.nextScreen,
          icon: Icons.switch_video_outlined,
          shortcut: shared.nextDisplayShortcut,
          enabled: !shared.displaysBusy,
          onTap: () {
            closeMenu();
            unawaited(widget.client.dispatch(SessionCommand.nextDisplay()));
          },
        ),
      if (shared.displaysCanAdd && !shared.viewOnly)
        ORMenuItem(
          label: s.addVirtualDisplay,
          icon: Icons.add_to_queue_outlined,
          onTap: () {
            closeMenu();
            unawaited(widget.client.dispatch(SessionCommand.addVirtualDisplay()));
          },
        ),
    ];
  }

  List<ORMenuEntry> buildControlCenterEntries(
    BuildContext context,
    S s,
    SessionSharedState shared,
    WindowViewportState viewport,
    bool full,
  ) {
    final displayEntries = widget.displayMenuBuilder != null
        ? widget.displayMenuBuilder!(
            context,
            s,
            shared,
            viewport,
            () => closeMenu(restoreFocus: false),
          )
        : _buildFallbackDisplayEntries(s, shared);
    final isChild = viewport.kind != ViewportKind.main;
    final exitAction =
        widget.onExit ??
        () {
          closeMenu(restoreFocus: false);
          if (isChild) {
            unawaited(widget.client.detach(reason: 'user_close'));
          } else {
            unawaited(widget.client.dispatch(SessionCommand.disconnect()));
          }
        };

    return controlCenterEntries(
      s,
      onExit: exitAction,
      onFiles: !shared.canOpenFiles
          ? null
          : () {
              closeMenu(restoreFocus: false);
              unawaited(widget.client.dispatch(SessionCommand.openFiles()));
            },
      localCursor: shared.localCursor,
      onCursor: !shared.isLive || shared.viewOnly
          ? null
          : (local) {
              closeMenu();
              unawaited(widget.client.dispatch(SessionCommand.setLocalCursor(local)));
            },
      viewOnly: shared.viewOnly,
      onViewMode: !shared.isLive
          ? null
          : () {
              closeMenu(restoreFocus: false);
              unawaited(
                widget.client.dispatch(
                  SessionCommand.setViewMode(!shared.viewOnly),
                ),
              );
            },
      fullScreen: full,
      onFullScreen: viewport.canFullScreen ? _toggleFullScreen : null,
      showNetwork: shared.showNetworkOverlay,
      onNetwork: () {
        closeMenu();
        unawaited(
          widget.client.dispatch(
            SessionCommand.toggleNetworkOverlay(!shared.showNetworkOverlay),
          ),
        );
      },
      security: !shared.isLive ? null : _effectiveSecurity,
      unlockLabel: shared.security.unlockLabel,
      onUnlock: shared.security.unlockApplicable
          ? () {
              if (widget.unlockOverride != null) {
                widget.unlockOverride!.show(context);
              } else {
                unawaited(
                  widget.client.dispatch(SessionCommand.openUnlockDialog()),
                );
              }
            }
          : null,
      unlockVerificationLabel: shared.security.unlockVerificationLabel,
      displayEntries: displayEntries,
      playSound: shared.playSound,
      volume: shared.previewVolume,
      onVolumeChanged: (v) => unawaited(
        widget.client.dispatch(SessionCommand.setVolume(v.round(), commit: false)),
      ),
      onVolumeChangeEnd: (v) => unawaited(
        widget.client.dispatch(SessionCommand.setVolume(v.round(), commit: true)),
      ),
      onToggleMute: () =>
          unawaited(widget.client.dispatch(SessionCommand.toggleSoundMute())),
      microphoneEnabled: shared.micEnabled,
      microphoneStarting: shared.micStarting,
      microphoneUnavailable: shared.micInstalling
          ? s.micInstallOnHost(
              windows: shared.remotePlatform == 'windows',
              linux: shared.remotePlatform == 'linux',
            )
          : _microphoneUnavailable(s, shared),
      onMicrophone: shared.canToggleMic
          ? () {
              closeMenu(restoreFocus: false);
              unawaited(widget.client.dispatch(SessionCommand.toggleMicrophone()));
            }
          : null,
      microphoneInput: shared.micInputUid == null
          ? s.micDefaultInput
          : shared.micInputs
              .where((input) => input.uid == shared.micInputUid)
              .firstOrNull
              ?.name,
      microphoneInputs: shared.canToggleMic && !shared.micInstalling
          ? [
              ORMenuItem(
                label: s.micDefaultInput,
                checked: shared.micInputUid == null,
                onTap: () {
                  closeMenu();
                  unawaited(
                    widget.client.dispatch(SessionCommand.selectMicInput(null)),
                  );
                },
              ),
              for (final device in shared.micInputs)
                ORMenuItem(
                  label: device.name,
                  checked: device.uid == shared.micInputUid,
                  onTap: () {
                    closeMenu();
                    unawaited(
                      widget.client.dispatch(
                        SessionCommand.selectMicInput(device.uid),
                      ),
                    );
                  },
                ),
            ]
          : const [],
      sendShortcuts: shared.sendShortcuts,
      onSendShortcuts: !shared.isLive
          ? null
          : () {
              closeMenu();
              unawaited(
                widget.client.dispatch(SessionCommand.toggleSendShortcuts()),
              );
            },
      onConfigShortcuts: () {
        closeMenu(restoreFocus: false);
        unawaited(
          widget.client.dispatch(SessionCommand.openShortcutSettings()),
        );
      },
      remoteWindows:
          !shared.isLive || shared.remotePlatform == 'windows',
      sasReady:
          !shared.isLive || shared.security.can('sas'),
      onSendSas: !shared.isLive
          ? null
          : () {
              closeMenu();
              unawaited(widget.client.dispatch(SessionCommand.sendSas()));
            },
      onOpenSingleWindow: !shared.isLive || !shared.remoteWindowsAvailable
          ? null
          : () {
              closeMenu(restoreFocus: false);
              unawaited(
                widget.client.dispatch(SessionCommand.openSingleWindowPicker()),
              );
            },
      singleWindowDetail: shared.isLive && !shared.remoteWindowsAvailable
          ? s.windowRemoteUnsupported
          : null,
      singleWindowBadge:
          shared.openWindowCount > 0 ? '${shared.openWindowCount}' : null,
      viewModeShortcut: shared.viewModeShortcut,
      fullScreenShortcut: shared.fullScreenShortcut,
      quality: !shared.isLive
          ? null
          : RemoteQualityMenu(
              stats: shared.sharedStats,
              displayChanging: shared.displaysBusy,
              onCodec: (codec) {
                closeMenu();
                unawaited(
                  widget.client.dispatch(SessionCommand.setVideoCodec(codec)),
                );
              },
              screenPixels: widget.screenPixels ?? shared.sharedStats.native,
              savedResolution: shared.preferredStreamLimit,
              onResolution: (limit) {
                closeMenu();
                unawaited(
                  widget.client.dispatch(SessionCommand.setStreamLimit(limit)),
                );
              },
              onBitrate: (bitrate) {
                closeMenu();
                unawaited(
                  widget.client.dispatch(SessionCommand.setBitrate(bitrate)),
                );
              },
              smooth: defaultTargetPlatform == TargetPlatform.macOS ||
                      defaultTargetPlatform == TargetPlatform.windows
                  ? shared.smooth
                  : null,
              onSmooth: (on) {
                closeMenu();
                unawaited(widget.client.dispatch(SessionCommand.setSmooth(on)));
              },
            ),
    );
  }

  Widget _overlays(
    BuildContext context,
    S s,
    SessionSharedState shared,
    WindowViewportState viewport,
    Size size,
    bool full,
  ) {
    const ballSize = SessionFloatingBall.size;
    final ball = _ball ?? Offset(size.width - ballSize - 120, 0);
    final onRight = !full || ball.dx + ballSize / 2 > size.width / 2;
    final panelWidth =
        (size.width - ORSpace.sm * 2).clamp(0.0, double.infinity).toDouble();
    final ballInset = full
        ? (onRight ? size.width - ball.dx : ball.dx + ballSize)
            .clamp(0.0, panelWidth)
            .toDouble()
        : 0.0;
    Widget menu(double maxHeight) => sessionControlCenter(
      s,
      buildControlCenterEntries(context, s, shared, viewport, full),
      submenuOnLeft: onRight,
      anchorX: onRight ? panelWidth - ballInset : ballInset,
      maxHeight: maxHeight,
      initialOpen: int.tryParse(Uri.base.queryParameters['menu'] ?? ''),
    );
    final alignment = onRight ? Alignment.topRight : Alignment.topLeft;
    final panel = Align(
      alignment: alignment,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment:
            onRight ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          if (full &&
              (shared.displaysReady || viewport.kind != ViewportKind.main)) ...[
            Padding(
              padding: EdgeInsets.only(
                left: onRight ? 0 : ballInset,
                right: onRight ? ballInset : 0,
              ),
              child: Align(
                alignment: alignment,
                heightFactor: 1,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: alignment,
                  child: SizedBox(
                    width: 400,
                    child: ORGlass.popover(
                      padding: const EdgeInsets.all(ORSpace.xs),
                      child: _buildTabs(context, s, shared, viewport),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: ORSpace.xs),
          ],
          Flexible(
            child: LayoutBuilder(
              builder: (context, bounds) => menu(bounds.maxHeight),
            ),
          ),
        ],
      ),
    );
    return Stack(
      children: [
        if (!full)
          Positioned(
            top: 50,
            right: ORSpace.sm,
            left: ORSpace.sm,
            bottom: ORSpace.sm,
            child: OROpticalReveal(
              visible: _menuOpen,
              alignment: alignment,
              onMountedChanged: (shown) {
                if (mounted && _menuMounted != shown) {
                  setState(() => _menuMounted = shown);
                  widget.onMenuMountedChanged?.call(shown);
                }
              },
              child: panel,
            ),
          )
        else ...[
          if (_menuOpen)
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => closeMenu(),
              ),
            ),
          Positioned(
            top: (ball.dy).clamp(
              ORSpace.sm,
              (size.height - 520).clamp(ORSpace.sm, double.infinity),
            ),
            right: ORSpace.sm,
            left: ORSpace.sm,
            bottom: ORSpace.sm,
            child: OROpticalReveal(
              visible: _menuOpen,
              alignment: alignment,
              onMountedChanged: (shown) {
                if (mounted && _menuMounted != shown) {
                  setState(() => _menuMounted = shown);
                  widget.onMenuMountedChanged?.call(shown);
                }
              },
              child: panel,
            ),
          ),
          SessionFloatingBall(
            key: widget.hdrFloatingBallKey,
            area: size,
            position: ball,
            active: _menuOpen,
            label: s.controlCenter,
            onMoved: (p) => setState(() => _ball = p),
            onTap: () => setMenuOpen(!_menuOpen),
          ),
        ],
      ],
    );
  }
}
