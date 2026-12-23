// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

import '../lan_ui.dart';

import 'package:openremote_ui/openremote_ui.dart';

import '../pages/account_security.dart';
import '../pages/login.dart';
import '../state.dart';
import '../strings.dart';
import 'help_feedback.dart';
import 'settings_dialog.dart';
import 'update_about_dialogs.dart';

/// Account popover anchored to the avatar button.
void showAccountPopover(BuildContext anchor) {
  showOUPopover<void>(
    anchor,
    builder: (context) {
      final s = S.of(context);
      final t = context.or.text;
      final g = AppScope.of(context);
      if (!g.loggedIn) {
        return ORPopoverCard(
          width: 260,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ORAvatar(size: 52),
              const SizedBox(height: ORSpace.md),
              Text(s.guest, style: t.headline),
              const SizedBox(height: 2),
              Text(g.supportsLan ? s.lanHint : s.guestHint, style: t.caption),
              const SizedBox(height: ORSpace.lg),
              ORButton(
                label: s.loginNow,
                expand: true,
                onPressed: () {
                  Navigator.pop(context);
                  openLogin(anchor);
                },
              ),
            ],
          ),
        );
      }
      return ORPopoverCard(
        width: 280,
        padding: const EdgeInsets.all(ORSpace.sm),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.all(ORSpace.sm),
              child: Row(
                children: [
                  ORAvatar(
                    initials: g.userName.isEmpty
                        ? null
                        : g.userName.characters.first.toUpperCase(),
                    size: 44,
                  ),
                  const SizedBox(width: ORSpace.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          g.userName,
                          style: t.headline,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          g.connected
                              ? '${s.serverLabel} ${Uri.parse(g.server).authority}'
                              : '${s.accountId} 10086',
                          style: t.caption,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: ORSpace.sm),
              child: ORKeyValueList(
                dense: true,
                entries: [
                  (
                    s.devicesUsed,
                    switch (g.deviceUsage) {
                      (final n, final max) => '$n / $max',
                      null => '—',
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: ORSpace.xs),
            const ORDivider(),
            const SizedBox(height: ORSpace.xs),
            ORListRow(
              title: s.accountSecurity,
              icon: AppIcons.manageAccounts,
              onTap: () {
                Navigator.pop(context);
                if (g.connected) unawaited(openAccountSecurity(anchor));
              },
            ),
            ORListRow(
              title: s.signOut,
              icon: AppIcons.logout,
              destructive: true,
              onTap: () async {
                Navigator.pop(context);
                if (await confirmAccountExit(anchor, g)) g.loggedIn = false;
              },
            ),
          ],
        ),
      );
    },
  );
}

/// Main app menu anchored to the hamburger button.
void showAppMenu(BuildContext anchor) {
  final s = S.of(anchor);
  final g = AppScope.of(anchor);
  void after(void Function() f) {
    Navigator.pop(anchor);
    f();
  }

  showOUPopover<void>(
    anchor,
    builder: (context) {
      return ORMenuPanel(
        width: 220,
        entries: [
          ORMenuItem(
            label: s.settings,
            icon: AppIcons.settings,
            shortcut: defaultTargetPlatform == TargetPlatform.macOS
                ? '⌘,'
                : 'Ctrl+,',
            onTap: () => after(() => showSettingsDialog(anchor)),
          ),
          const ORMenuDivider(),
          ORMenuItem(
            label: s.help,
            icon: AppIcons.help,
            onTap: () => after(() => showHelpFeedback(anchor)),
          ),
          ORMenuItem(
            label: s.about,
            icon: AppIcons.info,
            onTap: () => after(() => showAboutOUDialog(anchor)),
          ),
          ORMenuItem(
            label: s.checkUpdate,
            icon: AppIcons.systemUpdate,
            badge: g.updateAvailable ? s.newBadge : null,
            onTap: () => after(() => showUpdateDialog(anchor)),
          ),
        ],
      );
    },
  );
}
