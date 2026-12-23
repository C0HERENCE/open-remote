// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

import 'session_hint.dart';

/// The compatibility check can delay the viewer while the session UI is open.
class SessionConnection {
  const SessionConnection({
    this.enabled = true,
    this.generation = 0,
    this.notice,
  });

  final bool enabled;
  final int generation;
  final SessionNotice? notice;
}

class SessionNotice {
  const SessionNotice(
    this.label, {
    required this.coversPicture,
    required this.busy,
    this.opening = false,
    this.progress,
    this.actionLabel,
    this.onAction,
    this.onClose,
  });

  final String label;
  final bool coversPicture;
  final bool busy;

  /// Only the compatibility check before the viewer starts. Shown as part of
  /// connecting, never as a message of its own.
  final bool opening;
  final int? progress;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback? onClose;
}

class SessionNoticeActions extends StatelessWidget {
  const SessionNoticeActions({
    super.key,
    required this.notice,
    required this.closeLabel,
  });

  final SessionNotice notice;
  final String closeLabel;

  @override
  Widget build(BuildContext context) => Wrap(
    alignment: WrapAlignment.center,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: ORSpace.sm,
    runSpacing: ORSpace.sm,
    children: [
      if (notice.onAction case final action?)
        ORButton(
          label: notice.actionLabel!,
          size: ORButtonSize.small,
          onPressed: action,
        ),
      if (notice.onClose case final close?)
        ORButton(
          label: closeLabel,
          size: ORButtonSize.small,
          variant: ORButtonVariant.secondary,
          onPressed: close,
        ),
    ],
  );
}

class SessionNoticeBanner extends StatelessWidget {
  const SessionNoticeBanner({super.key, required this.notice, this.overPicture = false});

  final SessionNotice notice;

  /// Over the remote picture. The main window keeps its own surface.
  final bool overPicture;

  @override
  Widget build(BuildContext context) => overPicture
      ? SessionHintCard(
          leading: Icon(
            SessionHintKind.info.icon,
            size: 16,
            color: SessionHintKind.info.color,
          ),
          text: notice.label,
          actionLabel: notice.actionLabel,
          onAction: notice.onAction,
        )
      : ORGlass.popover(
    padding: const EdgeInsets.symmetric(
      horizontal: ORSpace.md,
      vertical: ORSpace.sm,
    ),
    child: Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: ORSpace.sm,
      runSpacing: ORSpace.sm,
      children: [
        Text(
          notice.label,
          textAlign: TextAlign.center,
          style: context.or.text.body.copyWith(color: context.or.colors.textPrimary),
        ),
        if (notice.onAction case final action?)
          ORButton(
            label: notice.actionLabel!,
            size: ORButtonSize.small,
            onPressed: action,
          ),
      ],
    ),
  );
}
