// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

class _StatusOverlay extends StatelessWidget {
  const _StatusOverlay({
    super.key,
    required this.deviceName,
    required this.phase,
    required this.error,
    this.detail,
    required this.onRetry,
    required this.onExit,
    this.retryLabel,
    this.diagnosticsLabel,
    this.onCopyDiagnostics,
    this.notice,
    this.reconnecting = false,
  });

  final String deviceName;
  final RemotePhase phase;
  final String? error;
  final String? detail;
  final VoidCallback onRetry;
  final String? retryLabel;
  final VoidCallback onExit;
  final String? diagnosticsLabel;
  final VoidCallback? onCopyDiagnostics;
  final SessionNotice? notice;
  final bool reconnecting;

  @override
  Widget build(BuildContext context) {
    final t = context.or.text;
    final s = S.of(context);
    final update = notice;
    final failed = phase == RemotePhase.failed || phase == RemotePhase.ended;
    final busy = update?.busy ?? !failed;
    final title =
        update?.label ??
        switch (phase) {
          RemotePhase.switching => s.reconnectingSession,
          RemotePhase.connecting =>
            reconnecting ? s.reconnectingSession : s.connectingTo(deviceName),
          RemotePhase.waiting => '等待 $deviceName 同意…',
          RemotePhase.failed => connectionMessage(error ?? '连接失败'),
          RemotePhase.ended => error ?? '远程连接已结束',
          RemotePhase.streaming => '',
        };
    return ColoredBox(
      color: Colors.black.withValues(alpha: 0.62),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: ORSpace.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy && update?.progress == null)
                SessionConnectingCard(label: title)
              else ...[
                if (!busy)
                  Icon(
                    update == null
                        ? AppIcons.error
                        : AppIcons.systemUpdate,
                    size: 36,
                    color: Colors.white.withValues(alpha: 0.85),
                  ),
                if (update?.progress == null) const SizedBox(height: ORSpace.md),
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: t.bodyStrong.copyWith(color: Colors.white),
                ),
              ],
              if (update?.progress case final percent?) ...[
                const SizedBox(height: ORSpace.md),
                SizedBox(
                  width: 164,
                  child: LinearProgressIndicator(
                    value: percent.clamp(0, 100) / 100,
                  ),
                ),
              ],
              if (update != null &&
                  (update.onAction != null || update.onClose != null)) ...[
                const SizedBox(height: ORSpace.lg),
                SessionNoticeActions(notice: update, closeLabel: s.close),
              ],
              if (update == null &&
                  diagnosticsLabel != null &&
                  onCopyDiagnostics != null) ...[
                const SizedBox(height: ORSpace.md),
                _ChipButton(
                  label: diagnosticsLabel!,
                  onTap: onCopyDiagnostics!,
                ),
              ],
              if (update == null && failed) ...[
                const SizedBox(height: ORSpace.lg),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: ORSpace.md,
                  runSpacing: ORSpace.sm,
                  children: [
                    _ChipButton(label: '退出', onTap: onExit),
                    if (detail != null || error != null && connectionMessage(error!) != error)
                      _ChipButton(label: '详情', onTap: () => showConnectionDetail(context, detail ?? error!)),
                    _ChipButton(
                      label: retryLabel ?? '重试',
                      primary: true,
                      onTap: onRetry,
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Wallpaper placeholder (plus fake window in design-review mode).
class _RemoteDesktop extends StatelessWidget {
  const _RemoteDesktop({
    required this.seed,
    this.wallpaper,
    required this.privacy,
    this.showFakeWindow = true,
  });
  final int seed;
  final Uint8List? wallpaper;
  final bool privacy;
  final bool showFakeWindow;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final w = box.maxWidth;
      return Stack(
        fit: StackFit.expand,
        children: [
          ORWallpaper(
            seed: seed,
            image: wallpaper == null ? null : MemoryImage(wallpaper!),
          ),
          if (showFakeWindow)
            Positioned(
              left: w * 0.18,
              top: w * 0.08,
              width: w * 0.58,
              height: w * 0.34,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: const Color(0xFF1E1E20),
                  borderRadius: BorderRadius.circular(w * 0.012),
                  boxShadow: const [
                    BoxShadow(color: Colors.black38, blurRadius: 12),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: EdgeInsets.all(w * 0.012),
                      child: Row(
                        children: [
                          for (final c in const [
                            Color(0xFFFF5F57),
                            Color(0xFFFEBC2E),
                            Color(0xFF28C840),
                          ])
                            Container(
                              width: w * 0.012,
                              height: w * 0.012,
                              margin: EdgeInsets.only(right: w * 0.006),
                              decoration: BoxDecoration(
                                color: c,
                                shape: BoxShape.circle,
                              ),
                            ),
                        ],
                      ),
                    ),
                    for (var i = 0; i < 6; i++)
                      Container(
                        margin: EdgeInsets.fromLTRB(
                          w * 0.02,
                          w * 0.008,
                          w * (0.06 + (i % 3) * 0.08),
                          0,
                        ),
                        height: w * 0.01,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(
                            alpha: i == 0 ? 0.5 : 0.18,
                          ),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          if (privacy)
            ColoredBox(
              color: Colors.black.withValues(alpha: 0.35),
              child: Center(
                child: Icon(
                  AppIcons.shield,
                  color: Colors.white.withValues(alpha: 0.5),
                  size: w * 0.06,
                ),
              ),
            ),
        ],
      );
    },
  );
}

class _Capsule extends StatelessWidget {
  const _Capsule({
    super.key,
    required this.child,
  });
  final Widget child;

  @override
  Widget build(BuildContext context) => ORSessionGlass(
    borderRadius: BorderRadius.circular(ORRadius.pill),
    child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5), child: child),
  );
}

class _ChipButton extends StatelessWidget {
  const _ChipButton({
    required this.label,
    required this.onTap,
    this.primary = false,
  });
  final String label;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final radius = BorderRadius.circular(ORRadius.pill);
    final button = ORPressable(
      onTap: onTap,
      semanticLabel: label,
      builder: (context, st) => Container(
        padding: const EdgeInsets.symmetric(
          horizontal: ORSpace.lg,
          vertical: ORSpace.sm,
        ),
        decoration: BoxDecoration(
          color: primary
              ? c.accent
              : (st.pressed ? c.pressed : Colors.transparent),
          borderRadius: radius,
        ),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: context.or.text.label.copyWith(
            color: Colors.white,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
    return primary
        ? button
        : ORSessionGlass(borderRadius: radius, child: button);
  }
}

/// Modifier and navigation keys shown while the soft keyboard is up.
class _ShortcutKeys extends StatelessWidget {
  static const height = 46.0;

  const _ShortcutKeys({
    required this.onKey,
    required this.remoteIsMac,
    required this.activeModifiers,
  });
  final void Function(String label, String code, bool isModifier) onKey;
  final bool remoteIsMac;
  final Set<String> activeModifiers;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final items = <(String, String, bool)>[
      ('Esc', 'Escape', false),
      ('Tab', 'Tab', false),
      ('Ctrl', 'ControlLeft', true),
      (remoteIsMac ? '⌥' : 'Alt', 'AltLeft', true),
      (remoteIsMac ? '⌘' : 'Win', 'MetaLeft', true),
      ('Shift', 'ShiftLeft', true),
      ('Del', 'Delete', false),
      ('←', 'ArrowLeft', false),
      ('↑', 'ArrowUp', false),
      ('↓', 'ArrowDown', false),
      ('→', 'ArrowRight', false),
    ];
    return ORSessionGlass(
      child: SizedBox(
        height: height,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(
            horizontal: ORSpace.sm,
            vertical: 6,
          ),
          itemCount: items.length,
          separatorBuilder: (_, _) => const SizedBox(width: 6),
          itemBuilder: (context, i) {
            final (label, code, isMod) = items[i];
            final active = isMod && activeModifiers.contains(code);
            return ORPressable(
              onTap: () => onKey(label, code, isMod),
              semanticLabel: label,
              builder: (context, st) => Container(
                constraints: const BoxConstraints(minWidth: 44),
                padding: const EdgeInsets.symmetric(horizontal: ORSpace.md),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: active
                      ? c.accent
                      : Colors.white.withValues(
                          alpha: st.pressed ? 0.25 : 0.12,
                        ),
                  borderRadius: BorderRadius.circular(ORRadius.sm),
                ),
                child: Text(
                  label,
                  style: context.or.text.label.copyWith(color: Colors.white),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _CursorShape {
  const _CursorShape(this.encoded, this.bytes, this.size, this.hotspot);

  final String encoded;
  final Uint8List bytes;
  final Size size;
  final Offset hotspot;

  Positioned drawAt(Size screen, Offset point) {
    final image = Size(size.width * screen.width, size.height * screen.height);
    final scale = (16 / image.longestSide).clamp(1.0, 16.0);
    final width = image.width * scale, height = image.height * scale;
    return Positioned(
      left: point.dx - width * hotspot.dx,
      top: point.dy - height * hotspot.dy,
      width: width,
      height: height,
      child: Image.memory(
        bytes,
        key: const ValueKey('local-cursor-overlay'),
        gaplessPlayback: true,
      ),
    );
  }
}

/// Plays once when first built: fades in while settling from [scale] and
/// [offset] (in logical pixels), after [delay]. Give it a new key to replay.
class _Entrance extends StatelessWidget {
  const _Entrance({
    super.key,
    required this.child,
    this.completed = false,
    this.delay = Duration.zero,
    this.duration = const Duration(milliseconds: 420),
    this.scale = 1,
    this.offset = Offset.zero,
    this.curve = Curves.easeOutCubic,
  });

  final Widget child;
  final bool completed;
  final Duration delay, duration;
  final double scale;
  final Offset offset;
  final Curve curve;

  @override
  Widget build(BuildContext context) {
    final total = delay + duration;
    final start = total.inMicroseconds == 0
        ? 0.0
        : delay.inMicroseconds / total.inMicroseconds;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: total,
      curve: Interval(start, 1, curve: curve),
      child: child,
      builder: (context, progress, child) {
        // An interrupted first entrance must finish immediately, without
        // replacing the subtree that owns the native video surface.
        final t = completed ? 1.0 : progress;
        return Opacity(
          opacity: t.clamp(0.0, 1.0),
          child: Transform.translate(
            offset: offset * (1 - t),
            child: Transform.scale(scale: scale + (1 - scale) * t, child: child),
          ),
        );
      },
    );
  }
}

/// Fades and slides [child] in when first built, and back out when [shown]
/// turns false, then calls [onDismissed].
class _Reveal extends StatefulWidget {
  const _Reveal({
    required this.child,
    this.shown = true,
    this.offset = Offset.zero,
    this.onDismissed,
  });

  final Widget child;
  final bool shown;

  /// Slide distance as a fraction of the child's size.
  final Offset offset;
  final VoidCallback? onDismissed;

  @override
  State<_Reveal> createState() => _RevealState();
}

class _RevealState extends State<_Reveal> with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
    reverseDuration: const Duration(milliseconds: 200),
  );
  late final _curve = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener((status) {
      if (status == AnimationStatus.dismissed && !widget.shown) {
        widget.onDismissed?.call();
      }
    });
    if (widget.shown) _controller.forward();
  }

  @override
  void didUpdateWidget(_Reveal old) {
    super.didUpdateWidget(old);
    if (widget.shown != old.shown) {
      if (widget.shown) {
        _controller.forward();
      } else if (_controller.isDismissed) {
        widget.onDismissed?.call();
      } else {
        _controller.reverse();
      }
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _curve,
    child: SlideTransition(
      position: Tween(begin: widget.offset, end: Offset.zero).animate(_curve),
      child: widget.child,
    ),
  );
}
