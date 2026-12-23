// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../logging/export_tile.dart';
import '../assist_dialogs.dart';
import '../ctl/cli_installer.dart';
import '../file_transfer/transfer_locations.dart';
import '../macos_app.dart';
import '../pages/keyboard_settings.dart';
import '../pages/login.dart';
import '../pages/macos_general_settings.dart';
import '../pages/settings.dart';
import '../pages/windows_general_settings.dart';
import '../permissions.dart';
import '../state.dart';
import '../strings.dart';

Route<Object?>? _settingsRoute;

/// Opens the inline "设置" dialog inside the main window.
Future<void> showSettingsDialog(BuildContext context) async {
  if (_settingsRoute?.isActive == true) return;
  try {
    await showOUDialog<void>(
      context,
      builder: (ctx) {
        _settingsRoute = ModalRoute.of(ctx);
        return const _SettingsDialog();
      },
    );
  } finally {
    if (_settingsRoute?.isActive != true) _settingsRoute = null;
  }
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog();

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final g = AppScope.of(context);
    return ORDialog(
      width: 620,
      scrollBody: false,
      closeTooltip: s.done,
      padding: const EdgeInsets.fromLTRB(
        ORSpace.xl,
        ORSpace.lg,
        ORSpace.xl,
        ORSpace.xl,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(child: Text(s.settings, style: t.headline)),
          const SizedBox(height: ORSpace.md),
          _SettingsTabStrip(
            tab: _tab,
            onChanged: (i) => setState(() => _tab = i),
          ),
          const SizedBox(height: ORSpace.lg),
          Flexible(
            child: SingleChildScrollView(
              child: _SettingsTabContent(tab: _tab, state: g),
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsTabStrip extends StatelessWidget {
  const _SettingsTabStrip({required this.tab, required this.onChanged});

  final int tab;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: box.maxWidth),
          child: ORIconTabs(
            index: tab,
            onChanged: onChanged,
            tabs: [
              ORIconTab(icon: Icons.tune_rounded, label: s.general),
              ORIconTab(icon: Icons.shield_outlined, label: s.security2),
              ORIconTab(
                icon: Icons.keyboard_outlined,
                label: s.keyboardTab,
              ),
              ORIconTab(icon: Icons.language_rounded, label: s.network),
              ORIconTab(
                icon: Icons.palette_outlined,
                label: s.appearance,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SettingsTabContent extends StatelessWidget {
  const _SettingsTabContent({
    required this.tab,
    required this.state,
  });

  final int tab;
  final AppState state;

  String _serverLabel(S s, AppState g) {
    final raw = g.server;
    if (raw.isEmpty) return s.serverUnset;
    final uri = Uri.tryParse(raw);
    return uri != null && uri.host.isNotEmpty
        ? uri.host + (uri.hasPort ? ':${uri.port}' : '') + uri.path
        : raw;
  }

  String _proxyLabel(S s, AppState g) => switch (g.proxyMode) {
    'system' => s.systemProxy,
    'custom' when g.proxyUrl.isNotEmpty => g.proxyUrl,
    _ => s.noProxy,
  };

  Future<void> _editProxy(BuildContext context, AppState g) async {
    final s = S.of(context);
    var mode = g.proxyMode;
    final textController = TextEditingController(text: g.proxyUrl);
    String? error;
    await showOUDialog<void>(
      context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) {
          void save() {
            if (mode == 'custom') {
              final normalized = OpenRemoteClient.normalizeProxyAddress(
                textController.text,
              );
              if (normalized == null) {
                setModal(() => error = s.proxyInvalid);
                return;
              }
              g.setProxy('custom', normalized);
            } else {
              g.setProxy(mode);
            }
            Navigator.pop(ctx);
          }

          return ORDialog(
            width: 420,
            title: s.proxy,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ORListGroup(
                  children: [
                    ORListRow(
                      title: s.noProxy,
                      trailing: mode == 'none'
                          ? Icon(
                              Icons.check_rounded,
                              size: 18,
                              color: ctx.or.colors.accent,
                            )
                          : null,
                      onTap: () => setModal(() {
                        mode = 'none';
                        error = null;
                      }),
                    ),
                    ORListRow(
                      title: s.systemProxy,
                      trailing: mode == 'system'
                          ? Icon(
                              Icons.check_rounded,
                              size: 18,
                              color: ctx.or.colors.accent,
                            )
                          : null,
                      onTap: () => setModal(() {
                        mode = 'system';
                        error = null;
                      }),
                    ),
                    ORListRow(
                      title: s.customProxy,
                      trailing: mode == 'custom'
                          ? Icon(
                              Icons.check_rounded,
                              size: 18,
                              color: ctx.or.colors.accent,
                            )
                          : null,
                      onTap: () => setModal(() {
                        mode = 'custom';
                        error = null;
                      }),
                    ),
                  ],
                ),
                if (mode == 'custom') ...[
                  const SizedBox(height: ORSpace.md),
                  TextField(
                    controller: textController,
                    autofocus: true,
                    decoration: InputDecoration(
                      labelText: s.proxyAddress,
                      hintText: s.proxyAddressHint,
                      errorText: error,
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    onSubmitted: (_) => save(),
                  ),
                ],
                const SizedBox(height: ORSpace.lg),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    ORButton(
                      label: s.cancel,
                      variant: ORButtonVariant.secondary,
                      onPressed: () => Navigator.pop(ctx),
                    ),
                    const SizedBox(width: ORSpace.sm),
                    ORButton(label: s.done, onPressed: save),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
    textController.dispose();
  }

  Widget _general() {
    final extra = [
      const ReceiveFolderRow(),
      if (!kIsWeb) const ExportTile(),
      if (CliInstaller.supported) const CliToolRow(),
    ];
    if (MacApp.supported) return MacGeneralSettings(extraRows: extra);
    if (CloseToTray.supported) return DesktopGeneralSettings(extraRows: extra);
    return ORListGroup(children: extra);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final g = state;
    final assist = g.assistSettings;
    final hasFixed = assist?.hasFixedPassword ?? false;
    final body = switch (tab) {
      0 => _general(),
      1 => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ORListGroup(
            children: [
              if (g.supportsLan && g.lan.port > 0)
                ORListRow(
                  title: s.lanVisible,
                  subtitle: s.lanVisibleHint,
                  trailing: ORSwitch(
                    value: g.lan.visible,
                    onChanged: g.lan.setVisible,
                  ),
                ),
              if (g.loggedIn || !g.supportsLan) ORListRow(
                title: s.accessPassword,
                subtitle: assist == null
                    ? null
                    : (hasFixed ? s.fixedPasswordSet : s.fixedPasswordUnset),
                onTap: assist == null
                    ? null
                    : () => showFixedPasswordDialog(context, g),
                trailing: ORSwitch(
                  value: hasFixed,
                  onChanged: assist == null
                      ? null
                      : (v) {
                          if (v) {
                            unawaited(showFixedPasswordDialog(context, g));
                          } else {
                            final nextMode =
                                assist.verifyMode ==
                                    AssistSettings.verifyTempAndFixed
                                ? AssistSettings.verifyTempOnly
                                : null;
                            unawaited(
                              g.updateAssistSettings(
                                verifyMode: nextMode,
                                fixedPassword: '',
                              ),
                            );
                          }
                        },
                ),
              ),
              ORListRow(
                title: s.privacyScreen,
                trailing: ORSwitch(
                  value: g.hostPrivacy,
                  onChanged: (v) => g.hostPrivacy = v,
                ),
              ),
              ORListRow(
                title: s.lockOnEnd,
                trailing: ORSwitch(
                  value: g.hostLockOnEnd,
                  onChanged: (v) => g.hostLockOnEnd = v,
                ),
              ),
            ],
          ),
          const HostPermissionRows(),
        ],
      ),
      2 => const KeyboardSection(),
      3 => ORListGroup(
        children: [
          ORListRow(
            title: s.serverAddr,
            trailing: ORSelectField(
              value: _serverLabel(s, g),
              onTap: g.serverLocked
                  ? null
                  : () => showServerAddressPrompt(
                      context,
                      initialServer: g.server,
                      loggedIn: g.loggedIn,
                      onCheck: g.client.checkServer,
                      onSave: g.setServer,
                    ),
            ),
          ),
          ORListRow(
            title: s.proxy,
            trailing: ORSelectField(
              value: _proxyLabel(s, g),
              onTap: () => _editProxy(context, g),
            ),
          ),
          if (g.loggedIn || !g.supportsLan) ORListRow(
            title: s.preferRelay,
            trailing: ORSwitch(
              value: g.preferRelay,
              onChanged: (v) => g.preferRelay = v,
            ),
          ),
        ],
      ),
      _ => AppearanceSection(appearance: g.appearance, framed: false),
    };
    return AnimatedSwitcher(
      duration: ORMotion.normal,
      layoutBuilder: (current, previous) => Stack(
        alignment: Alignment.topCenter,
        children: [
          for (final child in previous)
            Positioned(left: 0, right: 0, top: 0, child: child),
          ?current,
        ],
      ),
      child: KeyedSubtree(key: ValueKey(tab), child: body),
    );
  }
}

/// "文件接收位置": shows the folder and lets the user pick another one.
class ReceiveFolderRow extends StatefulWidget {
  const ReceiveFolderRow({super.key});

  @override
  State<ReceiveFolderRow> createState() => _ReceiveFolderRowState();
}

class _ReceiveFolderRowState extends State<ReceiveFolderRow> {
  String? _folder;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final folder = await TransferLocations.receiveFolder();
    if (mounted) setState(() => _folder = folder);
  }

  Future<void> _change() async {
    final s = S.of(context);
    final picked = await OpenRemoteNative.pickDirectory(
      title: s.savePathPick,
      initial: _folder,
    );
    if (picked == null || picked.isEmpty) return;
    await TransferLocations.setReceiveFolder(picked);
    if (mounted) setState(() => _folder = picked);
  }

  Future<void> _reveal() async {
    final folder = await TransferLocations.ensureReceiveFolder();
    if (folder != null) await OpenRemoteNative.revealInFileManager(folder);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final folder = _folder;
    return ORListRow(
      title: s.savePath,
      subtitle: folder == null ? null : TransferLocations.display(folder),
      onTap: folder == null ? null : () => unawaited(_reveal()),
      trailing: ORButton(
        label: s.change,
        variant: ORButtonVariant.secondary,
        size: ORButtonSize.small,
        onPressed: _change,
      ),
    );
  }
}

class CliToolRow extends StatefulWidget {
  const CliToolRow({super.key});

  @override
  State<CliToolRow> createState() => _CliToolRowState();
}

class _CliToolRowState extends State<CliToolRow> {
  CliStatus? _status;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final status = await CliInstaller.status();
    if (mounted) setState(() => _status = status);
  }

  Future<void> _run(
    Future<CliInstallResult> Function() action,
    String okMessage,
  ) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final result = await action();
      final status = await CliInstaller.status();
      if (!mounted) return;
      setState(() => _status = status);
      if (result.ok) {
        showOUToast(context, okMessage);
      } else if (!result.cancelled) {
        showOUToast(context, S.of(context).cliFailedToast);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copyPath(String path) async {
    await Clipboard.setData(ClipboardData(text: path));
    if (mounted) showOUToast(context, S.of(context).cliPathCopied);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final status = _status;
    final state = status?.state ?? CliInstallState.notInstalled;
    final binPath = status?.binPath;
    final target = status?.targetPath ?? '/usr/local/bin/open-remote';
    final isWindows = defaultTargetPlatform == TargetPlatform.windows;

    final subtitle = switch (state) {
      CliInstallState.installed => isWindows
          ? s.cliInstalledWindowsSubtitle
          : s.cliInstalledSubtitle(target),
      CliInstallState.outdated => s.cliOutdatedSubtitle,
      CliInstallState.conflict => s.cliConflictSubtitle(target),
      CliInstallState.unavailable => s.cliUnavailableSubtitle,
      CliInstallState.notInstalled => s.cliNotInstalledSubtitle,
    };

    Widget? actionButton;
    switch (state) {
      case CliInstallState.notInstalled:
        actionButton = ORButton(
          label: s.cliInstall,
          variant: ORButtonVariant.secondary,
          size: ORButtonSize.small,
          onPressed: _busy || status == null
              ? null
              : () => unawaited(_run(CliInstaller.install, s.cliInstalledToast)),
        );
      case CliInstallState.outdated:
        actionButton = ORButton(
          label: s.cliUpdatePath,
          variant: ORButtonVariant.primary,
          size: ORButtonSize.small,
          onPressed: _busy
              ? null
              : () => unawaited(_run(CliInstaller.install, s.cliInstalledToast)),
        );
      case CliInstallState.installed:
        actionButton = ORButton(
          label: s.cliRemove,
          variant: ORButtonVariant.secondary,
          size: ORButtonSize.small,
          onPressed: _busy
              ? null
              : () => unawaited(_run(CliInstaller.uninstall, s.cliRemovedToast)),
        );
      case CliInstallState.conflict:
      case CliInstallState.unavailable:
        actionButton = null;
    }

    return ORListRow(
      title: s.cliTool,
      subtitle: subtitle,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (binPath != null) ...[
            ORIconButton(
              icon: Icons.copy_rounded,
              tooltip: s.cliCopyPath,
              size: 28,
              onPressed: () => unawaited(_copyPath(binPath)),
            ),
            if (actionButton != null) const SizedBox(width: ORSpace.xs),
          ],
          ?actionButton,
        ],
      ),
    );
  }
}
