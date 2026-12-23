// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../attribution.dart';
import '../release_updates.dart';
import '../state.dart';
import '../strings.dart';
import 'help_feedback.dart';

Future<void> showUpdateDialog(BuildContext context) {
  final state = context.getInheritedWidgetOfExactType<AppScope>()?.notifier;
  final updates = AppState.demoMode ? null : state?.updates;
  if (context.or.metrics.isMobileLayout) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => UpdatePage(
          updates: updates,
          prepareToQuit: state?.prepareToQuit ?? () async {},
        ),
      ),
    );
  }
  if (updates != null) unawaited(updates.check());
  return showOUDialog(
    context,
    builder: (context) =>
        _UpdateDialog(updates: updates, prepareToQuit: state?.prepareToQuit),
  );
}

String? _transferMessage(S s, ReleaseUpdates? updates) =>
    switch (updates?.transfer) {
      UpdateTransfer.downloading =>
        updates!.downloadPercent == null
            ? s.downloading
            : '${s.downloading} ${updates.downloadPercent}%',
      UpdateTransfer.preparing => s.updatePreparing,
      UpdateTransfer.ready => s.updateReady,
      UpdateTransfer.installing => s.updateInstalling,
      UpdateTransfer.permission => s.updatePermission,
      UpdateTransfer.confirmation => switch (updates?.transferError) {
        'update_linux_auth_canceled' => s.updateLinuxAuthCanceled,
        'update_linux_auth_canceled_manual' => s.updateLinuxAuthCanceledManual(
          updates?.downloadedArchivePath ?? '',
        ),
        'update_linux_pkexec_missing' => s.updateLinuxPkexecMissing,
        'update_linux_pkexec_missing_manual' =>
          s.updateLinuxPkexecMissingManual(
            updates?.downloadedArchivePath ?? '',
          ),
        _ => s.updateConfirmation,
      },
      UpdateTransfer.failed => switch (updates?.transferError) {
        'update_download_failed' => s.updateDownloadFailed,
        'update_normal_user_required' => s.updateNormalUser,
        'update_requires_administrator' ||
        'update_reinstall_required' => s.updateAdministrator,
        'update_package_mismatch' ||
        'update_version_mismatch' => s.updateIncompatible,
        _ => s.updateInstallFailed,
      },
      _ => null,
    };

class _UpdateDialog extends StatefulWidget {
  const _UpdateDialog({this.updates, this.prepareToQuit});

  final ReleaseUpdates? updates;
  final Future<void> Function()? prepareToQuit;

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog>
    with SingleTickerProviderStateMixin {
  late final _progress = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 4),
  );
  bool _downloading = false;

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final updates = widget.updates;
    if (updates == null) return _buildDialog(context, null);
    return ListenableBuilder(
      listenable: updates,
      builder: (context, _) => _buildDialog(context, updates),
    );
  }

  String _formatVersion(String version, String? buildNumber) {
    final v = version.startsWith('v') || version.startsWith('V')
        ? 'V${version.substring(1)}'
        : 'V$version';
    return buildNumber == null || buildNumber.isEmpty ? v : '$v ($buildNumber)';
  }

  Widget _buildDialog(BuildContext context, ReleaseUpdates? updates) {
    final s = S.of(context);
    final status = updates?.status;
    final release = updates?.release;
    final build = updates?.installedBuild;
    final external =
        status == UpdateStatus.externalAvailable && release != null;
    final available =
        (status == UpdateStatus.available || external) && release != null;
    final title = updates == null || available
        ? s.updateTitle
        : status == UpdateStatus.current
        ? s.updateCurrent
        : s.checkUpdate;
    final subtitle = updates == null
        ? s.updateVersion('v0.2.0 (42)')
        : external
        ? s.updateAvailableVersion(release.tag)
        : available
        ? s.updateVersion(_formatVersion(release.tag, null))
        : build == null
        ? ''
        : '${s.aboutVersion} ${_formatVersion(build.version, build.buildNumber)}';
    final currentNotes = updates?.installedRelease?.notes;
    final notes = switch (status) {
      null => s.updateNotes,
      _ when updates?.supported == false => s.platformUpdate,
      UpdateStatus.available ||
      UpdateStatus.externalAvailable => release?.notes ?? '',
      UpdateStatus.current => [
        s.updateCurrent,
        if (currentNotes?.isNotEmpty == true) currentNotes!,
      ].join('\n\n'),
      UpdateStatus.unavailable => s.updateUnavailable,
      _ => s.updateChecking,
    };
    final transferMessage = external ? null : _transferMessage(s, updates);
    final c = context.or.colors;
    final t = context.or.text;
    final m = context.or.metrics;
    final compact = m.isPhone;
    final contentInset = compact ? ORSpace.lg : 36.0;
    final footerInset = compact ? ORSpace.lg : 22.0;
    final skyWash = c.isDark
        ? c.accent.withValues(alpha: 0.16)
        : const Color(0xFFE7F2FF);
    final lavenderWash = c.isDark
        ? const Color(0xFF7C5CFF).withValues(alpha: 0.14)
        : const Color(0xFFEEE8FF);
    final cardBg = c.isDark ? c.surface : const Color(0xFFF6F8FC);

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: m.pagePadding,
        vertical: ORSpace.md,
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Container(
          width: 580,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: c.isDark ? c.surfaceRaised : c.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: c.isDark ? c.border : Colors.black.withValues(alpha: 0.08),
              width: 0.8,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: c.isDark ? 0.55 : 0.2),
                blurRadius: 42,
                offset: const Offset(0, 18),
              ),
            ],
          ),
          child: Stack(
            children: [
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      stops: const [0.0, 0.48, 1.0],
                      colors: [
                        skyWash,
                        skyWash.withValues(alpha: 0.25),
                        skyWash.withValues(alpha: 0),
                      ],
                    ),
                  ),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: RadialGradient(
                        center: const Alignment(0.95, -0.95),
                        radius: 1.35,
                        stops: const [0.0, 0.58, 1.0],
                        colors: [
                          lavenderWash,
                          lavenderWash.withValues(alpha: 0.35),
                          lavenderWash.withValues(alpha: 0),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      contentInset,
                      compact ? ORSpace.xl : 30,
                      contentInset,
                      compact ? ORSpace.lg : 22,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        _UpdateRocketIllustration(
                          key: const ValueKey('update-rocket'),
                          size: compact ? 52 : 68,
                          accent: c.accent,
                          isDark: c.isDark,
                        ),
                        SizedBox(width: compact ? ORSpace.md : 20),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: t.title.copyWith(
                                  fontSize: compact ? 19 : 22,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.2,
                                ),
                              ),
                              if (subtitle.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Text(
                                  subtitle,
                                  style: t.body.copyWith(
                                    color: c.textSecondary,
                                    fontSize: compact ? 13 : 14,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: contentInset),
                      child: Container(
                        constraints: BoxConstraints(
                          minHeight: compact ? 130 : 210,
                          maxHeight: compact ? 220 : 270,
                        ),
                        clipBehavior: Clip.antiAlias,
                        decoration: BoxDecoration(
                          color: cardBg,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: c.divider.withValues(alpha: 0.55),
                            width: 0.7,
                          ),
                        ),
                        child: SingleChildScrollView(
                          primary: false,
                          padding: EdgeInsets.symmetric(
                            horizontal: compact ? ORSpace.lg : 20,
                            vertical: compact ? ORSpace.md : 18,
                          ),
                          child: Text(
                            notes,
                            style: t.body.copyWith(
                              color: c.textSecondary,
                              fontSize: 13.5,
                              height: 1.75,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      contentInset,
                      footerInset,
                      contentInset,
                      footerInset,
                    ),
                    child: _downloading
                        ? _UpdateProgressFooter(
                            animation: _progress,
                            labelBuilder: () =>
                                '${s.downloading} ${(_progress.value * 100).round()}%',
                          )
                        : updates != null && !external && updates.busy
                        ? _UpdateBusyFooter(
                            message: transferMessage ?? '',
                            fraction:
                                updates.transfer ==
                                        UpdateTransfer.downloading &&
                                    updates.downloadPercent != null
                                ? (updates.downloadPercent! / 100).clamp(0, 1)
                                : null,
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (transferMessage != null)
                                Padding(
                                  padding: const EdgeInsets.only(
                                    bottom: ORSpace.sm,
                                  ),
                                  child: Text(
                                    transferMessage,
                                    style: t.label.copyWith(
                                      color:
                                          updates?.transfer ==
                                              UpdateTransfer.failed
                                          ? c.danger
                                          : c.textSecondary,
                                    ),
                                  ),
                                ),
                              Wrap(
                                alignment: WrapAlignment.end,
                                spacing: ORSpace.sm,
                                runSpacing: ORSpace.sm,
                                children: [
                                  ORButton(
                                    label: s.later,
                                    variant: ORButtonVariant.secondary,
                                    size: ORButtonSize.small,
                                    onPressed: () => Navigator.pop(context),
                                  ),
                                  if (updates == null || updates.supported)
                                    ORButton(
                                      label: updates == null
                                          ? s.restartUpdate
                                          : external
                                          ? updates.isLinux
                                                ? s.openReleasePage
                                                : s.viewOnGitHub
                                          : updates.canInstall
                                          ? updates.isAndroid
                                                ? s.updateContinue
                                                : updates.isLinuxPkexecMissing
                                                ? s.openDownloadFolder
                                                : s.restartUpdate
                                          : available
                                          ? s.updateDownload
                                          : s.checkUpdate,
                                      size: ORButtonSize.small,
                                      onPressed: updates != null
                                          ? external
                                                ? () => unawaited(
                                                    updates.openReleasePage(),
                                                  )
                                                : updates.canInstall
                                                ? () => unawaited(
                                                    updates.install(
                                                      widget.prepareToQuit ??
                                                          () async {},
                                                    ),
                                                  )
                                                : available
                                                ? () => unawaited(
                                                    updates.download(),
                                                  )
                                                : status ==
                                                      UpdateStatus.checking
                                                ? null
                                                : () =>
                                                      unawaited(updates.check())
                                          : () {
                                              setState(
                                                () => _downloading = true,
                                              );
                                              _progress.forward().whenComplete(
                                                () {
                                                  if (!context.mounted) return;
                                                  AppScope.of(context)
                                                          .updateAvailable =
                                                      false;
                                                  Navigator.pop(context);
                                                },
                                              );
                                            },
                                    ),
                                ],
                              ),
                            ],
                          ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UpdateProgressFooter extends StatelessWidget {
  const _UpdateProgressFooter({
    required this.animation,
    required this.labelBuilder,
  });

  final Animation<double> animation;
  final String Function() labelBuilder;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final t = context.or.text;
    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: LinearProgressIndicator(
                    value: animation.value,
                    minHeight: 6,
                    backgroundColor: c.surfaceMuted,
                    valueColor: AlwaysStoppedAnimation<Color>(c.accent),
                  ),
                ),
              ),
              const SizedBox(width: ORSpace.md),
              Text(labelBuilder(), style: t.label),
            ],
          ),
        ],
      ),
    );
  }
}

class _UpdateBusyFooter extends StatelessWidget {
  const _UpdateBusyFooter({required this.message, this.fraction});

  final String message;
  final double? fraction;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final t = context.or.text;
    return Row(
      children: [
        if (fraction == null)
          const ORLoading(size: 18)
        else
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: LinearProgressIndicator(
                value: fraction,
                minHeight: 6,
                backgroundColor: c.surfaceMuted,
                valueColor: AlwaysStoppedAnimation<Color>(c.accent),
              ),
            ),
          ),
        const SizedBox(width: ORSpace.md),
        Text(message, style: t.label),
      ],
    );
  }
}

/// Rocket illustration for the update dialog header.
class _UpdateRocketIllustration extends StatelessWidget {
  const _UpdateRocketIllustration({
    super.key,
    required this.size,
    required this.accent,
    required this.isDark,
  });

  final double size;
  final Color accent;
  final bool isDark;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: size,
    height: size * 1.15,
    child: CustomPaint(
      painter: _RocketPainter(accent: accent, isDark: isDark),
    ),
  );
}

class _RocketPainter extends CustomPainter {
  const _RocketPainter({required this.accent, required this.isDark});

  final Color accent;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cx = w * 0.5;

    // Soft exhaust plume fading downwards.
    final plumeRect = Rect.fromLTWH(
      cx - w * 0.14,
      h * 0.66,
      w * 0.28,
      h * 0.34,
    );
    final plumePaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          accent.withValues(alpha: isDark ? 0.55 : 0.42),
          accent.withValues(alpha: 0),
        ],
      ).createShader(plumeRect);
    final plume = Path()
      ..moveTo(cx - w * 0.1, h * 0.68)
      ..quadraticBezierTo(cx - w * 0.13, h * 0.84, cx, h * 0.99)
      ..quadraticBezierTo(cx + w * 0.13, h * 0.84, cx + w * 0.1, h * 0.68)
      ..close();
    canvas.drawPath(plume, plumePaint);

    // Subtle sparkle stars around the rocket.
    final starPaint = Paint()
      ..color = accent.withValues(alpha: isDark ? 0.45 : 0.32);
    canvas.drawCircle(Offset(w * 0.18, h * 0.3), w * 0.032, starPaint);
    canvas.drawCircle(Offset(w * 0.84, h * 0.22), w * 0.024, starPaint);

    // Swept side fins.
    final finPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Color.lerp(accent, Colors.white, 0.22)!,
          accent.withValues(alpha: 0.88),
        ],
      ).createShader(Rect.fromLTWH(0, h * 0.4, w, h * 0.36));

    final leftFin = Path()
      ..moveTo(cx - w * 0.19, h * 0.46)
      ..quadraticBezierTo(cx - w * 0.37, h * 0.56, cx - w * 0.33, h * 0.72)
      ..lineTo(cx - w * 0.17, h * 0.64)
      ..close();
    canvas.drawPath(leftFin, finPaint);

    final rightFin = Path()
      ..moveTo(cx + w * 0.19, h * 0.46)
      ..quadraticBezierTo(cx + w * 0.37, h * 0.56, cx + w * 0.33, h * 0.72)
      ..lineTo(cx + w * 0.17, h * 0.64)
      ..close();
    canvas.drawPath(rightFin, finPaint);

    // Main aerodynamic rocket body.
    final bodyRect = Rect.fromLTWH(cx - w * 0.22, h * 0.04, w * 0.44, h * 0.66);
    final bodyPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          Color.lerp(accent, const Color(0xFF4CC3FF), 0.35)!,
          accent,
          Color.lerp(accent, const Color(0xFF1A4FD6), 0.35)!,
        ],
      ).createShader(bodyRect);
    final body = Path()
      ..moveTo(cx, h * 0.04)
      ..cubicTo(
        cx + w * 0.23,
        h * 0.2,
        cx + w * 0.24,
        h * 0.48,
        cx + w * 0.14,
        h * 0.68,
      )
      ..lineTo(cx - w * 0.14, h * 0.68)
      ..cubicTo(cx - w * 0.24, h * 0.48, cx - w * 0.23, h * 0.2, cx, h * 0.04)
      ..close();
    canvas.drawPath(body, bodyPaint);

    // Inner white circular porthole window.
    final windowCenter = Offset(cx, h * 0.36);
    canvas.drawCircle(
      windowCenter,
      w * 0.105,
      Paint()..color = Colors.white.withValues(alpha: 0.94),
    );
    canvas.drawCircle(
      windowCenter,
      w * 0.06,
      Paint()..color = accent.withValues(alpha: 0.85),
    );
  }

  @override
  bool shouldRepaint(_RocketPainter old) =>
      old.accent != accent || old.isDark != isDark;
}

Route<Object?>? _aboutRoute;

/// Opens "关于" as a mobile route or a desktop dialog.
Future<void> showAboutOUDialog(BuildContext context) async {
  if (context.or.metrics.isMobileLayout) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const AboutPage()),
    );
  }
  if (_aboutRoute?.isActive == true) return;
  final build = context
      .getInheritedWidgetOfExactType<AppScope>()
      ?.notifier
      ?.updates
      .installedBuild;
  try {
    await showOUDialog<void>(
      context,
      builder: (ctx) {
        _aboutRoute = ModalRoute.of(ctx);
        final s = S.of(ctx);
        return ORDialog(
          width: 380,
          closeTooltip: s.back,
          child: AboutContent(
            initialVersion: build?.version,
            initialBuildNumber: build?.buildNumber,
          ),
        );
      },
    );
  } finally {
    if (_aboutRoute?.isActive != true) _aboutRoute = null;
  }
}

class AboutPage extends StatelessWidget {
  const AboutPage({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    return Scaffold(
      backgroundColor: c.background,
      appBar: ORTopBar.page(compact: true, title: Text(S.of(context).about)),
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
              children: const [AboutContent(phone: true)],
            ),
          ),
        ),
      ),
    );
  }
}

class AboutContent extends StatelessWidget {
  const AboutContent({
    super.key,
    this.phone = false,
    this.initialVersion,
    this.initialBuildNumber,
  });

  final bool phone;
  final String? initialVersion;
  final String? initialBuildNumber;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final updateAvailable =
        context
            .dependOnInheritedWidgetOfExactType<AppScope>()
            ?.notifier
            ?.updateAvailable ??
        false;
    Future<void> openProject(bool source) => openProjectLink(
      context,
      source ? sourceUrl : 'https://github.com/pepedd864/open-remote-releases',
    );

    final versionInfo = FutureBuilder<PackageInfo>(
      future: PackageInfo.fromPlatform(),
      builder: (context, snapshot) {
        final build = snapshot.data;
        final version = build?.version ?? initialVersion ?? '';
        final number = build?.buildNumber ?? initialBuildNumber ?? '';
        if (version.isEmpty) return const SizedBox(height: 18);
        final text = number.isEmpty
            ? '${s.aboutVersion} $version'
            : '${s.aboutVersion} $version ($number)';
        return Text(
          text,
          style: phone
              ? t.body.copyWith(
                  fontSize: 15,
                  color: context.or.colors.textSecondary,
                )
              : t.label,
          textAlign: TextAlign.center,
        );
      },
    );
    final c = context.or.colors;
    final note = t.caption.copyWith(
      color: c.textSecondary,
      fontWeight: FontWeight.w400,
      fontSize: 12,
      height: 1.5,
    );
    final ffmpeg = !kIsWeb &&
        const {TargetPlatform.windows, TargetPlatform.linux}.contains(
          Theme.of(context).platform,
        );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (phone) ...[
          const SizedBox(height: ORSpace.xxl),
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: ORSpace.sm,
            children: [
              const ORBrandMark(size: 48),
              Text(s.appName, style: t.title.copyWith(fontSize: 28)),
            ],
          ),
          const SizedBox(height: ORSpace.inset),
          versionInfo,
          const SizedBox(height: ORSpace.xxl),
          ORListGroup(
            dividerIndent: ORListRow.plainIconIndent,
            children: [
              ORListRow(
                icon: AppIcons.systemUpdate,
                plainIcon: true,
                title: s.checkUpdate,
                showChevron: true,
                trailing: updateAvailable
                    ? Container(
                        key: const ValueKey('about-update-dot'),
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: context.or.colors.danger,
                          shape: BoxShape.circle,
                        ),
                      )
                    : null,
                onTap: () => showUpdateDialog(context),
              ),
              ORListRow(
                icon: AppIcons.publicNetwork,
                plainIcon: true,
                title: s.website,
                trailing: Icon(AppIcons.openInNew, size: 16, color: c.textSecondary),
                onTap: () => openProject(false),
              ),
              ORListRow(
                icon: AppIcons.code,
                plainIcon: true,
                title: 'GitHub',
                trailing: Icon(AppIcons.openInNew, size: 16, color: c.textSecondary),
                onTap: () => openProject(true),
              ),
              ORListRow(
                icon: Icons.article_outlined,
                plainIcon: true,
                title: s.licenses,
                showChevron: true,
                trailing: Text(licenseDisplayName, style: note),
                onTap: () => showOpenRemoteLicenses(context, phone: phone),
              ),
            ],
          ),
        ] else ...[
          const ORBrandMark(size: 64),
          const SizedBox(height: ORSpace.md),
          Text(s.appName, style: t.title),
          const SizedBox(height: ORSpace.xs),
          versionInfo,
          const SizedBox(height: ORSpace.md),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: ORSpace.xs,
            children: [
              for (final label in [s.website, 'GitHub'])
                ORButton(
                  label: label,
                  variant: ORButtonVariant.ghost,
                  size: ORButtonSize.small,
                  onPressed: () => openProject(label == 'GitHub'),
                ),
              ORButton(
                label: s.licenses,
                variant: ORButtonVariant.ghost,
                size: ORButtonSize.small,
                onPressed: () => showOpenRemoteLicenses(context, phone: phone),
              ),
            ],
          ),
          const SizedBox(height: ORSpace.md),
          const ORDivider(),
        ],
        const SizedBox(height: ORSpace.lg),
        Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: ORSpace.sm,
          children: [
            Text(
              attributionPhrase,
              style: note.copyWith(
                fontWeight: FontWeight.w500,
                color: c.textPrimary,
              ),
            ),
            if (!phone) Text('·  $licenseDisplayName', style: note),
          ],
        ),
        Text(attributionCopyright, style: note, textAlign: TextAlign.center),
        if (ffmpeg)
          Text(
            'FFmpeg © the FFmpeg developers · LGPL-2.1-or-later',
            style: note,
            textAlign: TextAlign.center,
          ),
      ],
    );
  }
}

/// A route, so a running download survives navigating back to About.
class UpdatePage extends StatefulWidget {
  const UpdatePage({
    super.key,
    required this.updates,
    required this.prepareToQuit,
    this.policyNotice = false,
  });

  final bool policyNotice;

  final ReleaseUpdates? updates;
  final Future<void> Function() prepareToQuit;

  @override
  State<UpdatePage> createState() => _UpdatePageState();
}

class _UpdatePageState extends State<UpdatePage> {
  late final _buildInfo =
      widget.updates?.readInstalledBuild() ?? PackageInfo.fromPlatform();

  @override
  void initState() {
    super.initState();
    if (widget.policyNotice) return;
    unawaited(
      Future<void>.microtask(() {
        if (mounted) unawaited(widget.updates?.check());
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final c = context.or.colors;
    final t = context.or.text;
    final updates = widget.updates;
    return Scaffold(
      backgroundColor: c.background,
      appBar: widget.policyNotice
          ? null
          : ORTopBar.page(title: Text(s.checkUpdate)),
      body: SafeArea(
        top: widget.policyNotice,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              padding: EdgeInsets.all(context.or.metrics.pagePadding),
              children: [
                const SizedBox(height: ORSpace.xl),
                const Center(child: ORBrandMark(size: 64)),
                const SizedBox(height: ORSpace.md),
                Text(s.appName, style: t.title, textAlign: TextAlign.center),
                const SizedBox(height: ORSpace.xs),
                FutureBuilder<PackageInfo>(
                  future: _buildInfo,
                  builder: (context, snapshot) {
                    final build = updates?.installedBuild ?? snapshot.data;
                    if (build == null) return const SizedBox.shrink();
                    final number = build.buildNumber.isEmpty
                        ? ''
                        : ' (${build.buildNumber})';
                    return Text(
                      '${s.aboutVersion} ${build.version}$number',
                      style: t.label,
                      textAlign: TextAlign.center,
                    );
                  },
                ),
                const SizedBox(height: ORSpace.xxl),
                if (updates == null)
                  Text(
                    s.updateCurrent,
                    style: t.body,
                    textAlign: TextAlign.center,
                  )
                else
                  ListenableBuilder(
                    listenable: updates,
                    builder: (_, _) => _status(context, updates),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _status(BuildContext context, ReleaseUpdates updates) {
    final s = S.of(context);
    final t = context.or.text;
    final c = context.or.colors;
    final external =
        updates.status == UpdateStatus.externalAvailable &&
        updates.release != null;
    final available =
        updates.status == UpdateStatus.available && updates.release != null;
    final release = (available || external) ? updates.release : null;
    final checking = updates.status == UpdateStatus.checking;
    final failed =
        updates.status == UpdateStatus.unavailable ||
        (!external && updates.transfer == UpdateTransfer.failed);
    final progress = !external && updates.transfer == UpdateTransfer.downloading
        ? updates.downloadPercent
        : null;
    final message = !updates.supported
        ? s.platformUpdate
        : switch (updates.status) {
            UpdateStatus.available => s.updateVersion(release!.tag),
            UpdateStatus.externalAvailable => s.updateAvailableVersion(
              release!.tag,
            ),
            UpdateStatus.current => s.updateCurrent,
            UpdateStatus.unavailable => s.updateUnavailable,
            _ => s.updateChecking,
          };
    final transfer = external ? null : _transferMessage(s, updates);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ORCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (updates.installedYanked)
                Text(s.updateWithdrawn, style: t.headline),
              if (updates.updateRequired)
                Text(
                  s.updateMinimum(updates.minimumVersion.toString()),
                  style: t.headline,
                ),
              Text(message, style: t.headline),
              if (release != null && release.notes.trim().isNotEmpty) ...[
                const SizedBox(height: ORSpace.md),
                Text(release.notes.trim(), style: t.body),
              ],
              if (transfer != null) ...[
                const SizedBox(height: ORSpace.lg),
                Text(
                  transfer,
                  style: t.label.copyWith(
                    color: failed ? c.danger : c.textSecondary,
                  ),
                ),
              ],
              if (checking || (!external && updates.busy)) ...[
                const SizedBox(height: ORSpace.md),
                if (progress == null)
                  ORLoadingState(
                    padding: const EdgeInsets.symmetric(vertical: ORSpace.md),
                    message: checking
                        ? s.loadingCheckingUpdate
                        : s.loadingPreparingUpdate,
                  )
                else
                  LinearProgressIndicator(
                    color: c.accent,
                    value: (progress / 100).clamp(0, 1),
                  ),
              ],
            ],
          ),
        ),
        if (updates.supported && !checking && (external || !updates.busy)) ...[
          const SizedBox(height: ORSpace.xl),
          ORButton(
            label: external
                ? updates.isLinux
                      ? s.openReleasePage
                      : s.viewOnGitHub
                : failed
                ? s.retry
                : updates.canInstall
                ? updates.isLinuxPkexecMissing
                      ? s.openDownloadFolder
                      : updates.isLinux
                      ? s.restartUpdate
                      : s.updateContinue
                : release != null
                ? s.updateDownload
                : s.checkUpdate,
            onPressed: () {
              if (external) {
                unawaited(updates.openReleasePage());
              } else if (updates.canInstall) {
                unawaited(updates.install(widget.prepareToQuit));
              } else if (release != null) {
                unawaited(updates.download());
              } else {
                unawaited(updates.check());
              }
            },
          ),
        ],
        if (widget.policyNotice && !updates.updateRequired)
          TextButton(
            onPressed: updates.dismissYankNotice,
            child: Text(s.later),
          ),
      ],
    );
  }
}
