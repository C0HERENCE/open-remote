// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../dialogs/help_feedback.dart';
import '../dialogs/update_about_dialogs.dart';
import '../file_transfer/mobile_downloads.dart';
import '../state.dart';
import '../strings.dart';
import '../utility_windows.dart';
import 'account_security.dart';
import 'login.dart';
import 'qr_approval.dart';
import 'settings.dart';

/// Phone "我的" tab for a self-hosted setup: account header with the scan
/// button for LAN pairing and desktop login, account/server/files rows,
/// and the app's demo switches at the bottom.
class MePage extends StatelessWidget {
  const MePage({super.key, required this.openSettings});
  final VoidCallback openSettings;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = context.or.metrics;
    final c = context.or.colors;
    final t = context.or.text;
    final g = AppScope.of(context);
    Widget row(IconData icon, String title, {String? value, VoidCallback? onTap}) => ORListRow(
      icon: icon,
      plainIcon: true,
      title: title,
      showChevron: true,
      trailing: value == null
          ? null
          : ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 170),
              child: Text(
                value,
                overflow: TextOverflow.ellipsis,
                style: t.label.copyWith(color: c.textTertiary),
              ),
            ),
      onTap: onTap ?? () {},
    );

    final scan = (g.loggedIn || g.supportsLan) && canScanQr
        ? ORGlassBarButton.icon(
            'qrcode.viewfinder',
            ORIconButton(
              icon: ORIcons.scan,
              tooltip: s.scanQr,
              size: ORHeaderSize.action,
              iconSize: ORHeaderSize.icon,
              onPressed: () => openQrScanner(context),
            ),
          )
        : null;
    return ORHomePage.profile(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(
            padding: EdgeInsets.fromLTRB(m.pagePadding, ORSpace.inset, m.pagePadding, ORSpace.xl),
            children: [
              ORProfileHeader(
                avatarSize: 64,
                title: g.loggedIn ? g.userName : s.tapToLogin,
                subtitle: g.loggedIn
                    ? s.myAccount
                    : g.supportsLan
                    ? s.lanSignInHint
                    : s.loginToSync,
                trailing: scan,
                onTap: g.loggedIn ? () => openAccountSecurity(context) : () => openLogin(context),
              ),
              const SizedBox(height: ORSpace.lg),
              ORListGroup(
                radius: ORRadius.md,
                dividerIndent: ORListRow.plainIconIndent,
                children: [
                  if (g.loggedIn)
                    ORListRow(
                      icon: AppIcons.notifications,
                      plainIcon: true,
                      title: s.messageCenter,
                      showChevron: true,
                      trailing: g.unreadNotificationCount > 0
                          ? Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: c.danger,
                                borderRadius: BorderRadius.circular(99),
                              ),
                              child: Text(
                                '${g.unreadNotificationCount}',
                                style: t.caption.copyWith(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            )
                          : null,
                      onTap: () => unawaited(openMessageCenter(context)),
                    ),

                  row(
                    AppIcons.dns,
                    s.server,
                    value: g.supportsLan && g.server.isEmpty && !g.loggedIn
                        ? s.serverSetupHint
                        : serverLabel(s, g),
                    onTap: () => editServer(context),
                  ),
                  row(
                    ORIcons.received,
                    s.downloadedFiles,
                    onTap: () => unawaited(openDownloads(context)),
                  ),
                ],
              ),
              const SizedBox(height: ORSpace.lg),
              ORListGroup(
                radius: ORRadius.md,
                dividerIndent: ORListRow.plainIconIndent,
                children: [
                  row(ORIcons.settings, s.settings, onTap: openSettings),
                  row(
                    AppIcons.help,
                    s.help,
                    onTap: () => unawaited(showHelpFeedback(context)),
                  ),
                  ORListRow(
                    icon: AppIcons.info,
                    plainIcon: true,
                    title: s.about,
                    showChevron: true,
                    trailing: g.updateAvailable
                        ? Container(
                            key: const ValueKey('me-about-update-dot'),
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(color: c.danger, shape: BoxShape.circle),
                          )
                        : null,
                    onTap: () => unawaited(showAboutOUDialog(context)),
                  ),
                ],
              ),
              const SizedBox(height: ORSpace.xxl),
              if (AppState.demoMode) const DemoSection(),
            ],
          ),
        ),
      ),
    );
  }
}
