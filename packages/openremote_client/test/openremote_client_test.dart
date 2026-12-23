// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:test/test.dart';

final _token = 'a' * 64;
final _captchaId = 'f' * 32;
// Minimal valid 1x1 transparent PNG.
final _pngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';
int get _later => DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  test('keeps the OpenRemote proxy prefix without a trailing slash', () {
    const base = 'https://example.com/team/a_b/dev-1';
    expect(OpenRemoteClient.normalizeServer('$base/').toString(), base);
    expect(OpenRemoteClient.normalizeServer(base).toString(), base);
  });

  group('server address', () {
    test('bare host means https', () {
      expect(
        OpenRemoteClient.normalizeServer('Relay.Example.com').toString(),
        'https://relay.example.com',
      );
    });
    test('http only for private hosts', () {
      expect(
        OpenRemoteClient.normalizeServer('http://10.0.0.42:8080').toString(),
        'http://10.0.0.42:8080',
      );
      expect(
        OpenRemoteClient.normalizeServer('http://127.0.0.1:8080').toString(),
        'http://127.0.0.1:8080',
      );
      expect(
        () => OpenRemoteClient.normalizeServer('http://relay.example.com'),
        throwsA(isA<ORClientFailure>()),
      );
      expect(
        () => OpenRemoteClient.normalizeServer('https://example.com/bad//path'),
        throwsA(isA<ORClientFailure>()),
      );
      expect(
        () => OpenRemoteClient.normalizeServer('https://u@example.com'),
        throwsA(isA<ORClientFailure>()),
      );
    });
  });

  group('email validation', () {
    test('accepts standard emails and rejects invalid ones', () {
      expect(isValidEmail('Alice+test@Example.com'), isTrue);
      expect(isValidEmail('a@b.co'), isTrue);
      expect(isValidEmail('tester'), isFalse);
      expect(isValidEmail('a..b@example.com'), isFalse);
      expect(isValidEmail('alice@localhost'), isFalse);
      expect(isValidEmail(''), isFalse);
    });
  });

  test('login stores the session and lists devices', () async {
    final client = OpenRemoteClient(
      httpClient: MockClient((r) async {
        if (r.url.path == '/api/accounts/login') {
          expect(jsonDecode(r.body), {
            'user': 'tester@example.com',
            'password': 'pw',
          });
          return _json({
            'user': 'tester@example.com',
            'token': _token,
            'expires': _later,
          });
        }
        if (r.url.path == '/api/account/devices') {
          expect(r.headers['Authorization'], 'Bearer $_token');
          return _json([
            {
              'id': 'b' * 32,
              'name': 'Mac',
              'renamed': true,
              'platform': 'macos',
              'online': true,
              'busy': false,
              'accepts': true,
              'lastSeen': 1,
            },
          ]);
        }
        return http.Response('', 404);
      }),
    );
    client.setServer('relay.example.com');
    final session = await client.authenticate(
      ' Tester@Example.com ',
      'pw',
      register: false,
    );
    expect(session.user, 'tester@example.com');
    expect(client.signedIn, isTrue);
    final devices = await client.devices();
    expect(devices.single.name, 'Mac');
    expect(devices.single.renamed, isTrue);
    expect(devices.single.available, isTrue);
  });

  test('captcha, register code and email registration flow', () async {
    final client = OpenRemoteClient(
      httpClient: MockClient((r) async {
        switch (r.url.path) {
          case '/api/accounts/captcha':
            return _json({
              'id': _captchaId,
              'image': _pngBase64,
              'expires': _later,
            }, 201);
          case '/api/accounts/register/code':
            expect(jsonDecode(r.body), {
              'email': 'alice@example.com',
              'captchaId': _captchaId,
              'captchaCode': 'AB3D',
            });
            return _json({'expires': _later, 'cooldown': 60});
          case '/api/accounts/register':
            expect(jsonDecode(r.body), {
              'user': 'alice@example.com',
              'password': 'secret-password',
              'code': '123456',
            });
            return _json({
              'user': 'alice@example.com',
              'token': _token,
              'expires': _later,
            }, 201);
        }
        return http.Response('', 404);
      }),
    );
    client.setServer('relay.example.com');

    final captcha = await client.requestCaptcha();
    expect(captcha.id, _captchaId);
    expect(captcha.image.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);

    final ticket = await client.sendRegisterCode(
      email: ' Alice@Example.com ',
      captchaId: captcha.id,
      captchaCode: ' AB3D ',
    );
    expect(ticket.cooldown, 60);

    final session = await client.authenticate(
      'Alice@Example.com',
      'secret-password',
      register: true,
      code: '123456',
    );
    expect(session.user, 'alice@example.com');
    expect(client.signedIn, isTrue);
  });

  test(
    'sign-in sends this device; the session can be saved and restored',
    () async {
      const device = LocalDevice(
        id: 'f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0',
        name: 'Demo Mac',
        platform: 'macos',
      );
      final client =
          OpenRemoteClient(
              httpClient: MockClient((r) async {
                if (r.url.path == '/api/accounts/login') {
                  expect(jsonDecode(r.body)['device'], device.toJson());
                  return _json({
                    'user': 'tester@example.com',
                    'token': _token,
                    'expires': _later,
                  });
                }
                if (r.url.path == '/api/accounts/qr/start') {
                  expect(jsonDecode(r.body)['id'], device.id);
                  return _json({
                    'code': 'd' * 48,
                    'poll': 'e' * 64,
                    'check': 'DDDDDD',
                    'expires': _later,
                  }, 201);
                }
                return http.Response('', 404);
              }),
            )
            ..device = device
            ..setServer('relay.example.com');
      await client.authenticate('tester@example.com', 'pw', register: false);
      await client.startQr(deviceName: device.name, platform: device.platform);
      final saved = StoredSession.fromJson(
        jsonDecode(jsonEncode(client.session!.toJson())),
      )!;

      final restarted = OpenRemoteClient()..setServer('relay.example.com');
      expect(restarted.restoreSession(saved), isTrue);
      expect(
        (restarted.signedIn, restarted.user),
        (true, 'tester@example.com'),
      );
      final other = OpenRemoteClient()..setServer('other.example.com');
      expect(other.restoreSession(saved), isFalse);
      expect(other.signedIn, isFalse);
    },
  );

  test('server error text is passed through', () async {
    final client = OpenRemoteClient(
      httpClient: MockClient((r) async => _json({'error': '邮箱或密码不正确'}, 401)),
    );
    client.setServer('relay.example.com');
    await expectLater(
      client.authenticate('tester@example.com', 'wrong', register: false),
      throwsA(
        isA<ORClientFailure>().having((f) => f.message, 'message', '邮箱或密码不正确'),
      ),
    );
  });

  test(
    'register validates email, 6–18 char password, and 6-digit code',
    () async {
      final client = OpenRemoteClient(
        httpClient: MockClient((r) async => fail('no request expected')),
      );
      client.setServer('relay.example.com');
      await expectLater(
        client.authenticate(
          'not-email',
          '123456',
          register: true,
          code: '123456',
        ),
        throwsA(isA<ORClientFailure>()),
      );
      await expectLater(
        client.authenticate(
          'tester@example.com',
          '12345',
          register: true,
          code: '123456',
        ),
        throwsA(isA<ORClientFailure>()),
      );
      await expectLater(
        client.authenticate(
          'tester@example.com',
          'a' * 19,
          register: true,
          code: '123456',
        ),
        throwsA(isA<ORClientFailure>()),
      );
      await expectLater(
        client.authenticate(
          'tester@example.com',
          '123456',
          register: true,
          code: '123',
        ),
        throwsA(isA<ORClientFailure>()),
      );
      await expectLater(
        client.authenticate('tester@example.com', '123456', register: true),
        throwsA(isA<ORClientFailure>()),
      );
    },
  );

  test('account info, rename and remove a device', () async {
    Object? policy;
    final calls = <String>[];
    final client = OpenRemoteClient(
      httpClient: MockClient((r) async {
        calls.add('${r.method} ${r.url.path}');
        return switch ((r.method, r.url.path)) {
          ('POST', '/api/accounts/login') => _json({
            'user': 'tester@example.com',
            'token': _token,
            'expires': _later,
          }),
          ('GET', '/api/account') => _json({
            'user': 'tester@example.com',
            'expires': _later,
            'devices': 3,
            if (policy != null) 'wallpaperUploadEnabled': policy,
            'deviceLimit': 64,
          }),
          ('PATCH', _) => (() {
            expect(jsonDecode(r.body), {'name': 'Office PC'});
            return http.Response('', 204);
          })(),
          ('DELETE', _) => _json({'error': '设备在线，无法移除'}, 409),
          _ => http.Response('', 404),
        };
      }),
    );
    client.setServer('relay.example.com');
    await client.authenticate('tester@example.com', 'pw', register: false);
    final info = await client.account();
    expect(
      (info.user, info.devices, info.deviceLimit),
      ('tester@example.com', 3, 64),
    );
    expect(info.wallpaperUploadEnabled, isFalse);
    for (final value in ['true', 1, true, false]) {
      policy = value;
      expect((await client.account()).wallpaperUploadEnabled, value == true);
    }
    await client.renameDevice('b' * 32, '  Office PC ');
    await expectLater(
      client.renameDevice('b' * 32, ' '),
      throwsA(isA<ORClientFailure>()),
    );
    await expectLater(
      client.removeDevice('b' * 32),
      throwsA(isA<ORClientFailure>().having((f) => f.code, 'code', 'http_409')),
    );
    expect(calls, contains('PATCH /api/account/devices/${'b' * 32}'));
  });

  test('QR: start, pending, approved', () async {
    var approved = false;
    final code = 'c' * 48, poll = 'd' * 64;
    final client = OpenRemoteClient(
      httpClient: MockClient((r) async {
        switch (r.url.path) {
          case '/api/accounts/qr/start':
            return _json({
              'code': code,
              'poll': poll,
              'check': 'CCCCCC',
              'expires': _later,
            }, 201);
          case '/api/accounts/qr/claim':
            if (!approved) return http.Response('', 202);
            return _json({
              'user': 'tester@example.com',
              'token': _token,
              'expires': _later,
            });
        }
        return http.Response('', 404);
      }),
    );
    client.setServer('relay.example.com');
    final ticket = await client.startQr(
      deviceName: 'Demo Mac',
      platform: 'macos',
    );
    expect(
      ticket.link.toString(),
      'https://relay.example.com/authorize#scan=$code',
    );
    expect(QrScan.parse(ticket.link.toString())!.code, code);
    expect(await client.claimQr(ticket), isNull);
    approved = true;
    expect((await client.claimQr(ticket))!.user, 'tester@example.com');
    expect(client.signedIn, isTrue);
  });

  test('changing server signs out', () async {
    final client = OpenRemoteClient(
      httpClient: MockClient(
        (r) async => _json({
          'user': 'tester@example.com',
          'token': _token,
          'expires': _later,
        }),
      ),
    );
    client.setServer('a.example.com');
    await client.authenticate('tester@example.com', 'pw', register: false);
    client.setServer('b.example.com');
    expect(client.signedIn, isFalse);
  });

  test('assist settings and favorites CRUD', () async {
    final devId = 'e' * 32;
    final client = OpenRemoteClient(
      httpClient: MockClient((r) async {
        switch ((r.method, r.url.path)) {
          case ('POST', '/api/accounts/login'):
            return _json({
              'user': 'tester@example.com',
              'token': _token,
              'expires': _later,
            });
          case ('GET', _)
              when r.url.path == '/api/account/devices/$devId/assist':
            return _json({
              'deviceId': devId,
              'assistId': '123456789',
              'enabled': false,
              'verifyMode': 'temp_only',
              'refreshPolicy': 'after_session',
              'tempCode': 'C9YLFEBZ',
              'tempCodeAt': 1000,
              'hasFixedPassword': false,
            });
          case ('PUT', _)
              when r.url.path == '/api/account/devices/$devId/assist':
            expect(jsonDecode(r.body), {
              'enabled': true,
              'verifyMode': 'temp_and_fixed',
              'fixedPassword': 'secret99',
            });
            return _json({
              'deviceId': devId,
              'assistId': '123456789',
              'enabled': true,
              'verifyMode': 'temp_and_fixed',
              'refreshPolicy': 'after_session',
              'tempCode': 'C9YLFEBZ',
              'tempCodeAt': 1000,
              'hasFixedPassword': true,
            });
          case ('POST', _)
              when r.url.path == '/api/account/devices/$devId/assist/refresh':
            return _json({
              'deviceId': devId,
              'assistId': '123456789',
              'enabled': true,
              'verifyMode': 'temp_and_fixed',
              'refreshPolicy': 'after_session',
              'tempCode': 'NEWCODE8',
              'tempCodeAt': 2000,
              'hasFixedPassword': true,
            });
          case ('POST', '/api/account/favorites'):
            expect(jsonDecode(r.body), {
              'assistId': '123456789',
              'code': 'C9YLFEBZ',
              'alias': 'Buddy',
            });
            return _json({
              'assistId': '123456789',
              'alias': 'Buddy',
              'name': 'Mac',
              'platform': 'macos',
              'online': true,
              'busy': false,
              'acceptsAssist': true,
              'hasSavedCode': true,
              'addedAt': 1000,
            }, 201);
          case ('GET', '/api/account/favorites'):
            return _json([
              {
                'assistId': '123456789',
                'alias': 'Buddy',
                'name': 'Mac',
                'platform': 'macos',
                'online': true,
                'busy': false,
                'acceptsAssist': true,
                'hasSavedCode': true,
                'addedAt': 1000,
              },
            ]);
          case ('PATCH', '/api/account/favorites/123456789'):
            expect(jsonDecode(r.body), {
              'alias': 'New Alias',
              'clearCode': true,
            });
            return _json({
              'assistId': '123456789',
              'alias': 'New Alias',
              'name': 'Mac',
              'platform': 'macos',
              'online': true,
              'busy': false,
              'acceptsAssist': true,
              'hasSavedCode': false,
              'addedAt': 1000,
            });
          case ('DELETE', '/api/account/favorites/123456789'):
            return http.Response('', 204);
        }
        return http.Response('', 404);
      }),
    );
    client.setServer('relay.example.com');
    await client.authenticate('tester@example.com', 'pw', register: false);

    final s0 = await client.assistSettings(devId);
    expect(s0.assistId, '123456789');
    expect(formatAssistId(s0.assistId), '123 456 789');
    expect(isValidAssistId('123-456-789'), isTrue);

    final s1 = await client.updateAssistSettings(
      devId,
      enabled: true,
      verifyMode: AssistSettings.verifyTempAndFixed,
      fixedPassword: 'secret99',
    );
    expect(s1.enabled, isTrue);
    expect(s1.hasFixedPassword, isTrue);

    final s2 = await client.refreshAssistCode(devId);
    expect(s2.tempCode, 'NEWCODE8');

    final added = await client.addFavorite(
      assistId: '123 456 789',
      code: 'C9YLFEBZ',
      alias: 'Buddy',
    );
    expect(added.available, isTrue);
    expect(added.hasSavedCode, isTrue);

    final list = await client.favorites();
    expect(list.single.displayName, 'Buddy');

    final updated = await client.updateFavorite(
      '123 456 789',
      alias: 'New Alias',
      clearCode: true,
    );
    expect(updated.alias, 'New Alias');
    expect(updated.hasSavedCode, isFalse);

    await client.removeFavorite('123456789');
  });
}
