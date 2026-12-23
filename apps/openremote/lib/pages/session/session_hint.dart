// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

enum SessionHintKind {
  info(Icons.info_outline_rounded, Colors.white),
  success(Icons.check_circle_outline_rounded, Color(0xFF7BE0A3)),
  error(Icons.error_outline_rounded, Color(0xFFFFA199)),
  network(Icons.network_check_rounded, Colors.white);

  const SessionHintKind(this.icon, this.color);

  final IconData icon;
  final Color color;
}

/// The surface of the hint on screen. Native HDR video on Windows leaves its
/// area uncovered.
final sessionHintKey = GlobalKey(debugLabel: 'session-hint');

OverlayEntry? _current;

/// Shows a brief hint in the middle of the remote picture and returns a
/// callback that removes it early.
///
/// It is dark in both themes so it stays readable over any desktop. Taps pass
/// through unless it carries an action. A newer hint replaces the one on screen.
VoidCallback? showSessionHint(
  BuildContext context,
  String text, {
  SessionHintKind kind = SessionHintKind.info,
  String? tip,
  String? actionLabel,
  VoidCallback? onAction,
}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return null;
  _remove(_current);
  late final OverlayEntry entry;
  void remove() => _remove(entry);
  entry = OverlayEntry(
    builder: (_) => _SessionHint(
      text: text,
      kind: kind,
      tip: tip,
      actionLabel: actionLabel,
      onAction: actionLabel == null || onAction == null
          ? null
          : () {
              remove();
              onAction();
            },
      onDone: remove,
    ),
  );
  _current = entry;
  overlay.insert(entry);
  return remove;
}

void _remove(OverlayEntry? entry) {
  if (entry == null || !identical(entry, _current)) return;
  _current = null;
  entry
    ..remove()
    ..dispose();
}

class _SessionHint extends StatefulWidget {
  const _SessionHint({
    required this.text,
    required this.kind,
    required this.tip,
    required this.actionLabel,
    required this.onAction,
    required this.onDone,
  });

  final String text;
  final SessionHintKind kind;
  final String? tip;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback onDone;

  /// Long error messages need longer to read. An action needs time to reach.
  Duration get hold => onAction != null
      ? const Duration(seconds: 6)
      : Duration(milliseconds: math.min(5000, 1800 + 40 * (text.length + (tip?.length ?? 0))));

  @override
  State<_SessionHint> createState() => _SessionHintState();
}

class _SessionHintState extends State<_SessionHint> with SingleTickerProviderStateMixin {
  late final AnimationController _show = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 160),
    reverseDuration: const Duration(milliseconds: 220),
  );
  late final _fade = CurvedAnimation(parent: _show, curve: Curves.easeOut);
  Timer? _hold;

  @override
  void initState() {
    super.initState();
    _show
      ..addStatusListener((status) {
        if (status.isCompleted) _hold = Timer(widget.hold, _show.reverse);
        if (status.isDismissed) widget.onDone();
      })
      ..forward();
  }

  @override
  void dispose() {
    _hold?.cancel();
    _fade.dispose();
    _show.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final card = SessionHintCard(
      key: sessionHintKey,
      leading: Icon(widget.kind.icon, size: 16, color: widget.kind.color),
      text: widget.text,
      tip: widget.tip,
      actionLabel: widget.actionLabel,
      onAction: widget.onAction,
    );
    return IgnorePointer(
      ignoring: widget.onAction == null,
      child: SafeArea(
        minimum: const EdgeInsets.all(ORSpace.md),
        child: Center(
          child: Semantics(
            liveRegion: true,
            child: FadeTransition(
              opacity: _fade,
              child: MediaQuery.disableAnimationsOf(context)
                  ? card
                  : ScaleTransition(
                      scale: Tween<double>(begin: .94, end: 1).animate(_fade),
                      child: card,
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The dark, slightly transparent card shared by hints and the reconnecting
/// state.
class SessionHintCard extends StatelessWidget {
  const SessionHintCard({
    super.key,
    required this.leading,
    required this.text,
    this.tip,
    this.actionLabel,
    this.onAction,
  });

  final Widget leading;
  final String text;
  final String? tip;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final t = context.or.text;
    final message = t.body.copyWith(fontSize: 13, fontWeight: FontWeight.w500,
      color: Colors.white,
      decoration: TextDecoration.none,
    );
    return SessionCardSurface(
      // A button must not squeeze its message.
      maxWidth: onAction == null ? 340 : 400,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    leading,
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(text, maxLines: 4, overflow: TextOverflow.ellipsis, style: message),
                    ),
                  ],
                ),
                if (tip case final tip?) ...[
                  const SizedBox(height: 2),
                  Text(
                    tip,
                    textAlign: TextAlign.center,
                    style: t.caption.copyWith(fontSize: 11, color: Colors.white, decoration: TextDecoration.none),
                  ),
                ],
              ],
            ),
          ),
          if (onAction != null && actionLabel != null) ...[
            const SizedBox(width: ORSpace.sm),
            SessionCardButton(label: actionLabel!, onTap: onAction!),
          ],
        ],
      ),
    );
  }
}

/// The dark, translucent surface of everything shown over the remote picture.
class SessionCardSurface extends StatelessWidget {
  const SessionCardSurface({
    super.key,
    required this.child,
    this.maxWidth = 300,
    this.padding = const EdgeInsets.symmetric(horizontal: ORSpace.md, vertical: ORSpace.sm),
  });

  final Widget child;
  final double maxWidth;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(12);
    // Text and lines behind the card must not run through its message. Native
    // video views are not blurred and rely on the tint alone.
    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
        child: Container(
          constraints: BoxConstraints(maxWidth: maxWidth),
          padding: padding,
          decoration: BoxDecoration(
            // Light enough to see the desktop through, and still 4.5:1 for the
            // text over a white page. The edge keeps it apart from dark windows.
            color: const Color(0xAD1B1C1F),
            borderRadius: radius,
            border: Border.all(color: const Color(0x33FFFFFF), width: .5),
          ),
          child: child,
        ),
      ),
    );
  }
}

/// A button on [SessionCardSurface]. A plain gesture keeps keyboard focus on
/// the remote picture.
class SessionCardButton extends StatelessWidget {
  const SessionCardButton({super.key, required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    enabled: onTap != null,
    child: MouseRegion(
      cursor: onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: Color(onTap == null ? 0x1AFFFFFF : 0x33FFFFFF),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            label,
            style: context.or.text.body.copyWith(
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: Color(onTap == null ? 0x99FFFFFF : 0xFFFFFFFF),
              decoration: TextDecoration.none,
            ),
          ),
        ),
      ),
    ),
  );
}
