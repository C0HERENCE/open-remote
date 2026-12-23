// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/awdl_notice.dart';
import 'package:openremote_app/pages/session/session_hint.dart';
import 'package:openremote_app/pages/session/session_protocol.dart';
import 'package:openremote_ui/openremote_ui.dart';

const _event = {'height': 720, 'fps': 30, 'adaptationNotice': true};

Future<void> _finish(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}

void main() {
  _hintTests();
  for (final (name, size, brightness) in [
    ('desktop', const Size(1100, 700), Brightness.light),
    ('phone', const Size(740, 360), Brightness.dark),
  ]) {
    testWidgets('$name notice is centered, brief and passes taps through', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late BuildContext viewer;
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ORTheme.build(brightness: brightness),
          home: Builder(
            builder: (context) {
              viewer = context;
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => taps++,
                child: const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(colors: [Color(0xFFFFFFFF), Color(0xFF3C78B4), Color(0xFF101418)]),
                  ),
                  child: SizedBox.expand(),
                ),
              );
            },
          ),
        ),
      );

      showAdaptationNotice(viewer, {..._event, 'adaptationNotice': false});
      await tester.pump();
      expect(find.textContaining('网络较慢'), findsNothing);

      showAdaptationNotice(viewer, _event);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      final label = find.text('网络较慢，已降至 720p 30 帧');
      expect(label, findsOneWidget);
      expect(find.text('改用自动分辨率可能更流畅'), findsNothing);
      final card = tester.getRect(find.byKey(sessionHintKey));
      expect((card.center - size.center(Offset.zero)).distance, lessThan(1));
      expect(card.height, lessThan(48));
      await tester.tapAt(tester.getCenter(label));
      expect(taps, 1);

      // A newer notice replaces the old one. A picked size suggests automatic.
      showAdaptationNotice(viewer, {..._event, 'height': 2160}, fixedSize: true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('网络较慢'), findsOneWidget);
      expect(find.text('网络较慢，已降至 30 帧'), findsOneWidget);
      expect(find.text('改用自动分辨率可能更流畅'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _finish(tester);
      expect(find.textContaining('网络较慢'), findsNothing);
    });
  }

  testWidgets('the AirDrop warning shows its full advice on a phone', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late BuildContext viewer;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: const [Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: ORTheme.build(brightness: Brightness.light),
        home: Builder(
          builder: (context) {
            viewer = context;
            return const SizedBox.expand();
          },
        ),
      ),
    );
    final notice = AWDLNotice()..receive({'kind': 'awdl-risk', 'awdlRisk': true});
    notice.show(viewer, overPicture: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    final advice = find.textContaining('隔空投送');
    expect(find.textContaining('设置 → 通用'), findsOneWidget);
    expect(find.byKey(sessionHintKey), findsOneWidget);
    expect(tester.renderObject<RenderParagraph>(advice).didExceedMaxLines, isFalse);
    await tester.tap(find.text('关闭'));
    await tester.pump();
    expect(advice, findsNothing);
  });

  testWidgets('leaving the session while a notice shows leaves nothing behind', (tester) async {
    late BuildContext viewer;
    Widget app(Key key) => MaterialApp(
      key: key,
      theme: ORTheme.build(brightness: Brightness.light),
      home: Builder(
        builder: (context) {
          viewer = context;
          return const SizedBox.expand();
        },
      ),
    );
    await tester.pumpWidget(app(const ValueKey(1)));
    showAdaptationNotice(viewer, _event);
    await tester.pump();
    await tester.pumpWidget(app(const ValueKey(2)));
    showAdaptationNotice(viewer, _event);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('720p'), findsOneWidget);
    await _finish(tester);
    expect(find.textContaining('720p'), findsNothing);
  });
}

void _hintTests() {
  testWidgets('hints wrap long text, time out by length and keep actions tappable', (tester) async {
    late BuildContext viewer;
    var under = 0, retried = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ORTheme.build(brightness: Brightness.light),
        home: Builder(
          builder: (context) {
            viewer = context;
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => under++,
              child: const SizedBox.expand(),
            );
          },
        ),
      ),
    );
    Future<void> settle() => tester.pump(const Duration(milliseconds: 200));

    showSessionHint(viewer, 'F11');
    await tester.pump();
    await settle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.text('F11'), findsNothing);

    final long = List.filled(40, 'long error').join(' ');
    showSessionHint(viewer, long, kind: SessionHintKind.error);
    await tester.pump();
    await settle();
    await tester.pump(const Duration(seconds: 4));
    final card = tester.getSize(find.byKey(sessionHintKey));
    expect(card.width, lessThanOrEqualTo(340));
    expect(card.height, lessThan(100));
    expect(tester.takeException(), isNull);

    showSessionHint(viewer, 'Failed', kind: SessionHintKind.error, actionLabel: 'Retry', onAction: () => retried++);
    await tester.pump();
    await settle();
    expect(find.text(long), findsNothing);
    await tester.tapAt(const Offset(5, 5));
    expect(under, 1);
    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect((retried, under), (1, 1));
    expect(find.text('Failed'), findsNothing);

    final dismiss = showSessionHint(viewer, 'Gone early');
    await tester.pump();
    dismiss!();
    dismiss();
    await tester.pump();
    expect(find.text('Gone early'), findsNothing);
  });
}
