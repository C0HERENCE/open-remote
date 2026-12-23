// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_app/pages/session/session_hint.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('tablet dock and controls fit both orientations', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1366, 1024);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ORTheme.build(brightness: Brightness.dark),
        home: const PhoneSessionPage(deviceName: 'Mac', openOperations: true),
      ),
    );
    await tester.pumpAndSettle();
    final dock = find.byType(ORSessionDock);
    expect(tester.getSize(dock).width, 68);
    expect(tester.getSize(dock).height, lessThanOrEqualTo(360));
    expect(tester.getCenter(dock).dy, 512);
    for (final size in const [Size(1366, 1024), Size(1024, 1366)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      final side = find.byKey(const ValueKey('operations-side'));
      if (size.width > size.height) {
        expect(tester.getSize(side).width, 360);
      } else {
        expect(side, findsNothing); // Portrait opens it from the bottom.
      }
      expect(tester.takeException(), isNull);
    }
    expect(tester.getSize(find.descendant(of: dock, matching: find.byType(Row)).first).width, 520);
  });

  testWidgets('mobile mouse input reaches the last row and column', (tester) async {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(740, 325);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const remote = MethodChannel('openremote_native/remote');
    final messenger = tester.binding.defaultBinaryMessenger;
    final moves = <Map<Object?, Object?>>[];
    messenger.setMockMethodCallHandler(remote, (call) async {
      if (call.method == 'viewerStart') {
        return {'id': 'mobile-edge', 'textureId': 1};
      }
      if (call.method == 'viewerInput') {
        final input = (call.arguments as Map)['input'] as Map<Object?, Object?>;
        if (input['kind'] == 'move') moves.add(input);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(remote, null));

    await tester.pumpWidget(MaterialApp(
      theme: ORTheme.build(brightness: Brightness.dark),
      home: const PhoneSessionPage(
        deviceName: 'Remote Mac',
        landscape: true,
        remote: RemoteTarget(
          server: 'https://remote.example.com',
          token: 'test',
          source: 'source',
          target: 'target',
          platform: 'macos',
        ),
      ),
    ));
    await tester.pump();
    for (final event in [
      {'kind': 'accepted', 'mode': 'control'},
      {'kind': 'video-size', 'width': 1920, 'height': 1080},
    ]) {
      await messenger.handlePlatformMessage(
        remote.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('viewerEvent', {'id': 'mobile-edge', 'event': event}),
        ),
        (_) {},
      );
      await tester.pump();
    }
    await tester.pump(const Duration(seconds: 1)); // let the session chrome animate in
    await tester.pumpAndSettle();

    final picture = tester.getRect(find.byType(Texture));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: picture.center);
    await mouse.moveTo(picture.bottomRight - const Offset(0.5, 0.5));
    expect(moves.last, {'kind': 'move', 'x': 1.0, 'y': 1.0});
    await tester.pump();
    final cursor = find.byKey(const ValueKey('local-cursor-overlay'));
    expect(picture.contains(tester.getTopLeft(cursor)), isTrue);

    await mouse.moveTo(picture.center);
    expect(moves.last, {'kind': 'move', 'x': 0.5, 'y': 0.5});
    await mouse.removePointer();

    await tester.dragFrom(
      Offset(picture.left + picture.width / 4, picture.top + 35),
      Offset(0, picture.height - 45),
    );
    expect(moves.last, {'kind': 'move', 'x': 0.5, 'y': 1.0});
    await tester.pumpAndSettle();
    expect(picture.contains(tester.getTopLeft(cursor)), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('mobile colour controls report their status on ${platform.name}', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final landscape = platform == TargetPlatform.android;
      tester.view.physicalSize = landscape
          ? const Size(780, 360)
          : const Size(430, 930);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      const remote = MethodChannel('openremote_native/remote');
      final messenger = tester.binding.defaultBinaryMessenger;
      final codecCommands = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(remote, (call) async {
        if (call.method == 'viewerStart') {
          return {'id': 'mobile-colour', 'textureId': 1};
        }
        if (call.method == 'viewerQuality') {
          final command = (call.arguments as Map)['command'] as Map;
          if (command['kind'] == 'video-codec-set') {
            codecCommands.add(Map<Object?, Object?>.from(command));
          }
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(remote, null));

      Future<void> event(Map<String, Object?> value) async {
        await messenger.handlePlatformMessage(
          remote.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('viewerEvent', {'id': 'mobile-colour', 'event': value}),
          ),
          (_) {},
        );
        await tester.pump();
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: ORTheme.build(brightness: Brightness.dark),
          home: PhoneSessionPage(
            deviceName: landscape ? 'Remote Mac' : 'Remote Windows',
            landscape: landscape,
            remote: RemoteTarget(
              server: 'https://remote.example.com',
              token: 'test',
              source: 'source',
              target: 'target',
              platform: landscape ? 'macos' : 'windows',
            ),
          ),
        ),
      );
      await tester.pump();
      await event({'kind': 'accepted', 'mode': 'control'});
      await event({'kind': 'video-size', 'width': 1920, 'height': 1080});
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();

      final options = [
        {'codec': 'h265', 'hardware': true},
        {'codec': 'h265-hdr', 'hardware': true},
        if (platform == TargetPlatform.iOS)
          {'codec': 'h265-444', 'hardware': true},
      ];
      await event({
        'kind': 'codec-options',
        'codec': 'h265',
        'codecs': options,
        if (platform == TargetPlatform.android) 'trueColorHardware': false,
      });
      await tester.tap(find.descendant(
        of: find.byType(ORSessionDock),
        matching: find.text('Controls'),
      ));
      await tester.pumpAndSettle();
      final controls = find.byKey(const ValueKey('session-panel-controls'));
      final displayButton = find.text('Quality');
      await tester.scrollUntilVisible(
        displayButton.hitTestable(),
        110,
        scrollable: find.descendant(
          of: controls,
          matching: find.byType(Scrollable),
        ).first,
      );
      await tester.tap(displayButton);
      await tester.pumpAndSettle();

      final display = find.byKey(const ValueKey('session-panel-stream'));
      final displayScroll = find.descendant(of: display, matching: find.byType(Scrollable));
      Finder inPanel(String text) => find.descendant(of: display, matching: find.text(text));
      final trueColor = inPanel('True colour 4:4:4');
      final colorRow = find.byKey(const ValueKey('phone-true-color-row'));
      Finder inColorRow(String message) =>
          find.descendant(of: colorRow, matching: find.text(message));
      final toast = find.byKey(sessionHintKey);
      void expectTopToast(String message) {
        expect(find.descendant(of: toast, matching: find.text(message)), findsOneWidget);
        expect(find.descendant(of: find.byType(PhoneSessionPage), matching: toast), findsNothing);
        expect(
          tester.allWidgets.toList().indexOf(tester.widget(toast)),
          greaterThan(tester.allWidgets.toList().indexOf(tester.widget(display))),
        );
      }
      await tester.scrollUntilVisible(trueColor.hitTestable(), 110, scrollable: displayScroll);
      if (platform == TargetPlatform.android) {
        expect(
          inPanel(
            'This Android device did not pass the H.265 4:4:4 hardware decoding check',
          ),
          findsOneWidget,
        );
        await tester.tap(trueColor);
        await tester.pump();
        expect(codecCommands, isEmpty);
        expectTopToast(
          'This Android device did not pass the H.265 4:4:4 hardware decoding check',
        );
        await tester.pump(const Duration(seconds: 2));

        await event({
          'kind': 'codec-options',
          'codec': 'h265',
          'codecs': options,
          'trueColorHardware': true,
        });
        const macReason = 'The host Mac does not provide H.265 4:4:4 hardware encoding';
        expect(inColorRow(macReason), findsOneWidget);
        await tester.tap(trueColor);
        await tester.pump();
        expect(codecCommands, isEmpty);
        expectTopToast(macReason);
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(seconds: 5));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();

        options.add({'codec': 'h265-444', 'hardware': true});
        await event({'kind': 'codec-options', 'codec': 'h265', 'codecs': options});
      }

      await tester.tap(trueColor);
      await tester.pump();
      expect(codecCommands.single, containsPair('codec', 'h265-444'));
      expect(inColorRow('Switching colour mode…'), findsOneWidget);
      await event({
        'kind': 'codec-error',
        'id': 'previous-codec-request',
        'codec': 'h265',
        'error': '编码器切换超时',
      });
      expect(inColorRow('Switching colour mode…'), findsOneWidget);
      expect(toast, findsNothing);
      final colorCheck = find.descendant(
        of: colorRow,
        matching: find.byIcon(Icons.check_rounded),
      );
      expect(colorCheck, findsNothing);

      await event({
        'kind': 'codec-error',
        'id': codecCommands.single['id'],
        'codec': 'h265',
        'error': '编码器切换超时',
        'codecs': options,
      });
      const timeout = 'Timed out waiting for video in the selected colour mode';
      expect(inColorRow(timeout), findsOneWidget);
      expectTopToast(timeout);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(toast, findsNothing);
      expect(inColorRow(timeout), findsOneWidget);

      await tester.tap(trueColor);
      await tester.pump();
      expect(codecCommands, hasLength(2));
      await event({
        'kind': 'codec-applied',
        'id': codecCommands.last['id'],
        'codec': 'h265-444',
        'codecs': options,
      });
      expect(inPanel('Switching colour mode…'), findsNothing);
      expect(inColorRow(timeout), findsNothing);
      expect(colorCheck, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('mobile display and security panels send real session commands', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    const remote = MethodChannel('openremote_native/remote');
    const sessionWindow = MethodChannel('openremote/session_window');
    final messenger = tester.binding.defaultBinaryMessenger;
    final commands = <Map<Object?, Object?>>[];
    final inputs = <Map<Object?, Object?>>[];
    final micStates = <Object?>[];
    messenger.setMockMethodCallHandler(remote, (call) async {
      final args = call.arguments as Map;
      switch (call.method) {
        case 'viewerStart':
          return {'id': 'mobile-features', 'textureId': 1};
        case 'viewerQuality':
          commands.add(args['command'] as Map<Object?, Object?>);
        case 'viewerInput':
          inputs.add(args['input'] as Map<Object?, Object?>);
        case 'viewerMicrophone':
          micStates.add(args['enabled']);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(remote, null));
    messenger.setMockMethodCallHandler(sessionWindow, (call) async {
      if (call.method == 'requestMicrophone') return true;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(sessionWindow, null));
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(740, 325);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Future<void> mountSession() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ORTheme.build(brightness: Brightness.dark),
          home: const PhoneSessionPage(
            deviceName: 'Remote Mac',
            landscape: true,
            remote: RemoteTarget(
              server: 'https://remote.example.com',
              token: 'test',
              source: 'source',
              target: 'target',
              platform: 'macos',
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
    }

    await mountSession();
    Future<void> event(Map<String, Object?> value) async {
      await messenger.handlePlatformMessage(
        remote.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('viewerEvent', {'id': 'mobile-features', 'event': value}),
        ),
        (_) {},
      );
      await tester.pump();
    }

    await event({'kind': 'accepted', 'mode': 'control', 'clipboard': true});
    await event({'kind': 'microphone-available'});
    await event({'kind': 'channel', 'channel': 'clipboard-v2'});
    await event({'kind': 'video-size', 'width': 1920, 'height': 1080});
    await tester.pump(const Duration(seconds: 1)); // let the session chrome animate in
    const encoder = 'VT H.264 HW';
    const decoder = 'VideoToolbox hardware decoder, H.264, 10-bit, 1920 × 1080';
    const wideMode = '1920x1080@2';
    const compactMode = '1720x968@2';
    const modes = [
      {
        'id': wideMode,
        'width': 1920,
        'height': 1080,
        'pixelWidth': 3840,
        'pixelHeight': 2160,
        'refreshRates': [120000, 60000],
      },
      {
        'id': compactMode,
        'width': 1720,
        'height': 968,
        'pixelWidth': 3440,
        'pixelHeight': 1936,
        'refreshRates': [120000, 60000],
      },
    ];
    await event({
      'kind': 'quality-ready',
      'maxBitrate': 500000000,
      'videoFormat': true,
      'limitWidth': 7680,
      'limitHeight': 4320,
      'fps': 60,
      'encoder': encoder,
      'mode': wideMode,
      'modes': modes,
    });
    await event({'kind': 'decoder', 'decoder': decoder});
    await event({
      'kind': 'session-state',
      'session': {
        'supports': ['privacy', 'lock', 'lock-now', 'mute'],
        'privacy': 'off',
      },
    });
    await tester.tap(
      find.descendant(
        of: find.byType(ORSessionDock),
        matching: find.text('Controls'),
      ),
    );
    await tester.pumpAndSettle();
    final controls = find.byKey(const ValueKey('session-panel-controls'));
    await tester.drag(controls, const Offset(0, -300));
    await tester.pumpAndSettle();
    final stream = find.byKey(const ValueKey('session-panel-stream'));
    await tester.tap(find.descendant(of: controls, matching: find.text('Quality')));
    await tester.pumpAndSettle();
    expect(find.text('Stream frame rate'), findsNothing);
    await tester.tap(find.text('Resolution'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1280 × 720'));
    await tester.pumpAndSettle();
    final firstFormat = commands.singleWhere((c) => c['kind'] == 'video-format-set');
    expect(firstFormat, containsPair('fps', 60));
    expect(firstFormat, containsPair('limitWidth', 1280));
    expect(firstFormat, containsPair('limitHeight', 720));
    Future<void> applied(Map<Object?, Object?> command) => event({
      'kind': 'video-applied',
      'id': command['id'],
      'limitWidth': command['limitWidth'],
      'limitHeight': command['limitHeight'],
      'fps': command['fps'],
    });
    expect(firstFormat, containsPair('fixedSize', true));
    await applied(firstFormat);

    await tester.tap(find.text('Resolution'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1920 × 1080'));
    await tester.pumpAndSettle();
    final latestFormat = commands.last;
    expect(latestFormat, containsPair('kind', 'video-format-set'));
    expect(latestFormat, containsPair('limitWidth', 1920));
    expect(latestFormat, containsPair('fps', 60));
    expect(commands.where((c) => c['kind'] == 'quality-set'), isEmpty);
    await event({
      'kind': 'video-error',
      'id': latestFormat['id'],
      'error': '视频设置不可用或另一项切换正在进行',
    });
    expect(commands.last, latestFormat);
    await tester.pump(const Duration(milliseconds: 550));
    final retriedFormat = commands.last;
    expect(retriedFormat['id'], isNot(latestFormat['id']));
    await applied(retriedFormat);

    await tester.tap(find.text('Bitrate'));
    await tester.pumpAndSettle();
    final custom = find.text('Custom limit');
    final bitratePanel = find.byKey(const ValueKey('session-panel-bitrate'));
    await tester.scrollUntilVisible(
      custom.hitTestable(), 100,
      scrollable: find.descendant(of: bitratePanel, matching: find.byType(Scrollable)),
    );
    await tester.tap(custom);
    await tester.pumpAndSettle();
    await tester.tap(find.text('10 Mbps'));
    await tester.pumpAndSettle();
    expect(find.descendant(of: stream, matching: find.text('Custom limit 10 Mbps')), findsOneWidget);
    final bitrate = commands.singleWhere((c) => c['kind'] == 'quality-set');
    expect(bitrate['bitrate'], 10000000);
    expect(commands.where((c) => c['kind'] == 'video-format-set'), hasLength(3));
    await event({
      'kind': 'quality-applied',
      'id': bitrate['id'],
      'bitrate': 8000000,
    });
    expect(commands.where((c) => c['kind'] == 'quality-set'), hasLength(1));

    await tester.tap(find.text('Bitrate'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      custom.hitTestable(), 100,
      scrollable: find.descendant(of: bitratePanel, matching: find.byType(Scrollable)),
    );
    await tester.tap(custom);
    await tester.pumpAndSettle();
    final customPanel = find.byKey(const ValueKey('session-panel-customBitrate'));
    await tester.scrollUntilVisible(
      find.text('500 Mbps').hitTestable(), 140,
      scrollable: find.descendant(of: customPanel, matching: find.byType(Scrollable)),
    );
    await tester.tap(find.text('500 Mbps'));
    await tester.pumpAndSettle();
    final highBitrate = commands.last;
    expect(highBitrate['kind'], 'quality-set');
    expect(highBitrate['bitrate'], 500000000);
    await event({
      'kind': 'quality-applied',
      'id': highBitrate['id'],
      'bitrate': 500000000,
      'target': 16000000,
    });
    expect(commands.where((c) => c['kind'] == 'video-format-set'), hasLength(3));

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    final display = find.byKey(const ValueKey('session-panel-display'));
    final displayItem = find.descendant(of: controls, matching: find.text('Displays'));
    await tester.scrollUntilVisible(
      displayItem.hitTestable(), 80,
      scrollable: find.descendant(of: controls, matching: find.byType(Scrollable)).first,
    );
    await tester.tap(displayItem);
    await tester.pump();
    final displayEntry = tester.getTopLeft(display).dx;
    expect(displayEntry, greaterThan(tester.getTopLeft(controls).dx));
    await tester.pump(const Duration(milliseconds: 70));
    expect(tester.getTopLeft(display).dx, lessThan(displayEntry));
    await tester.pumpAndSettle();
    final displayScroll = find.descendant(
      of: display,
      matching: find.byType(Scrollable),
    );
    Future<void> reveal(Finder item) async {
      await tester.scrollUntilVisible(
        item.hitTestable(),
        80,
        scrollable: displayScroll,
      );
      await tester.pumpAndSettle();
    }

    final readingDisplays = find.text('Reading remote displays…');
    final addDisplay = find.text('Add virtual display');
    final addButton = find.ancestor(
      of: addDisplay,
      matching: find.byType(ORPressable),
    );
    final closeDisplay = find.byTooltip('Close virtual display');
    final progress = find.byType(ORLoading);
    await reveal(readingDisplays);
    expect(addDisplay, findsNothing);
    await tester.pump(const Duration(seconds: 8));
    expect(readingDisplays, findsNothing);
    expect(find.text('Remote displays unavailable'), findsOneWidget);

    const physical = {
      'id': '1',
      'name': 'Built-in',
      'width': 1920,
      'height': 1080,
      'refreshMilliHz': 120000,
    };
    var physicalMode = wideMode;
    var virtualPrimary = false;
    const virtual = {
      'id': 'virtual-1',
      'name': 'OpenRemote Virtual Display',
      'width': 1920,
      'height': 1080,
      'virtual': true,
      'canRemove': true,
      'canResize': true,
      'scales': [100, 125, 150, 175, 200],
      'recommendedScale': 100,
      'modeBackingScale': 2,
      'virtualModes': [
        {
          'width': 3840,
          'height': 2160,
          'refreshRates': [120000, 60000],
        },
        {
          'width': 5120,
          'height': 2880,
          'refreshRates': [240000, 60000],
        },
      ],
    };
    Future<void> displayList(
      String current, {
      bool hasVirtual = false,
      int capacity = 1,
      Map<String, int> timing = const {
        'width': 3840,
        'height': 2160,
        'refreshMilliHz': 120000,
      },
    }) => event({
      'kind': 'display-list',
      'current': current,
      'maxVirtual': capacity,
      'displays': [
        {
          ...physical,
          'modeId': physicalMode,
          'primary': !virtualPrimary,
          'canSetPrimary': hasVirtual,
        },
        if (hasVirtual)
          {
            ...virtual,
            'scale': 100,
            'currentMode': timing,
            'primary': virtualPrimary,
            'canSetPrimary': true,
          },
      ],
    });

    Finder checkmark(String id) => find.descendant(
      of: find.byKey(ValueKey('remote-display-$id')),
      matching: find.byIcon(Icons.check_rounded),
    );

    await displayList('1', capacity: 0);
    expect(readingDisplays, findsNothing);
    expect(find.text('Remote displays unavailable'), findsNothing);
    expect(find.text('System scaling'), findsNothing);
    expect(checkmark('1'), findsOneWidget);
    expect(addDisplay, findsNothing);
    expect(find.text('Make primary'), findsNothing);

    Finder inDisplay(String label) => find.descendant(of: display, matching: find.text(label));
    final resolution = inDisplay('Desktop resolution');
    final compact = find.text('3440 × 1936');
    await reveal(resolution);
    await tester.tap(resolution);
    await tester.pumpAndSettle();
    final resolutionPanel = find.byKey(const ValueKey('session-panel-resolution'));
    expect(find.descendant(
      of: resolutionPanel,
      matching: find.byIcon(Icons.chevron_right_rounded),
    ), findsNothing);
    Future<void> revealEditor(Finder item) async {
      await tester.ensureVisible(item);
      await tester.pumpAndSettle();
    }

    final slider = find.byKey(const ValueKey('physical-resolution-slider'));
    final applyPhysical = find.byKey(const ValueKey('physical-resolution-apply'));
    final beforePhysical = commands.length;
    await revealEditor(slider);
    await tester.tapAt(tester.getRect(slider).centerLeft + const Offset(4, 0));
    await tester.pumpAndSettle();
    expect(find.descendant(of: resolutionPanel, matching: compact), findsOneWidget);
    expect(commands, hasLength(beforePhysical));
    await revealEditor(applyPhysical);
    await tester.tap(applyPhysical);
    final physicalRequest = commands.last;
    expect(physicalRequest, containsPair('mode', '$compactMode@120000'));
    physicalMode = compactMode;
    await displayList('1', capacity: 0);
    await event({
      'kind': 'mode-applied', 'id': physicalRequest['id'], 'mode': compactMode, 'modes': modes,
    });
    await tester.pumpAndSettle();
    expect(compact, findsOneWidget);
    expect(inDisplay('120 Hz'), findsOneWidget);
    await reveal(resolution);
    await tester.tap(resolution);
    await tester.pumpAndSettle();
    expect(find.descendant(of: resolutionPanel, matching: compact), findsOneWidget);
    expect(tester.widget<ORSlider>(slider).value, 0);
    expect(tester.widget<ORButton>(applyPhysical).onPressed, isNull);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();

    await displayList('1');
    final applyVirtual = find.byKey(const ValueKey('virtual-display-apply'));
    Future<void> createDisplay() async {
      final before = commands.length;
      await reveal(addDisplay);
      await tester.tap(addDisplay);
      await tester.pumpAndSettle();
      final ratio = find.byKey(const ValueKey('ratio-preset-r16x9'));
      await revealEditor(ratio);
      await tester.tap(ratio);
      await tester.pumpAndSettle();
      final fullHD = find.widgetWithText(ORPressable, '1920 × 1080');
      await revealEditor(fullHD);
      await tester.tap(fullHD);
      await tester.pumpAndSettle();
      await revealEditor(applyVirtual);
      expect(commands, hasLength(before));
      await tester.tap(applyVirtual);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    await reveal(addDisplay);
    expect(find.text('Built-in'), findsOneWidget);
    await createDisplay();
    const displayError = 'The display does not support this mode';
    await event({
      'kind': 'display-error',
      'id': commands.last['id'],
      'error': displayError,
    });
    await tester.pump();
    final toast = find.byKey(sessionHintKey);
    expect(find.descendant(of: toast, matching: find.text(displayError)), findsOneWidget);
    expect(find.descendant(of: display, matching: find.text(displayError)), findsNothing);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.text(displayError), findsNothing);
    await createDisplay();
    final add = commands.last;
    expect(add, containsPair('kind', 'display-add'));
    expect(add, containsPair('width', 1920));
    expect(add, containsPair('height', 1080));
    expect(inputs.last, containsPair('kind', 'release'));
    expect(progress, findsOneWidget);
    expect(addButton, findsNothing);
    await event({
      'kind': 'display-waiting',
      'id': add['id'],
      'error': 'Waiting for the new picture',
      'retryable': true,
    });
    final retry = find.text('Retry');
    expect(find.descendant(of: toast, matching: retry), findsOneWidget);
    expect(find.descendant(of: display, matching: retry), findsNothing);
    await tester.tap(retry);
    expect(commands.last, {'kind': 'display-retry', 'id': add['id']});

    Future<void> confirm(
      Map<Object?, Object?> command,
      String target, {
      bool sameDisplay = false,
    }) async {
      await event({'kind': 'display-frame', 'id': command['id']});
      expect(commands.last, containsPair('kind', 'display-confirm'));
      expect(commands.last['id'], command['id']);
      expect(checkmark(target), sameDisplay ? findsOneWidget : findsNothing);
      await event({
        'kind': 'display-confirmed',
        'id': command['id'],
        'display': target,
      });
      expect(checkmark(target), findsOneWidget);
    }

    await displayList('virtual-1', hasVirtual: true);
    expect(checkmark('1'), findsOneWidget);
    await confirm(add, 'virtual-1');
    expect(progress, findsNothing);
    expect(addButton, findsNothing);

    final physicalDisplay = find.text('Built-in');
    final virtualDisplay = find.text('Virtual display 1');
    expect(find.descendant(
      of: find.byKey(const ValueKey('remote-display-1')),
      matching: find.text('Primary'),
    ), findsOneWidget);
    expect(find.descendant(
      of: find.byKey(const ValueKey('remote-display-virtual-1')),
      matching: find.text('Make primary'),
    ), findsOneWidget);
    expect(find.descendant(
      of: find.byKey(const ValueKey('remote-display-virtual-1')),
      matching: find.text('1920 × 1080'),
    ), findsNothing);
    await reveal(physicalDisplay);
    await tester.tap(physicalDisplay);
    await tester.pump();
    final selectPhysical = commands.last;
    expect(selectPhysical, containsPair('kind', 'display-set'));
    expect(selectPhysical, containsPair('display', '1'));
    expect(checkmark('virtual-1'), findsOneWidget);
    expect(progress, findsNothing);
    await displayList('1', hasVirtual: true);
    await confirm(selectPhysical, '1');

    final makePrimary = find.descendant(
      of: find.byKey(const ValueKey('remote-display-virtual-1')),
      matching: find.text('Make primary'),
    );
    await reveal(makePrimary);
    await tester.tap(makePrimary);
    await tester.pump();
    final selectVirtual = commands.last;
    expect(selectVirtual, containsPair('kind', 'display-set'));
    expect(selectVirtual, containsPair('display', 'virtual-1'));
    final closeButton = find.ancestor(
      of: closeDisplay,
      matching: find.byType(ORIconButton),
    );
    expect(tester.widget<ORIconButton>(closeButton).onPressed, isNull);
    expect(progress, findsNothing);
    await tester.pump(const Duration(milliseconds: 200));
    expect(progress, findsOneWidget);
    await displayList('virtual-1', hasVirtual: true);
    await confirm(selectVirtual, 'virtual-1');

    final changePrimary = commands.last;
    expect(changePrimary, containsPair('kind', 'display-primary'));
    expect(changePrimary, containsPair('display', 'virtual-1'));
    expect(inputs.last, containsPair('kind', 'release'));
    virtualPrimary = true;
    await displayList('virtual-1', hasVirtual: true);
    await confirm(changePrimary, 'virtual-1', sameDisplay: true);
    expect(find.text('Primary'), findsOneWidget);

    expect(inDisplay('System scaling'), findsNothing);
    await reveal(resolution);
    expect(inDisplay('3840 × 2160'), findsOneWidget);
    await tester.tap(resolution);
    await tester.pumpAndSettle();
    final beforeMode = commands.length;
    final fiveK = find.text('5120 × 2880');
    await revealEditor(fiveK);
    await tester.tap(fiveK);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.byKey(const ValueKey('virtual-preview-pixel-label'))).data,
        '5120 × 2880');
    expect(commands, hasLength(beforeMode));
    const adjustment = 'This resolution doesn’t support 120 Hz. Refresh rate adjusted to 60 Hz.';
    expect(find.text(adjustment), findsOneWidget);
    await revealEditor(applyVirtual);
    await tester.tap(applyVirtual);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final changeMode = commands.last;
    expect(changeMode, containsPair('kind', 'display-config'));
    expect(changeMode, containsPair('width', 5120));
    expect(changeMode, containsPair('height', 2880));
    expect(changeMode, containsPair('refreshMilliHz', 60000));
    expect(commands, hasLength(beforeMode + 1));
    expect(find.descendant(of: toast, matching: find.text(adjustment)), findsOneWidget);
    expect(changeMode, isNot(contains('fps')));

    await displayList(
      'virtual-1',
      hasVirtual: true,
      timing: {'width': 5120, 'height': 2880, 'refreshMilliHz': 60000},
    );
    await confirm(changeMode, 'virtual-1', sameDisplay: true);
    await tester.pumpAndSettle();
    expect(inDisplay('5120 × 2880'), findsOneWidget);
    final refresh = inDisplay('Refresh rate');
    await reveal(refresh);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(find.byIcon(Icons.check_rounded)).dy,
      closeTo(tester.getCenter(find.text('60 Hz')).dy, 1),
    );
    // Explicit refresh changes remain available after the automatic fallback.
    await tester.tap(find.text('240 Hz'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final manualRate = commands.last;
    expect(manualRate, containsPair('kind', 'display-config'));
    expect(manualRate, containsPair('refreshMilliHz', 240000));
    await displayList(
      'virtual-1',
      hasVirtual: true,
      timing: {'width': 5120, 'height': 2880, 'refreshMilliHz': 240000},
    );
    await confirm(manualRate, 'virtual-1', sameDisplay: true);
    await tester.pumpAndSettle();
    await reveal(refresh);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(find.byIcon(Icons.check_rounded)).dy,
      closeTo(tester.getCenter(find.text('240 Hz')).dy, 1),
    );
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await reveal(closeDisplay);
    await tester.tap(closeDisplay);
    await tester.pump();
    final remove = commands.last;
    expect(remove, containsPair('kind', 'display-remove'));
    expect(remove, containsPair('display', 'virtual-1'));
    expect(inputs.last, containsPair('kind', 'release'));
    virtualPrimary = false;
    await displayList('1');
    await confirm(remove, '1');
    expect(virtualDisplay, findsNothing);
    expect(closeDisplay, findsNothing);
    expect(addButton, findsOneWidget);

    await tester.tap(find.byTooltip('Back'));
    await tester.pump();
    final displayExit = tester.getTopLeft(display).dx;
    final controlsEntry = tester.getTopLeft(controls).dx;
    expect(controlsEntry, lessThan(displayExit));
    await tester.pump(const Duration(milliseconds: 70));
    expect(tester.getTopLeft(display).dx, greaterThan(displayExit));
    expect(tester.getTopLeft(controls).dx, greaterThan(controlsEntry));
    await tester.pumpAndSettle();
    expect(display, findsNothing);
    await tester.drag(controls, const Offset(0, -300));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: controls, matching: find.text('Security')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Lock remote on exit'));
    await tester.pumpAndSettle();
    final updated = commands.lastWhere(
      (command) => command['kind'] == 'session-set',
    );
    expect(updated['session'], containsPair('lockOnEnd', true));
    final clipboard = find.text('Sync clipboard');
    final security = find.byKey(const ValueKey('session-panel-security'));
    await tester.scrollUntilVisible(
      clipboard.hitTestable(),
      100,
      scrollable: find.descendant(
        of: security,
        matching: find.byType(Scrollable),
      ),
    );
    final clipboardRow = find.ancestor(
      of: clipboard,
      matching: find.byType(ORPressable),
    );
    expect(tester.widget<ORPressable>(clipboardRow).onTap, isNotNull);
    final securityRest = tester.getTopLeft(security).dx;
    await tester.tap(find.byTooltip('Close'));
    await tester.pump();
    expect(tester.getTopLeft(security).dx, securityRest);
    await tester.pump(const Duration(milliseconds: 70));
    expect(tester.getTopLeft(security).dx, greaterThan(securityRest));
    await tester.pumpAndSettle();
    expect(security.hitTestable(), findsNothing);
    expect(controls.hitTestable(), findsOneWidget);

    Future<void> openControl(String label) async {
      final item = find.descendant(of: controls, matching: find.text(label));
      await tester.scrollUntilVisible(
        item.hitTestable(),
        80,
        scrollable: find.descendant(
          of: controls,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Scrollable && widget.axisDirection == AxisDirection.down,
          ),
        ),
      );
      await tester.tap(item.hitTestable());
      await tester.pumpAndSettle();
    }

    await event({'kind': 'frame-stats', 'captureMs': 12.3, 'captureSource': 'dxgi', 'encodeMs': 4});
    await openControl('More');
    final more = find.byKey(const ValueKey('session-panel-more'));
    await tester.tap(
      find.descendant(of: more, matching: find.text('Network status')),
    );
    await tester.pumpAndSettle();
    final network = find.byKey(const ValueKey('session-panel-network'));
    expect(find.descendant(of: network, matching: find.text('Frame latency')), findsOneWidget);
    expect(find.descendant(of: network, matching: find.text('capture ')), findsNothing);
    expect(find.descendant(of: network, matching: find.text('12.3 ms (DXGI)')), findsNothing);
    final encodingValue = find.text(encoder);
    final decodingValue = find.text(decoder);
    await tester.scrollUntilVisible(
      decodingValue.hitTestable(),
      100,
      scrollable: find.descendant(
        of: network,
        matching: find.byType(Scrollable),
      ),
    );
    expect(
      tester.renderObject<RenderParagraph>(encodingValue).didExceedMaxLines,
      isFalse,
    );
    expect(
      tester.renderObject<RenderParagraph>(decodingValue).didExceedMaxLines,
      isFalse,
    );
    expect(
      tester.getSize(decodingValue).height,
      greaterThan(tester.getSize(encodingValue).height),
    );
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(more.hitTestable(), findsOneWidget);
    expect(network, findsNothing);

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await openControl('Peripherals');
    expect(find.text('Add to toolbar'), findsOneWidget);
    final mic = find.text('Microphone');
    await tester.tap(mic);
    await tester.pumpAndSettle();
    expect(micStates, [true]);
    await event({'kind': 'microphone-setup'});
    expect(
      find.text(
        'Confirm the virtual microphone installation on the remote Mac.',
      ),
      findsOneWidget,
    );
    await tester.tap(mic);
    expect(micStates, [true]);
    await event({'kind': 'microphone-state', 'enabled': true});
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Confirm the virtual microphone installation on the remote Mac.',
      ),
      findsNothing,
    );
    await tester.tap(mic);
    await tester.pumpAndSettle();
    expect(micStates, [true, false]);
    await tester.tap(find.text('Add to toolbar'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    final micTile = find.widgetWithText(ORActionTile, 'Microphone');
    await tester.ensureVisible(micTile);
    await tester.pumpAndSettle();
    expect(tester.widget<ORActionTile>(micTile).active, isFalse);
    await tester.tap(micTile);
    await tester.pumpAndSettle();
    expect(micStates, [true, false, true]);
    expect(tester.widget<ORActionTile>(micTile).onTap, isNull);
    await event({'kind': 'microphone-state', 'enabled': true});
    expect(tester.widget<ORActionTile>(micTile).active, isTrue);
    await tester.tap(micTile);
    await tester.pumpAndSettle();
    expect(micStates, [true, false, true, false]);
    expect(tester.widget<ORActionTile>(micTile).active, isFalse);
    await openControl('Peripherals');
    await tester.tap(find.text('Add to toolbar'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(micTile, findsNothing);
    await openControl('Peripherals');
    await tester.tap(find.text('Add to toolbar'));
    await tester.pumpAndSettle();

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await mountSession();
    const recreatedDisplay = 'recreated-virtual';
    await event({
      'kind': 'display-list',
      'current': recreatedDisplay,
      'maxVirtual': 1,
      'displays': [{
        ...virtual,
        'id': recreatedDisplay,
        'scale': 100,
        'currentMode': {'width': 3840, 'height': 2160, 'refreshMilliHz': 120000},
      }],
    });
    expect(commands.where((c) => c['display'] == recreatedDisplay), isEmpty);
    await event({'kind': 'accepted', 'mode': 'control'});
    await event({'kind': 'video-size', 'width': 1920, 'height': 1080});
    await tester.pump(const Duration(seconds: 1));
    final restoredMode = commands.last;
    expect(restoredMode, containsPair('kind', 'display-config'));
    expect(restoredMode, containsPair('display', recreatedDisplay));
    expect(restoredMode, containsPair('width', 5120));
    expect(restoredMode, containsPair('height', 2880));
    expect(restoredMode, containsPair('refreshMilliHz', 240000));
    await tester.tap(find.descendant(
      of: find.byType(ORSessionDock), matching: find.text('Controls'),
    ));
    await tester.pumpAndSettle();
    final restoredMicTile = find.widgetWithText(ORActionTile, 'Microphone');
    expect(restoredMicTile, findsOneWidget);
    expect(tester.widget<ORActionTile>(restoredMicTile).onTap, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('a connection error stays on the session cover', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    const remote = MethodChannel('openremote_native/remote');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(remote, (call) async {
      if (call.method == 'viewerStart') {
        return {'id': 'portrait-displays', 'textureId': 1};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(remote, null));

    tester.view.physicalSize = const Size(375, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ORTheme.build(brightness: Brightness.dark),
        home: const PhoneSessionPage(
          deviceName: 'Remote PC',
          remote: RemoteTarget(
            server: 'https://remote.example.com',
            token: 'test',
            source: 'source',
            target: 'target',
            platform: 'windows',
          ),
        ),
      ),
    );
    await tester.pump();
    Future<void> event(Map<String, Object?> value) async {
      await messenger.handlePlatformMessage(
        remote.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('viewerEvent', {
            'id': 'portrait-displays',
            'event': value,
          }),
        ),
        (_) {},
      );
      await tester.pump();
    }

    await event({'kind': 'accepted', 'mode': 'control'});
    await event({'kind': 'video-size', 'width': 1920, 'height': 1080});
    await tester.pump(const Duration(seconds: 1)); // let the session chrome animate in
    await tester.tap(
      find.descendant(
        of: find.byType(ORSessionDock),
        matching: find.text('Controls'),
      ),
    );
    await tester.pumpAndSettle();
    final controls = find.byKey(const ValueKey('session-panel-controls'));
    final displaySettings = find.text('Displays');
    await tester.scrollUntilVisible(
      displaySettings.hitTestable(),
      80,
      scrollable: find
          .descendant(of: controls, matching: find.byType(Scrollable))
          .first,
    );
    await tester.pumpAndSettle();
    await tester.tap(displaySettings);
    await tester.pumpAndSettle();

    final display = find.byKey(const ValueKey('session-panel-display'));
    final pending = find.descendant(
      of: display,
      matching: find.text('Reading remote displays…'),
    );
    expect(pending, findsOneWidget);
    expect(find.text('Add virtual display'), findsNothing);

    const problem = 'No interactive desktop is available';
    await event({'kind': 'error', 'error': problem});
    expect(pending, findsNothing);
    expect(find.text('Remote displays unavailable'), findsOneWidget);
    expect(find.text('被控端没有可用的桌面，请先在电脑上登录'), findsOneWidget);
    expect(find.text('详情'), findsOneWidget);
    expect(find.text(problem), findsNothing);
    expect(find.descendant(of: display, matching: find.text(problem)), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
