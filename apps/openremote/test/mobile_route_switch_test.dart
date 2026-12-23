// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('secure relay waits for the same-account host to return', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(375, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const remote = MethodChannel('openremote_native/remote');
    final messenger = tester.binding.defaultBinaryMessenger;
    final starts = <Map<Object?, Object?>>[];
    final firstStop = Completer<void>();
    messenger.setMockMethodCallHandler(remote, (call) async {
      final args = call.arguments as Map<Object?, Object?>;
      if (call.method == 'viewerStart') {
        starts.add(args);
        return {'id': 'route-${starts.length}', 'textureId': starts.length};
      }
      if (call.method == 'viewerStop' && args['id'] == 'route-1') {
        await firstStop.future;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(remote, null));

    await tester.pumpWidget(
      MaterialApp(
        theme: ORTheme.build(brightness: Brightness.dark),
        home: const PhoneSessionPage(
          deviceName: 'Remote PC',
          remote: RemoteTarget(
            server: 'https://remote.example.com',
            token: 'account-token',
            source: 'phone',
            target: 'pc',
            platform: 'windows',
          ),
        ),
      ),
    );
    await tester.pump();
    Future<void> event(int viewer, Map<String, Object?> value) async {
      await messenger.handlePlatformMessage(
        remote.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('viewerEvent', {'id': 'route-$viewer', 'event': value}),
        ),
        (_) {},
      );
      await tester.pump();
    }

    final viewport = find.byKey(const ValueKey('phone-session-viewport'));
    double opacity() => tester.widget<Opacity>(
      find.descendant(of: viewport, matching: find.byType(Opacity)).first,
    ).opacity;
    double scale() => tester.widgetList<Transform>(
      find.descendant(of: viewport, matching: find.byType(Transform)),
    ).elementAt(1).transform.entry(0, 0);
    void directPicture() {
      expect(opacity(), 1);
      expect(scale(), 1);
    }

    Future<void> stream(int viewer) async {
      await event(viewer, {'kind': 'accepted', 'mode': 'control'});
      await event(viewer, {
        'kind': 'video-size',
        'width': 1920,
        'height': 1080,
      });
      if (viewer == 1) {
        await tester.pump(const Duration(milliseconds: 100));
        expect(opacity(), lessThan(1));
        expect(scale(), greaterThan(1));
      }
      await tester.pump(const Duration(seconds: 1)); // let the session chrome animate in
    }

    await stream(1);
    await tester.tap(
      find.descendant(
        of: find.byType(ORSessionDock),
        matching: find.text('Controls'),
      ),
    );
    await tester.pumpAndSettle();
    final controls = find.byKey(const ValueKey('session-panel-controls'));
    final more = find.descendant(of: controls, matching: find.text('More'));
    await tester.scrollUntilVisible(
      more.hitTestable(),
      80,
      scrollable: find
          .descendant(of: controls, matching: find.byType(Scrollable))
          .first,
    );
    await tester.pumpAndSettle();
    await tester.tap(more.hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use secure relay'));
    await tester.pump();
    expect(
      starts,
      hasLength(1),
      reason: 'stop the old viewer before reconnecting',
    );
    firstStop.complete();
    await tester.pump();
    expect(starts, hasLength(2));

    // Older servers use this message while the host is registering.
    const legacyMessage = '对方尚未开启同账号控制';
    await event(2, {'kind': 'error', 'error': legacyMessage});
    await event(2, {'kind': 'ended'});
    expect(find.text(legacyMessage), findsNothing);
    expect(find.text('Reconnect on an automatic route'), findsNothing);
    await tester.pump(const Duration(milliseconds: 250));
    expect(starts, hasLength(3));
    await event(3, {
      'kind': 'error',
      'error': '该设备当前有传入会话',
      'errorCode': 'account_host_busy',
    });
    await event(3, {'kind': 'ended'});
    await tester.pump(const Duration(milliseconds: 500));
    expect(starts, hasLength(4));
    for (final attempt in starts.skip(1)) {
      expect(attempt, containsPair('relayOnly', true));
      expect(attempt, containsPair('target', 'pc'));
      expect(attempt, containsPair('mode', 'control'));
    }
    await stream(4);
    await tester.pump(const Duration(seconds: 8));
    expect(starts, hasLength(4));
    expect(find.byType(Texture), findsOneWidget);

    final relay = find.text('Use secure relay');
    await tester.tap(relay);
    await tester.pump();
    expect(starts, hasLength(5));
    expect(starts.last.containsKey('relayOnly'), isFalse);
    await stream(5);

    await tester.tap(relay);
    await tester.pump();
    expect(starts, hasLength(6));
    await event(6, {
      'kind': 'error',
      'error': legacyMessage,
      'errorCode': 'account_host_disabled',
    });
    await event(6, {'kind': 'ended'});
    await tester.pump(const Duration(seconds: 8));
    expect(starts, hasLength(6), reason: 'a real permission refusal is final');
    expect(find.text(legacyMessage), findsOneWidget);
    expect(find.text('Reconnect on an automatic route'), findsNothing);

    Navigator.of(tester.element(relay)).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reconnect'));
    await tester.pump();
    expect(starts, hasLength(7));
    expect(starts.last, containsPair('relayOnly', true));
    await event(7, {'kind': 'error', 'error': '服务器未配置可用的 TURN 中转'});
    await tester.tap(find.text('Reconnect on an automatic route'));
    await tester.pump();
    expect(starts, hasLength(8));
    expect(starts.last.containsKey('relayOnly'), isFalse);
    await stream(8);
    await event(8, {'kind': 'state', 'state': 'recovering'});
    await event(8, {'kind': 'error', 'error': '网络中断，60 秒内未能恢复连接'});
    await event(8, {'kind': 'ended'});
    await tester.pumpAndSettle();
    expect(find.text('网络中断，60 秒内未能恢复连接'), findsOneWidget);
    await tester.tap(find.text('Reconnect'));
    await tester.pump();
    expect(starts, hasLength(9));
    await event(9, {'kind': 'error', 'errorCode': 'account_host_unavailable'});
    await event(9, {'kind': 'ended'});
    await tester.pump(const Duration(milliseconds: 500));
    expect(starts, hasLength(10));
    await event(10, {'kind': 'error', 'errorCode': 'account_host_busy',
      'error': '该设备当前有传入会话'});
    await tester.pump(const Duration(seconds: 8));
    expect(starts, hasLength(10));
    await tester.tap(find.text('Reconnect'));
    await tester.pump();
    await stream(11);
    void retained(int id, {bool hint = false}) {
      directPicture();
      expect(find.byWidgetPredicate((w) => w is Texture && w.textureId == id), findsOneWidget);
      expect(find.text('Reconnecting…'), hint ? findsOneWidget : findsNothing);
      expect(find.text('Reconnect'), findsNothing);
    }

    final entrance = tester.element(find.byKey(const ValueKey('picture-true')));
    await event(11, {'kind': 'state', 'state': 'recovering'});
    await tester.pump(const Duration(milliseconds: 1499));
    retained(11);
    await event(11, {'kind': 'state', 'state': 'connected'});
    directPicture();
    expect(find.text('Reconnecting…'), findsNothing);
    await tester.pumpAndSettle();
    expect(find.text('Reconnecting…'), findsNothing);
    await event(11, {'kind': 'error', 'errorCode': 'session_rejoin'});
    await event(11, {'kind': 'ended'});
    await tester.pump();
    await tester.pump(Duration.zero);
    // A default path handoff must not pay the old 500 ms backoff.
    expect(starts, hasLength(12));
    await event(12, {'kind': 'accepted', 'mode': 'control'});
    await event(12, {'kind': 'state', 'state': 'connected'});
    retained(11);
    await tester.pump(const Duration(milliseconds: 1499));
    retained(11);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 90));
    retained(11, hint: true);
    final fade = tester.widget<Opacity>(find.ancestor(
      of: find.text('Reconnecting…'), matching: find.byType(Opacity),
    ).first);
    expect(fade.opacity, inExclusiveRange(0, 1));
    await event(12, {'kind': 'video-size', 'width': 1920, 'height': 1080});
    directPicture();
    expect(tester.element(find.byKey(const ValueKey('picture-true'))), same(entrance));
    expect(find.text('Reconnecting…'), findsNothing);
    await tester.pumpAndSettle();
    expect(find.text('Reconnecting…'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await event(12, {'kind': 'error', 'errorCode': 'session_rejoin'});
    await event(12, {'kind': 'ended'});
    await tester.pump(const Duration(seconds: 1));
    expect(starts, hasLength(12));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(starts, hasLength(13));
    expect(starts.last, containsPair('target', 'pc'));
    const dns = 'failed to WebSocket dial: lookup demo.example: no such host';
    await event(13, {'kind':'error', 'error':dns, 'errorCode':'network_unavailable'});
    await event(13, {'kind':'ended'});
    retained(12);
    expect(find.text(dns), findsNothing);
    await tester.pump(const Duration(seconds:1));
    expect(starts, hasLength(14));
    await event(14, {'kind':'state', 'state':'waiting'});
    await tester.pump(const Duration(milliseconds: 700));
    retained(12, hint: true);
    await event(14, {'kind':'error', 'error':dns});
    await tester.pump(const Duration(seconds:2));
    expect(starts, hasLength(15));
    await tester.pump(const Duration(seconds:55));
    retained(12, hint: true);
    await tester.pump(const Duration(seconds:2));
    await tester.pumpAndSettle();
    expect(find.text('网络中断，60 秒内未能恢复连接'), findsOneWidget);
    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    expect(find.byType(SelectableText), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    void leave() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    }
    void comeBack() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    const timedOut = '网络中断，60 秒内未能恢复连接';
    await tester.tap(find.text('Reconnect'));
    await tester.pump();
    var id = starts.length;
    await stream(id);
    // Both deadlines pass in the background: reconnect on return.
    leave();
    await event(id, {'kind': 'state', 'state': 'recovering'});
    await tester.pump(const Duration(minutes: 10));
    expect(starts, hasLength(id));
    expect(find.text(timedOut), findsNothing);
    comeBack();
    await tester.pump();
    expect(starts, hasLength(++id));
    await stream(id);
    // The native deadline fires while away, before the Dart one.
    leave();
    await event(id, {'kind': 'state', 'state': 'recovering'});
    await event(id, {'kind': 'error', 'error': timedOut, 'errorCode': 'recovery_failed'});
    await event(id, {'kind': 'ended'});
    comeBack();
    await tester.pump();
    expect(starts, hasLength(++id));
    await stream(id);
    // A frozen process sees the resume first and the native timeout after it.
    leave();
    await event(id, {'kind': 'state', 'state': 'recovering'});
    comeBack();
    await event(id, {'kind': 'error', 'error': timedOut, 'errorCode': 'recovery_failed'});
    await tester.pump(const Duration(milliseconds: 300));
    expect(starts, hasLength(++id));
    // The renewed attempt still has a limit once the user is watching.
    await tester.pump(const Duration(seconds: 61));
    await tester.pumpAndSettle();
    expect(find.text(timedOut), findsOneWidget);
    // A deliberate hang-up in the background stays ended.
    await tester.tap(find.text('Reconnect'));
    await tester.pump();
    id = starts.length;
    await stream(id);
    leave();
    await event(id, {'kind': 'ended'});
    comeBack();
    await tester.pump(const Duration(seconds: 5));
    expect(starts, hasLength(id));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
