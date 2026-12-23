// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/permissions.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _remoteChannel = MethodChannel('openremote_native/remote');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'HostPermissionGuide prompts once on missing Full Disk Access and banner opens fullDisk pane',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({});

      var fullDisk = false;
      final openedPanes = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_remoteChannel, (call) async {
        switch (call.method) {
          case 'hostPermissions':
            return {
              'screen': true,
              'input': true,
              'fullDisk': fullDisk,
              'screenPending': false,
            };
          case 'openPermissionSettings':
            openedPanes.add(
              ((call.arguments as Map)['pane'] as String?) ?? '',
            );
            return null;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_remoteChannel, null));
      const macApp = MethodChannel('openremote/macos_app');
      messenger.setMockMethodCallHandler(
        macApp,
        (_) async => {
          'closeAction': 'hide',
          'wakeMode': 'system',
          'loginStatus': 'disabled',
          'awdlHelper': 'ready',
        },
      );
      addTearDown(() => messenger.setMockMethodCallHandler(macApp, null));

      late BuildContext rootContext;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ORTheme.build(brightness: Brightness.dark),
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                rootContext = ctx;
                return const Column(
                  children: [
                    HostPermissionBanner(),
                    Expanded(child: HostPermissionRows()),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Banner and Settings › 安全 both surface Full Disk Access when missing.
      expect(find.textContaining('未开启被控权限'), findsOneWidget);
      expect(find.text('完全磁盘访问权限'), findsOneWidget);

      // First login triggers unified checklist modal once.
      final firstRun = HostPermissionGuide.onLogin(rootContext);
      await tester.pumpAndSettle();
      expect(find.text('开启被控权限'), findsOneWidget);

      // Tapping "去授权" for Full Disk Access opens Privacy_AllFiles pane.
      await tester.tap(find.text('去授权').last);
      await tester.pump();
      expect(openedPanes, ['fullDisk']);

      // Dismissing with "稍后再说" persists the flag so second login stays quiet.
      await tester.tap(find.text('稍后再说'));
      await tester.pumpAndSettle();
      await firstRun;

      await HostPermissionGuide.onLogin(rootContext);
      await tester.pumpAndSettle();
      expect(find.text('开启被控权限'), findsNothing);

      // Banner remains available, opens checklist, and disappears once granted.
      await tester.tap(find.text('去开启'));
      await tester.pumpAndSettle();
      expect(find.text('开启被控权限'), findsOneWidget);

      fullDisk = true;
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      expect(find.textContaining('未开启被控权限'), findsNothing);
    },
  );

  testWidgets('Windows offers the service once and installs from the dialog', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    SharedPreferences.setMockInitialValues({});
    var installed = false, vdd = false, mic = false, approve = false;
    var pathChanged = false;
    String? failure;
    final installs = <bool>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_remoteChannel, (call) async {
      switch (call.method) {
        case 'hostPermissions':
          return {
            'screen': true,
            'input': true,
            'fullDisk': true,
            'screenPending': false,
          };
        case 'hostService':
          return {
            'supported': true,
            'installed': installed,
            'running': installed,
            'needsUpdate': pathChanged,
            'pathChanged': pathChanged,
            'virtualDisplay': vdd,
          };
        case 'hostMicrophoneSetupIssue':
          return mic ? null : 'windows-virtual-device-missing';
        case 'installHostMicrophone':
          mic = true;
          return null;
        case 'installHostService':
          final display = (call.arguments as Map)['virtualDisplay'] == true;
          installs.add(display);
          if (failure != null) {
            throw PlatformException(code: failure, message: '5');
          }
          if (approve) display ? vdd = true : installed = true;
          return approve;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_remoteChannel, null));

    late BuildContext rootContext;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: const [Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: ORTheme.build(brightness: Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (ctx) {
              rootContext = ctx;
              return const HostPermissionBanner();
            },
          ),
        ),
      ),
    );
    // Setup installed the helper. Missing optional display support alone
    // must not prompt, or consume the one-time offer for a later issue.
    installed = mic = true;
    expect(await HostPermissionGuide.onLogin(rootContext), isFalse);
    expect(find.text('开启被控权限'), findsNothing);
    installed = mic = false;
    final first = HostPermissionGuide.onLogin(rootContext);
    await tester.pumpAndSettle();
    expect(find.text('开启被控权限'), findsOneWidget);
    // Opening the dialog must not install anything by itself.
    expect(installs, isEmpty);

    // Declining the Windows prompt is reported and can be retried.
    await tester.tap(find.text('安装').first);
    await tester.pumpAndSettle();
    expect(installs, [false]);
    expect(find.textContaining('已取消或失败'), findsOneWidget);
    approve = true;
    await tester.tap(find.text('安装').first);
    await tester.pumpAndSettle();
    expect(find.text('已就绪'), findsOneWidget);
    expect(find.textContaining('系统助手'), findsOneWidget);
    expect(find.text('立即更新'), findsNothing);
    pathChanged = true;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.textContaining('另一目录'), findsOneWidget);
    failure = 'cancelled';
    await tester.tap(find.text('立即更新'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已取消 Windows'), findsOneWidget);
    pathChanged = false;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.textContaining('已取消 Windows'), findsNothing);
    for (final entry in {
      'vdd_conflict': 'MttVDD',
      'access_denied': '拒绝访问',
      'files_missing': '找不到安装文件',
      'helper_missing': '缺少 open-remote.exe',
      'timeout': '等待超时',
      'status_failed': '无法获取安装结果',
      'launch_failed': '无法启动安装程序',
      'install_failed': '安装程序返回错误。 (5)',
    }.entries) {
      failure = entry.key;
      await tester.tap(find.text('安装').first);
      await tester.pumpAndSettle();
      expect(find.textContaining(entry.value), findsOneWidget);
      expect(installs.last, isTrue);
      expect(vdd, isFalse);
    }
    failure = null;
    await tester.tap(find.text('安装').first);
    await tester.pumpAndSettle();
    expect(installs.take(3), [false, false, false]);
    expect(vdd, isTrue);
    expect(find.textContaining('安装程序返回错误'), findsNothing);
    // The remote microphone is offered in the same dialog.
    expect(find.text('远程麦克风'), findsOneWidget);
    await tester.ensureVisible(find.text('安装'));
    await tester.tap(find.text('安装'));
    await tester.pumpAndSettle();
    expect(mic, isTrue);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    await first;

    // Asked once, even if the service is removed later.
    installed = false;
    await HostPermissionGuide.onLogin(rootContext);
    await tester.pumpAndSettle();
    expect(find.text('开启被控权限'), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('settings mention the Windows helper only when it needs attention', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    var installed = true, running = true, needsUpdate = false;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_remoteChannel, (call) async => switch (call.method) {
      'hostPermissions' => {'screen': true, 'input': true, 'fullDisk': true, 'screenPending': false},
      'hostService' => {
        'supported': true,
        'installed': installed,
        'running': running,
        'needsUpdate': needsUpdate,
        'virtualDisplay': true,
      },
      _ => null,
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_remoteChannel, null));
    Future<void> open() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: const [Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: ORTheme.build(brightness: Brightness.light),
        home: const Scaffold(body: SingleChildScrollView(child: HostPermissionRows())),
      ));
      await tester.pumpAndSettle();
    }

    final row = find.text('锁屏和系统弹窗');
    await open();
    expect(row, findsNothing);
    expect(find.text('虚拟显示器'), findsOneWidget);

    running = false;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(row, findsOneWidget);
    expect(find.text('修复'), findsOneWidget);
    running = true;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(row, findsOneWidget);
    expect(find.text('已就绪'), findsOneWidget);

    for (final (state, label) in [(() => needsUpdate = true, '立即更新'), (() => installed = needsUpdate = false, '安装')]) {
      state();
      await open();
      expect(row, findsOneWidget);
      expect(find.text(label), findsWidgets);
    }
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });
}
