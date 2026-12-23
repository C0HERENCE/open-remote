// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../attribution.dart';
import '../logging/export_tile.dart';
import '../strings.dart';

/// Opens [url] in the browser, or shows it for copying when there is none.
Future<void> openProjectLink(BuildContext context, String url) async {
  try {
    if (await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication)) return;
  } catch (_) {
    // A sandboxed platform may have no browser.
  }
  if (context.mounted) {
    await showOUDialog<void>(
      context,
      builder: (_) => ORDialog(child: SelectableText(url)),
    );
  }
}

/// The public bug form, prefilled with the app version and platform only.
/// The parameter names are field ids in the repository's 01-bug.yml.
String bugReportUrl({String version = '', String build = '', required String platform}) =>
    Uri.parse('$sourceUrl/issues/new').replace(
      queryParameters: {
        'template': '01-bug.yml',
        if (version.isNotEmpty)
          'version': '${build.isEmpty ? version : '$version ($build)'} · $platform',
      },
    ).toString();

String get _platformName => kIsWeb
    ? 'Web'
    : switch (defaultTargetPlatform) {
        TargetPlatform.macOS => 'macOS',
        TargetPlatform.windows => 'Windows',
        TargetPlatform.linux => 'Linux',
        TargetPlatform.android => 'Android',
        TargetPlatform.iOS => 'iOS',
        TargetPlatform.fuchsia => 'Fuchsia',
      };

/// Opens "帮助与反馈" as a mobile route or a desktop dialog.
Future<void> showHelpFeedback(BuildContext context) {
  if (context.or.metrics.isMobileLayout) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const HelpFeedbackPage()),
    );
  }
  return showOUDialog<void>(
    context,
    builder: (ctx) => ORDialog(
      width: 420,
      title: S.of(ctx).help,
      closeTooltip: S.of(ctx).back,
      child: const HelpFeedbackContent(),
    ),
  );
}

class HelpFeedbackPage extends StatelessWidget {
  const HelpFeedbackPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: context.or.colors.background,
    appBar: ORTopBar.page(compact: true, title: Text(S.of(context).help)),
    body: SafeArea(
      top: false,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(
            padding: EdgeInsets.symmetric(
              horizontal: context.or.metrics.pagePadding,
              vertical: ORSpace.lg,
            ),
            children: const [HelpFeedbackContent()],
          ),
        ),
      ),
    ),
  );
}

class HelpFeedbackContent extends StatelessWidget {
  const HelpFeedbackContent({super.key});

  Future<void> _reportBug(BuildContext context) async {
    var version = '', build = '';
    try {
      final info = await PackageInfo.fromPlatform();
      version = info.version;
      build = info.buildNumber;
    } catch (_) {
      // The form still opens; the reporter fills in the version.
    }
    if (!context.mounted) return;
    await openProjectLink(
      context,
      bugReportUrl(version: version, build: build, platform: _platformName),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final c = context.or.colors;
    final note = context.or.text.body.copyWith(color: c.textSecondary, height: 1.5);
    Widget link(IconData icon, String title, String subtitle, VoidCallback onTap) => ORListRow(
      icon: icon,
      plainIcon: true,
      title: title,
      subtitle: subtitle,
      trailing: Icon(AppIcons.openInNew, size: 16, color: c.textSecondary),
      onTap: onTap,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(s.helpIntro, style: note),
        const SizedBox(height: ORSpace.md),
        ORListGroup(
          dividerIndent: ORListRow.plainIconIndent,
          children: [
            link(
              AppIcons.search,
              s.helpKnownIssues,
              s.helpKnownIssuesHint,
              () => openProjectLink(context, '$sourceUrl/issues?q=is%3Aissue'),
            ),
            link(
              Icons.bug_report_outlined,
              s.helpReportBug,
              s.helpReportBugHint,
              () => _reportBug(context),
            ),
            link(
              Icons.lightbulb_outline_rounded,
              s.helpSuggest,
              s.helpSuggestHint,
              () => openProjectLink(context, '$sourceUrl/issues/new?template=02-feature.yml'),
            ),
            link(
              AppIcons.help,
              s.helpAsk,
              s.helpAskHint,
              () => openProjectLink(context, '$sourceUrl/issues/new?template=03-question.yml'),
            ),
          ],
        ),
        if (!kIsWeb) ...[
          const SizedBox(height: ORSpace.md),
          const ORListGroup(children: [ExportTile()]),
        ],
      ],
    );
  }
}
