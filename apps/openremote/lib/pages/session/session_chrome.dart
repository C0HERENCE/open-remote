// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:ui' show ImageFilter;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

import 'session_hint.dart';

/// Custom macOS traffic-light controls for borderless slim independent windows:
/// red stops streaming the slot only, yellow minimizes locally, green toggles
/// native fullscreen (Option+click zooms locally).
class ORMacTrafficLights extends StatefulWidget {
  const ORMacTrafficLights({
    super.key,
    required this.onClose,
    required this.onMinimize,
    required this.onFullScreen,
    this.onZoom,
  });

  final VoidCallback onClose;
  final VoidCallback onMinimize;
  final VoidCallback onFullScreen;
  final VoidCallback? onZoom;

  @override
  State<ORMacTrafficLights> createState() => _ORMacTrafficLightsState();
}

class _ORMacTrafficLightsState extends State<ORMacTrafficLights> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    Widget dot({
      required Color fill,
      required Color border,
      required String glyph,
      required String semantics,
      required VoidCallback onTap,
    }) =>
        Semantics(
          button: true,
          label: semantics,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: Container(
                width: 12,
                height: 12,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: fill,
                  shape: BoxShape.circle,
                  border: Border.all(color: border, width: 0.5),
                ),
                child: _hovered
                    ? Text(
                        glyph,
                        style: const TextStyle(
                          fontSize: 8.5,
                          height: 1.0,
                          fontWeight: FontWeight.w700,
                          color: Color(0xA6000000),
                        ),
                      )
                    : null,
              ),
            ),
          ),
        );

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          dot(
            fill: const Color(0xFFFF5F57),
            border: const Color(0xFFE0443E),
            glyph: '×',
            semantics: 'Close',
            onTap: widget.onClose,
          ),
          const SizedBox(width: 7),
          dot(
            fill: const Color(0xFFFEBC2E),
            border: const Color(0xFFD89E24),
            glyph: '−',
            semantics: 'Minimize',
            onTap: widget.onMinimize,
          ),
          const SizedBox(width: 7),
          dot(
            fill: const Color(0xFF28C840),
            border: const Color(0xFF1AAB29),
            glyph: '+',
            semantics: 'Full Screen',
            onTap: () {
              final alt = HardwareKeyboard.instance.isAltPressed;
              if (alt && widget.onZoom != null) {
                widget.onZoom!();
              } else {
                widget.onFullScreen();
              }
            },
          ),
        ],
      ),
    );
  }
}

class SessionBarChip extends StatelessWidget {
  const SessionBarChip({super.key, required this.child, this.onTap, this.slim = false});
  final Widget child;
  final VoidCallback? onTap;
  final bool slim;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    return ORPressable(
      onTap: onTap,
      builder: (context, s) => AnimatedContainer(
        duration: ORMotion.fast,
        margin: EdgeInsets.symmetric(horizontal: slim ? 1 : 2),
        padding: EdgeInsets.symmetric(horizontal: slim ? 5 : 6, vertical: slim ? 2 : 4),
        decoration: BoxDecoration(
          color: s.hovered ? c.hover : Colors.transparent,
          borderRadius: BorderRadius.circular(ORRadius.sm),
        ),
        child: child,
      ),
    );
  }
}

class SessionTab extends StatelessWidget {
  const SessionTab({
    super.key,
    this.icon,
    this.leading,
    required this.label,
    required this.selected,
    this.trailing,
    this.onTap,
    this.maxLabelWidth = 160,
    this.muted = false,
    this.slim = false,
  });
  final IconData? icon;
  final Widget? leading;
  final String label;
  final bool selected;
  final double maxLabelWidth;
  final bool muted;
  final bool slim;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final t = context.or.text;
    final hasLeading = leading != null || icon != null;
    return ORPressable(
      onTap: onTap,
      builder: (context, state) => Container(
        height: slim ? 24 : 32,
        margin: EdgeInsets.symmetric(horizontal: slim ? 1 : 2),
        padding: EdgeInsets.only(
          left: hasLeading ? (slim ? 7 : ORSpace.md) : (slim ? 6 : ORSpace.sm),
          right: trailing == null ? (slim ? 8 : ORSpace.md) : ORSpace.xs,
        ),
        decoration: BoxDecoration(
          color: selected
              ? c.surface.withValues(alpha: 0.9)
              : state.hovered && onTap != null
              ? c.hover
              : Colors.transparent,
          borderRadius: BorderRadius.circular(slim ? ORRadius.sm : ORRadius.md - 2),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (leading != null) ...[
              leading!,
              SizedBox(width: slim ? 5 : 7),
            ] else if (icon != null) ...[
              Icon(
                icon,
                size: slim ? 14 : 16,
                color: muted ? c.textTertiary : c.textSecondary,
              ),
              SizedBox(width: slim ? 5 : 7),
            ],
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxLabelWidth),
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: (slim ? t.caption.copyWith(fontWeight: FontWeight.w500) : t.label).copyWith(
                  color: muted
                      ? c.textTertiary
                      : selected
                      ? c.textPrimary
                      : c.textSecondary,
                ),
              ),
            ),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

/// "初始化连接": the remote wallpaper, heavily blurred under a light veil,
/// with a small card in the middle. The window can still be dragged.
/// The card shown while a session connects. It waits a moment, so a fast
/// connection goes straight to the picture.
class SessionConnectingCard extends StatelessWidget {
  const SessionConnectingCard({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(begin: 0, end: 1),
    duration: const Duration(milliseconds: 500),
    curve: const Interval(0.6, 1, curve: Curves.easeOut),
    builder: (_, opacity, child) => Opacity(opacity: opacity, child: child),
    child: Center(
      child: SessionHintCard(
        leading: const ORLoading(size: 14, strokeWidth: 2, color: Colors.white),
        text: label,
      ),
    ),
  );
}

class SessionConnectingCover extends StatelessWidget {
  const SessionConnectingCover({
    super.key,
    required this.wallpaper,
    required this.seed,
    required this.label,
    this.busy = true,
    this.progress,
    this.action,
  });
  final Uint8List? wallpaper;
  final int seed;
  final String label;

  /// Spinner while connecting; a message (and [action]) once it failed.
  final bool busy;
  final int? progress;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    return Stack(
      fit: StackFit.expand,
      children: [
        ClipRect(
          // Blur first (edges clamped), then enlarge so the soft edge band
          // falls outside the window.
          child: Transform.scale(
            scale: 1.25,
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(
                sigmaX: 40,
                sigmaY: 40,
                tileMode: TileMode.clamp,
              ),
              child: ORWallpaper(
                seed: seed,
                image: wallpaper == null ? null : MemoryImage(wallpaper!),
              ),
            ),
          ),
        ),
        ColoredBox(
          color: Colors.white.withValues(alpha: c.isDark ? 0.12 : 0.55),
        ),
        if (busy && progress == null && action == null)
          SessionConnectingCard(label: label)
        else
          Center(
            child: Container(
              constraints: const BoxConstraints(minWidth: 112, maxWidth: 320),
              padding: const EdgeInsets.all(ORSpace.lg),
              decoration: BoxDecoration(
                color: c.surface,
                borderRadius: BorderRadius.circular(ORRadius.md),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x1F000000),
                    blurRadius: 24,
                    offset: Offset(0, 8),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (busy && progress == null)
                    ORLoadingState(
                      padding: EdgeInsets.zero,
                      size: 22,
                      strokeWidth: 2,
                      color: c.textSecondary,
                      textColor: c.textPrimary,
                      message: label,
                    )
                  else
                    Text(
                      label,
                      textAlign: TextAlign.center,
                      style: context.or.text.label.copyWith(color: c.textPrimary),
                    ),
                  if (progress case final percent?) ...[
                    const SizedBox(height: ORSpace.md),
                    LinearProgressIndicator(value: percent.clamp(0, 100) / 100),
                  ],
                  if (action != null) ...[
                    const SizedBox(height: ORSpace.md),
                    action!,
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}
