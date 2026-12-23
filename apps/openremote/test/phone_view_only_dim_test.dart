// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_app/strings.dart';
import 'package:openremote_app/pages/session/session_hint.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _zhApp(Widget home) => MaterialApp(
  locale: const Locale('zh'),
  supportedLocales: const [Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: ORTheme.build(brightness: Brightness.dark),
  home: home,
);

double _opacityOf(WidgetTester tester, Finder target) => tester
    .widget<AnimatedOpacity>(
      find.ancestor(of: target, matching: find.byType(AnimatedOpacity)).first,
    )
    .opacity;

void main() {
  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets(
      '${platform.name} landscape dock and side panel dim control buttons in waiting and view-only states',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(844, 390);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        const remote = MethodChannel('openremote_native/remote');
        const sessionWindow = MethodChannel('openremote/session_window');
        final messenger = tester.binding.defaultBinaryMessenger;
        final inputs = <Map<Object?, Object?>>[];
        final commands = <Map<Object?, Object?>>[];
        final micStates = <Object?>[];
        final clipboardRequests = <Object?>[];
        var filesCalls = 0;
        var restartCalls = 0;
        var shutdownCalls = 0;

        messenger.setMockMethodCallHandler(remote, (call) async {
          final args = (call.arguments as Map?) ?? const {};
          switch (call.method) {
            case 'viewerStart':
              return {'id': 'view-dim-1', 'textureId': 1};
            case 'viewerInput':
              inputs.add(Map<Object?, Object?>.from(args['input'] as Map));
            case 'viewerQuality':
              commands.add(Map<Object?, Object?>.from(args['command'] as Map));
            case 'viewerMicrophone':
              micStates.add(args['enabled']);
            case 'viewerClipboard':
              clipboardRequests.add(args['clip']);
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(remote, null));
        messenger.setMockMethodCallHandler(sessionWindow, (call) async {
          if (call.method == 'requestMicrophone') return true;
          if (call.method == 'capabilities') return {'pip': true};
          return null;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(sessionWindow, null),
        );

        Future<void> sendEvent(Map<String, Object?> value) async {
          await messenger.handlePlatformMessage(
            remote.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('viewerEvent', {'id': 'view-dim-1', 'event': value}),
            ),
            (_) {},
          );
          await tester.pump();
        }

        await tester.pumpWidget(
          _zhApp(
            PhoneSessionPage(
              deviceName: 'Mac Mini',
              landscape: true,
              remote: const RemoteTarget(
                server: 'https://remote.example.com',
                token: 'tok',
                source: 'phone',
                target: 'mac-1',
                mode: 'control',
                platform: 'macos',
                unlockOwner: 'owner@example.com',
              ),
              onFiles: (_, _) async => filesCalls++,
              onRestart: (_) async => restartCalls++,
              onShutdown: (_) async => shutdownCalls++,
            ),
          ),
        );
        await tester.pump();
        final s = S.of(tester.element(find.byType(PhoneSessionPage)));

        // Phase 1a: waiting for host approval before video frame -> entire dock pending/dimmed.
        await sendEvent({'kind': 'state', 'state': 'waiting'});
        await tester.pump(const Duration(milliseconds: 250));
        final pendingDock = tester.widget<ORSessionDock>(
          find.byType(ORSessionDock),
        );
        expect(pendingDock.items.every((item) => item.onTap == null), isTrue);

        // Phase 1b: video & host metadata arrive, still waiting for control authorization (_controlGranted == null).
        await sendEvent({'kind': 'video-size', 'width': 1920, 'height': 1080});
        await sendEvent({'kind': 'microphone-available'});
        await sendEvent({'kind': 'channel', 'channel': 'clipboard-v2'});
        await sendEvent({
          'kind': 'display-list',
          'current': '1',
          'maxVirtual': 2,
          'follow': true,
          'displays': [
            {
              'id': '1',
              'name': 'Built-in',
              'width': 1920,
              'height': 1080,
              'primary': true,
              'canSetPrimary': true,
              'modeId': '1920x1080@2',
              'refreshMilliHz': 60000,
            },
            {
              'id': 'virtual-1',
              'name': 'Virtual 1',
              'width': 1920,
              'height': 1080,
              'primary': false,
              'canSetPrimary': true,
              'virtual': true,
              'canRemove': true,
              'canResize': true,
              'scales': [100, 200],
              'systemScale': 100,
              'currentMode': {
                'width': 1920,
                'height': 1080,
                'refreshMilliHz': 60000,
              },
              'virtualModes': [
                {
                  'width': 1920,
                  'height': 1080,
                  'refreshRates': [60000, 120000],
                },
              ],
            },
          ],
        });
        await sendEvent({
          'kind': 'quality-ready',
          'maxBitrate': 50000000,
          'videoFormat': true,
          'limitWidth': 3840,
          'limitHeight': 2160,
          'fps': 60,
          'mode': '1920x1080@2',
          'modes': [
            {
              'id': '1920x1080@2',
              'width': 1920,
              'height': 1080,
              'pixelWidth': 3840,
              'pixelHeight': 2160,
              'refreshRates': [60000, 120000],
            },
          ],
        });
        await sendEvent({
          'kind': 'session-state',
          'session': {
            'supports': ['privacy', 'blur', 'lock', 'lock-now', 'mute', 'volume'],
            'privacy': 'off',
          },
        });
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();

        Finder dockLabel(String text) => find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.text(text),
        );

        void expectDockState({required bool controlEnabled}) {
          final dock = tester.widget<ORSessionDock>(find.byType(ORSessionDock));
          ORDockItem item(String label) =>
              dock.items.singleWhere((i) => i.label == label);
          for (final label in [s.showAllWindows, s.showDesktop, s.keyboard]) {
            expect(
              item(label).onTap,
              controlEnabled ? isNotNull : isNull,
              reason: 'dock $label controlEnabled=$controlEnabled',
            );
            expect(
              _opacityOf(tester, dockLabel(label)),
              controlEnabled ? 1.0 : OROpacity.disabled,
              reason: 'dock $label opacity',
            );
          }
          for (final label in [s.operations, s.hideToolbar]) {
            expect(item(label).onTap, isNotNull);
            expect(_opacityOf(tester, dockLabel(label)), 1.0);
          }
        }

        // Verify waiting-for-auth dock state and zero side-effects on disabled taps.
        expectDockState(controlEnabled: false);
        for (final label in [s.showAllWindows, s.showDesktop, s.keyboard]) {
          await tester.tap(dockLabel(label));
          await tester.pump();
        }
        expect(inputs, isEmpty);
        expect(find.byKey(sessionHintKey), findsNothing);

        // Open side panel via 操作.
        await tester.tap(dockLabel(s.operations));
        await tester.pumpAndSettle();

        Future<void> scrollPanel(String panelName, Finder target) async {
          final panel = find.byKey(ValueKey('session-panel-$panelName'));
          final scrollable = find.descendant(
            of: panel,
            matching: find.byWidgetPredicate(
              (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
            ),
          );
          await tester.scrollUntilVisible(
            target,
            80,
            scrollable: scrollable.first,
          );
          await tester.pumpAndSettle();
        }

        Future<void> openSubPanel(String label) async {
          final controlsScroll = find.descendant(
            of: find.byKey(const ValueKey('session-panel-controls')),
            matching: find.byWidgetPredicate(
              (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
            ),
          );
          await tester.drag(controlsScroll.first, const Offset(0, 600));
          await tester.pumpAndSettle();
          final target = find.descendant(
            of: find.byKey(const ValueKey('session-panel-controls')),
            matching: find.text(label),
          );
          await scrollPanel('controls', target);
          await tester.tap(target);
          await tester.pumpAndSettle();
        }

        Future<void> backToControls() async {
          await tester.tap(find.byTooltip(s.back));
          await tester.pumpAndSettle();
        }

        void expectRowDisabled(Finder textFinder) {
          expect(
            find.ancestor(of: textFinder, matching: find.byType(ORPressable)),
            findsNothing,
          );
          expect(_opacityOf(tester, textFinder), OROpacity.disabled);
        }

        void expectRowEnabled(Finder textFinder) {
          expect(
            find.ancestor(of: textFinder, matching: find.byType(ORPressable)),
            findsOneWidget,
          );
          expect(_opacityOf(tester, textFinder), 1.0);
        }

        Future<void> scrollControlsToTop() async {
          final controlsScroll = find.descendant(
            of: find.byKey(const ValueKey('session-panel-controls')),
            matching: find.byWidgetPredicate(
              (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
            ),
          );
          await tester.drag(controlsScroll.first, const Offset(0, 600));
          await tester.pumpAndSettle();
        }

        Future<void> scrollActionTiles(Finder target) async {
          final horizontal = find.descendant(
            of: find.byKey(const ValueKey('session-panel-controls')),
            matching: find.byWidgetPredicate(
              (w) => w is Scrollable && w.axisDirection == AxisDirection.right,
            ),
          );
          await tester.scrollUntilVisible(
            target,
            80,
            scrollable: horizontal.first,
          );
          await tester.pumpAndSettle();
        }

        Future<void> verifyAllPanelsDisabled({bool hasMicTile = false}) async {
          await scrollControlsToTop();
          final horizontal = find.descendant(
            of: find.byKey(const ValueKey('session-panel-controls')),
            matching: find.byWidgetPredicate(
              (w) => w is Scrollable && w.axisDirection == AxisDirection.right,
            ),
          );
          await tester.drag(horizontal.first, const Offset(400, 0));
          await tester.pumpAndSettle();
          // Controls main panel: viewing tiles stay enabled.
          // Phones show "rotate screen"; a tablet-sized test display shows
          // "switch screen" in the same slot (see locksPortraitOutsideSession).
          final rotateOrSwitch = find
                  .widgetWithText(ORActionTile, s.rotateScreen)
                  .evaluate()
                  .isNotEmpty
              ? s.rotateScreen
              : s.switchScreen;
          for (final label in [
            s.exitRemote,
            rotateOrSwitch,
            s.sound,
            s.viewOnly,
            s.screenshot,
          ]) {
            final tile = find.widgetWithText(ORActionTile, label);
            await scrollActionTiles(tile);
            expect(tester.widget<ORActionTile>(tile).onTap, isNotNull);
          }
          if (hasMicTile) {
            await tester.drag(horizontal.first, const Offset(400, 0));
            await tester.pumpAndSettle();
            final micTile = find.widgetWithText(ORActionTile, s.microphone);
            await scrollActionTiles(micTile);
            expect(tester.widget<ORActionTile>(micTile).onTap, isNull);
            expect(
              _opacityOf(
                tester,
                find.descendant(of: micTile, matching: find.text(s.microphone)),
              ),
              OROpacity.disabled,
            );
            final micBefore = micStates.length;
            await tester.tap(micTile);
            await tester.pump();
            expect(micStates, hasLength(micBefore));
          }

          // 虚拟键位 dimmed & ignores tap.
          final vkRow = find.text(s.vkTitle);
          await scrollPanel('controls', vkRow);
          expectRowDisabled(vkRow);
          await tester.tap(vkRow);
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('vk-library-page')), findsNothing);

          // 屏幕触控/鼠标指针 & 主控端绘制/被控端显示 visible, dimmed & ignore tap.
          final touchSeg = find.byWidgetPredicate(
            (w) =>
                w is ORSegmented<bool> &&
                w.segments.any((seg) => seg.label == s.screenTouch),
          );
          final cursorSeg = find.byWidgetPredicate(
            (w) =>
                w is ORSegmented<bool> &&
                w.segments.any((seg) => seg.label == s.cursorOnController),
          );
          await scrollPanel('controls', cursorSeg);
          expect(tester.widget<ORSegmented<bool>>(touchSeg).onChanged, isNull);
          expect(tester.widget<ORSegmented<bool>>(cursorSeg).onChanged, isNull);
          expect(_opacityOf(tester, find.text(s.screenTouch)), OROpacity.disabled);
          expect(
            _opacityOf(tester, find.text(s.cursorOnController)),
            OROpacity.disabled,
          );
          final touchBefore = tester.widget<ORSegmented<bool>>(touchSeg).value;
          await tester.tap(find.text(s.screenTouch));
          await tester.pump();
          expect(tester.widget<ORSegmented<bool>>(touchSeg).value, touchBefore);

          // Display panel: formerly hidden actions are visible but dimmed & ignore taps.
          await openSubPanel(s.sessionDisplays);
          final makePrimary = find.text(s.setPrimaryDisplayShort);
          await scrollPanel('display', makePrimary);
          final makePrimaryBtn = find.ancestor(
            of: makePrimary,
            matching: find.byType(ORButton),
          );
          expect(tester.widget<ORButton>(makePrimaryBtn).onPressed, isNull);
          expect(_opacityOf(tester, makePrimary), OROpacity.disabled);
          final closeVirtual = find.byTooltip(s.closeVirtualDisplay);
          final closeIconBtn = find.ancestor(
            of: closeVirtual,
            matching: find.byType(ORIconButton),
          );
          expect(tester.widget<ORIconButton>(closeIconBtn).onPressed, isNull);
          expect(
            _opacityOf(
              tester,
              find.descendant(
                of: closeIconBtn,
                matching: find.byIcon(Icons.close_rounded),
              ),
            ),
            OROpacity.disabled,
          );

          final cmdBeforeDisplay = commands.length;
          await tester.tap(makePrimary);
          await tester.tap(closeVirtual);
          await tester.pump();

          final addVirtual = find.text(s.addVirtualDisplay);
          await scrollPanel('display', addVirtual);
          expectRowDisabled(addVirtual);
          await tester.tap(addVirtual);

          expect(find.text('跟随本机'), findsNothing);
          expect(find.text('Match this device'), findsNothing);

          final desktopRes = find.text(s.desktopResolution);
          await scrollPanel('display', desktopRes);
          expectRowDisabled(desktopRes);
          await tester.tap(desktopRes);

          final refreshRate = find.text(s.displayRefreshRate);
          await scrollPanel('display', refreshRate);
          expectRowDisabled(refreshRate);
          await tester.tap(refreshRate);
          await tester.pump();
          expect(commands, hasLength(cmdBeforeDisplay));
          expect(
            find.byKey(const ValueKey('session-panel-display')),
            findsOneWidget,
          );
          await backToControls();

          // Security panel: auto-unlock & two-factor visible but dimmed; privacy/lock/mute/clipboard dimmed.
          await openSubPanel(s.security);
          final autoUnlock = find.text(s.autoUnlock);
          await scrollPanel('security', autoUnlock);
          expectRowDisabled(autoUnlock);
          await tester.tap(autoUnlock);
          await tester.pump();
          expect(find.byType(ORDialog), findsNothing);

          final twoFactor = find.text(s.twoFactor);
          expectRowDisabled(twoFactor);
          await tester.tap(twoFactor);
          await tester.pump();
          expect(find.byType(ORDialog), findsNothing);

          final privacySeg = find.byWidgetPredicate(
            (w) =>
                w is ORSegmented<String> &&
                w.segments.any((seg) => seg.label == s.blackScreen),
          );
          await scrollPanel('security', privacySeg);
          expect(
            tester.widget<ORSegmented<String>>(privacySeg).onChanged,
            isNull,
          );
          expect(
            _opacityOf(tester, find.text(s.privacyModeMenu)),
            OROpacity.disabled,
          );
          expect(_opacityOf(tester, find.text(s.blackScreen)), OROpacity.disabled);

          final cmdBeforeSec = commands.length;
          for (final label in [
            s.blackScreen,
            s.sessionLockOnExit,
            s.muteRunning,
            s.sessionRestoreSoundOnExit,
            s.syncClipboard,
          ]) {
            final item = find.text(label);
            await scrollPanel('security', item);
            if (label != s.blackScreen) expectRowDisabled(item);
            await tester.tap(item);
            await tester.pump();
          }
          expect(commands, hasLength(cmdBeforeSec));
          expect(clipboardRequests, isEmpty);
          await backToControls();

          // Peripherals panel: forward hardware, mic, add mic to toolbar all dimmed.
          await openSubPanel(s.peripherals);
          final micBefore = micStates.length;
          for (final label in [
            s.forwardHardware,
            s.microphone,
            s.addMicrophoneToToolbar,
          ]) {
            final item = find.text(label);
            await scrollPanel('peripherals', item);
            expectRowDisabled(item);
            await tester.tap(item);
            await tester.pump();
          }
          expect(micStates, hasLength(micBefore));
          await backToControls();

          // More panel: 文件传输 dimmed; 网络状态 / 使用安全中转连接 / 高级选项 enabled.
          await openSubPanel(s.more);
          final fileTransfer = find.text(s.fileTransfer);
          expectRowDisabled(fileTransfer);
          final filesBefore = filesCalls;
          await tester.tap(fileTransfer);
          await tester.pump();
          expect(filesCalls, filesBefore);
          expectRowEnabled(find.text(s.networkStatus));
          expectRowEnabled(find.text(s.relay));
          await scrollPanel('more', find.text(s.advancedSession));
          expectRowEnabled(find.text(s.advancedSession));
          await backToControls();

          // System panel: 立即锁定桌面 / 重启 / 关机 all dimmed & ignore taps.
          await openSubPanel(s.systemActions);
          final inputsBeforeSys = inputs.length;
          final restartBefore = restartCalls;
          final shutdownBefore = shutdownCalls;
          for (final label in [
            s.lockDesktop,
            s.restartDevice,
            s.shutdownDevice,
          ]) {
            final item = find.text(label);
            expectRowDisabled(item);
            await tester.tap(item);
            await tester.pump();
          }
          expect(inputs, hasLength(inputsBeforeSys));
          expect(restartCalls, restartBefore);
          expect(shutdownCalls, shutdownBefore);
          await backToControls();
        }

        // 1) Waiting-for-auth: all control buttons dimmed & ignore taps.
        await verifyAllPanelsDisabled();

        // 2) Grant control: all control buttons immediately become enabled!
        await sendEvent({
          'kind': 'accepted',
          'mode': 'control',
          'clipboard': true,
        });
        await tester.pumpAndSettle();

        expectDockState(controlEnabled: true);
        await scrollPanel('controls', find.text(s.vkTitle));
        expectRowEnabled(find.text(s.vkTitle));
        final touchSeg = find.byWidgetPredicate(
          (w) =>
              w is ORSegmented<bool> &&
              w.segments.any((seg) => seg.label == s.screenTouch),
        );
        final cursorSeg = find.byWidgetPredicate(
          (w) =>
              w is ORSegmented<bool> &&
              w.segments.any((seg) => seg.label == s.cursorOnController),
        );
        await scrollPanel('controls', cursorSeg);
        expect(tester.widget<ORSegmented<bool>>(touchSeg).onChanged, isNotNull);
        expect(
          tester.widget<ORSegmented<bool>>(cursorSeg).onChanged,
          isNotNull,
        );

        // Pin microphone to toolbar while control is enabled so we also test the mic ORActionTile in view-only.
        await openSubPanel(s.peripherals);
        expectRowEnabled(find.text(s.forwardHardware));
        expectRowEnabled(find.text(s.microphone));
        expectRowEnabled(find.text(s.addMicrophoneToToolbar));
        await tester.tap(find.text(s.addMicrophoneToToolbar));
        await tester.pumpAndSettle();
        await backToControls();

        // Scroll back to top of controls panel and verify toolbar mic tile is enabled.
        await scrollControlsToTop();
        final micTile = find.widgetWithText(ORActionTile, s.microphone);
        expect(tester.widget<ORActionTile>(micTile).onTap, isNotNull);

        // Verify system actions & file transfer enabled and fire callbacks when control is active.
        await openSubPanel(s.more);
        expectRowEnabled(find.text(s.fileTransfer));
        await tester.tap(find.text(s.fileTransfer));
        await tester.pump();
        expect(filesCalls, 1);
        await backToControls();

        await openSubPanel(s.systemActions);
        expectRowEnabled(find.text(s.lockDesktop));
        expectRowEnabled(find.text(s.restartDevice));
        expectRowEnabled(find.text(s.shutdownDevice));
        await tester.tap(find.text(s.lockDesktop));
        await tester.tap(find.text(s.restartDevice));
        await tester.tap(find.text(s.shutdownDevice));
        await tester.pump();
        expect(inputs.any((i) => i['kind'] == 'lock-now'), isTrue);
        expect(restartCalls, 1);
        expect(shutdownCalls, 1);
        await backToControls();

        // Verify dock combos & keyboard work in control mode.
        inputs.clear();
        await tester.tap(dockLabel(s.showAllWindows));
        await tester.pump();
        expect(inputs.any((i) => i['kind'] == 'key'), isTrue);
        inputs.clear();
        await tester.tap(dockLabel(s.keyboard));
        await tester.pump();
        expect(
          tester
              .widget<ORSessionDock>(find.byType(ORSessionDock))
              .items
              .singleWhere((i) => i.label == s.keyboard)
              .active,
          isTrue,
        );

        // 3) Toggle viewOnly ON locally: immediately dims everything & dismisses keyboard focus!
        await scrollControlsToTop();
        final viewOnlyTile = find.widgetWithText(ORActionTile, s.viewOnly);
        await scrollActionTiles(viewOnlyTile);
        await tester.tap(viewOnlyTile);
        await tester.pumpAndSettle();

        expectDockState(controlEnabled: false);
        expect(
          tester
              .widget<ORSessionDock>(find.byType(ORSessionDock))
              .items
              .singleWhere((i) => i.label == s.keyboard)
              .active,
          isFalse,
        );
        inputs.clear();
        for (final label in [s.showAllWindows, s.showDesktop, s.keyboard]) {
          await tester.tap(dockLabel(label));
          await tester.pump();
        }
        expect(inputs, isEmpty);
        expect(find.byKey(sessionHintKey), findsNothing);

        await verifyAllPanelsDisabled(hasMicTile: true);

        // Verify viewing actions STILL work in view-only mode: display switch.
        await openSubPanel(s.sessionDisplays);
        final switchDisplay = find.byKey(
          const ValueKey('remote-display-virtual-1'),
        );
        await scrollPanel('display', switchDisplay);
        final cmdBeforeSwitch = commands.length;
        await tester.tap(
          find.descendant(
            of: switchDisplay,
            matching: find.textContaining('Virtual 1'),
          ),
        );
        await tester.pump();
        expect(commands.length, cmdBeforeSwitch + 1);
        expect(commands.last['kind'], 'display-set');
        await backToControls();

        // Toggle viewOnly OFF locally: immediately restores all control buttons!
        await scrollControlsToTop();
        await scrollActionTiles(viewOnlyTile);
        await tester.tap(viewOnlyTile);
        await tester.pumpAndSettle();
        expectDockState(controlEnabled: true);
        final horizontal = find.descendant(
          of: find.byKey(const ValueKey('session-panel-controls')),
          matching: find.byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.right,
          ),
        );
        await tester.drag(horizontal.first, const Offset(400, 0));
        await tester.pumpAndSettle();
        expect(tester.widget<ORActionTile>(micTile).onTap, isNotNull);
        await scrollPanel('controls', find.text(s.vkTitle));
        expectRowEnabled(find.text(s.vkTitle));

        await tester.pumpWidget(const SizedBox.shrink());
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '${platform.name} portrait dock and bottom sheet upgrade from view mode to control restores buttons immediately',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        const remote = MethodChannel('openremote_native/remote');
        final messenger = tester.binding.defaultBinaryMessenger;
        var viewerSeq = 0;
        final inputs = <Map<Object?, Object?>>[];
        var restartCalls = 0;

        messenger.setMockMethodCallHandler(remote, (call) async {
          final args = (call.arguments as Map?) ?? const {};
          switch (call.method) {
            case 'viewerStart':
              viewerSeq++;
              return {'id': 'pv-$viewerSeq', 'textureId': viewerSeq};
            case 'viewerInput':
              inputs.add(Map<Object?, Object?>.from(args['input'] as Map));
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(remote, null));

        Future<void> sendEvent(int viewer, Map<String, Object?> value) async {
          await messenger.handlePlatformMessage(
            remote.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('viewerEvent', {'id': 'pv-$viewer', 'event': value}),
            ),
            (_) {},
          );
          await tester.pump();
        }

        await tester.pumpWidget(
          _zhApp(
            PhoneSessionPage(
              deviceName: 'Office PC',
              viewOnly: true,
              remote: const RemoteTarget(
                server: 'https://remote.example.com',
                token: 'tok',
                source: 'phone',
                target: 'pc-1',
                mode: 'view',
                platform: 'windows',
              ),
              onRestart: (_) async => restartCalls++,
            ),
          ),
        );
        await tester.pump();
        final s = S.of(tester.element(find.byType(PhoneSessionPage)));
        await sendEvent(1, {'kind': 'accepted', 'mode': 'view'});
        await sendEvent(1, {'kind': 'video-size', 'width': 1920, 'height': 1080});
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();

        Finder dockLabel(String text) => find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.text(text),
        );

        // Portrait dock: control buttons dimmed & ignore tap without toast.
        var dock = tester.widget<ORSessionDock>(find.byType(ORSessionDock));
        expect(dock.axis, Axis.horizontal);
        for (final label in [s.showAllWindows, s.showDesktop, s.keyboard]) {
          expect(
            dock.items.singleWhere((i) => i.label == label).onTap,
            isNull,
          );
          expect(_opacityOf(tester, dockLabel(label)), OROpacity.disabled);
          await tester.tap(dockLabel(label));
          await tester.pump();
        }
        expect(inputs, isEmpty);
        expect(find.byKey(sessionHintKey), findsNothing);

        // Open bottom sheet and verify view-only dimming, then tap 仅观看 to upgrade to control.
        await tester.tap(dockLabel(s.operations));
        await tester.pumpAndSettle();
        expect(
          find.ancestor(
            of: find.text(s.vkTitle),
            matching: find.byType(ORPressable),
          ),
          findsNothing,
        );
        expect(
          _opacityOf(tester, find.text(s.cursorOnController)),
          OROpacity.disabled,
        );

        await tester.tap(find.widgetWithText(ORActionTile, s.viewOnly));
        await tester.pump();
        await tester.pump();

        // While waiting for host approval during upgrade, dock buttons remain dimmed.
        await sendEvent(2, {'kind': 'state', 'state': 'waiting'});
        dock = tester.widget<ORSessionDock>(find.byType(ORSessionDock));
        for (final label in [s.showAllWindows, s.showDesktop, s.keyboard]) {
          expect(
            dock.items.singleWhere((i) => i.label == label).onTap,
            isNull,
          );
        }

        // Control granted + frame arrives: dock & bottom sheet controls immediately recover.
        await sendEvent(2, {'kind': 'accepted', 'mode': 'control'});
        await sendEvent(2, {'kind': 'video-size', 'width': 1920, 'height': 1080});
        await tester.pumpAndSettle();

        dock = tester.widget<ORSessionDock>(find.byType(ORSessionDock));
        for (final label in [s.showAllWindows, s.showDesktop, s.keyboard]) {
          expect(
            dock.items.singleWhere((i) => i.label == label).onTap,
            isNotNull,
          );
          expect(_opacityOf(tester, dockLabel(label)), 1.0);
        }
        inputs.clear();
        await tester.tap(dockLabel(s.showDesktop));
        await tester.pump();
        expect(inputs.any((i) => i['kind'] == 'key'), isTrue);

        await tester.tap(dockLabel(s.operations));
        await tester.pumpAndSettle();
        expect(
          find.ancestor(
            of: find.text(s.vkTitle),
            matching: find.byType(ORPressable),
          ),
          findsOneWidget,
        );
        final controlsPanel = find.byKey(
          const ValueKey('session-panel-controls'),
        );
        final systemItem = find.descendant(
          of: controlsPanel,
          matching: find.text(s.systemActions),
        );
        await tester.scrollUntilVisible(
          systemItem,
          80,
          scrollable: find
              .descendant(
                of: controlsPanel,
                matching: find.byWidgetPredicate(
                  (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
                ),
              )
              .first,
        );
        await tester.tap(systemItem);
        await tester.pumpAndSettle();
        await tester.tap(find.text(s.restartDevice));
        await tester.pump();
        expect(restartCalls, 1);

        await tester.pumpWidget(const SizedBox.shrink());
        expect(tester.takeException(), isNull);
      },
    );
  }
}
