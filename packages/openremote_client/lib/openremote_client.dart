// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

/// Manages accounts, devices and QR sign-in on a self-hosted OpenRemote server.
///
/// The client validates input and limits response sizes. If the server,
/// account or token changes while a request is in flight, the client rejects
/// the stale reply with [ORClientFailure.superseded].
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'src/http_client_stub.dart'
    if (dart.library.io) 'src/http_client_io.dart';
import 'src/presence_stub.dart'
    if (dart.library.io) 'src/presence_io.dart'
    if (dart.library.js_interop) 'src/presence_web.dart';

part 'src/models.dart';
part 'src/auth.dart';
part 'src/devices.dart';
part 'src/quick_launch.dart';
part 'src/device_tools.dart';
part 'src/device_updates.dart';

abstract class _OpenRemoteClientBase {
  _OpenRemoteClientBase({http.Client? httpClient, bool? presence})
    : _proxy = ProxySettings(),
      _presenceEnabled = presence ?? httpClient == null {
    _client = httpClient ?? createHttpClient(OpenRemoteClient.isPrivateHost, _proxy);
  }

  final bool _presenceEnabled;
  final ProxySettings _proxy;
  late final http.Client _client;

  /// Configures HTTP proxy behaviour for non-LAN requests.
  /// [mode] is `'none'`, `'system'`, or `'custom'`.
  void configureProxy({required String mode, String url = ''}) {
    if (mode == 'custom') {
      final authority = parseHttpProxyAuthority(url);
      if (authority != null) {
        _proxy.mode = 'custom';
        _proxy.authority = authority;
        return;
      }
      _proxy.mode = 'none';
      _proxy.authority = '';
      return;
    }
    _proxy.mode = mode == 'system' ? 'system' : 'none';
    _proxy.authority = '';
  }

  static const _responseLimit = 1024 * 1024;
  static const _baseTimeout = Duration(seconds: 15);

  Uri? _origin;
  String? _token;
  String? _user;
  int _expires = 0;
  int _generation = 0;
  final Map<String, Uint8List> _wallpapers = {};
  final Map<String, QuickLaunchList> _quickLaunch = {};
  final Map<String, Future<Uint8List?>> _quickLaunchIcons = {};

  /// Sent with sign-in so this installation is bound to the account.
  LocalDevice? device;

  PresenceConnection? _presence;

  /// Reports [device] online on the account until sign-out, a server change
  /// or [close]; reconnects on its own. Browsers are not devices: they only
  /// listen for changes (`/api/account/events`). No-op without a session.
  /// [onState] fires when it goes online or drops; [onDevicesChanged] when
  /// the server says the account's devices changed (one came online, went
  /// offline, was renamed, deleted or got busy).
  void startPresence({
    void Function(bool online)? onState,
    void Function()? onDevicesChanged,
    void Function()? onNotificationsChanged,
    Future<List<QuickLaunchApp>> Function()? onListApps,
    List<Map<String, Object>>? wakeInterfaces,
    Future<List<Map<String, Object>>?> Function()? refreshWakeInterfaces,
    void Function(IncomingDeviceTool)? onDeviceTool,
    void Function(DeviceUpdateJob)? onDeviceUpdate,
    DeviceSoftware? software,
    void Function(SecondDisplayInvite)? onDisplayInvite,
    bool displayReady = false,
  }) {
    final origin = _origin, token = _token, d = device;
    if (!_presenceEnabled || origin == null || token == null || d == null)
      return;
    _presence?.close();
    final generation = _generation;
    final registration = <String, Object>{
      ...d.toJson(),
      'accepts': false,
      'details': ?d.details?.toJson(),
      if (onDeviceTool != null) 'tools': true,
      'wakeInterfaces': ?wakeInterfaces,
      ...?software?.toJson(),
    };
    _presence = openPresence(
      origin,
      token,
      registration,
      _isPrivateHost,
      _proxy,
      onState,
      onDevicesChanged,
      onListApps == null
          ? null
          : (id) => unawaited(
              (this as OpenRemoteClient)._reportAppCatalog(id, d.id, generation, onListApps),
            ),
      onDeviceTool == null ? null : (value) {
        if (_generation != generation) return;
        if (IncomingDeviceTool.fromJson(value) case final tool?) {
          onDeviceTool(tool);
        }
      },
      onDisplayInvite == null ? null : (value) {
        if (_generation != generation) return;
        if (SecondDisplayInvite.fromJson(value) case final invite?) {
          onDisplayInvite(invite);
        }
      },
      displayReady,
      refreshWakeInterfaces == null ? null : () async {
        return {...registration, 'wakeInterfaces': await refreshWakeInterfaces() ?? const []};
      },
      onDeviceUpdate == null ? null : (value) {
        if (_generation != generation) return;
        if (DeviceUpdateJob.fromJson(value) case final update?) {
          onDeviceUpdate(update);
        }
      },
      onNotificationsChanged == null ? null : () {
        if (_generation == generation) onNotificationsChanged();
      },
    );
  }

  /// Reuse the authenticated registration without rescanning device details.
  void reconnectPresence() {
    _presence = _presence?.reconnect();
  }

  /// The owner reports only availability, never who is connected locally.
  void setLanBusy(bool busy) => _presence?.setLanBusy(busy);

  void setSecondDisplayReady(bool ready) => _presence?.setDisplayReady(ready);

  Uri? get server => _origin;

  /// The current session for the app to save, or null when signed out.
  StoredSession? get session => signedIn && _origin != null
      ? StoredSession(
          server: _origin.toString(),
          user: _user!,
          token: _token!,
          expires: _expires,
        )
      : null;

  /// Restores a saved session for the current server. Returns false (and
  /// stays signed out) when it is for another server, malformed or expired.
  /// The server may still reject it; callers find out on the next request.
  bool restoreSession(StoredSession saved) {
    final origin = _origin;
    if (origin == null ||
        saved.server != origin.toString() ||
        !_tokenPattern.hasMatch(saved.token) ||
        !isValidEmail(saved.user) ||
        saved.expires <= OpenRemoteClient._now()) {
      return false;
    }
    _reset();
    _token = saved.token;
    _user = saved.user;
    _expires = saved.expires;
    return true;
  }

  String? get user => _token == null ? null : _user;
  bool get signedIn => _token != null && _expires > OpenRemoteClient._now();

  void _reset() {
    _presence?.close();
    _presence = null;
    _generation++;
    _token = null;
    _user = null;
    _expires = 0;
    _wallpapers.clear();
    _quickLaunch.clear();
    _quickLaunchIcons.clear();
  }

  /// Normalises a server address. A bare host means HTTPS; plain HTTP is
  /// allowed only for loopback and private LAN hosts. Throws
  /// [ORClientFailure.invalidServer].
  static Uri _normalizeServer(String input) {
    var text = input.trim();
    if (!text.contains('://')) text = 'https://$text';
    final rawAuthority = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://([^/?#]+)')
        .firstMatch(text)
        ?.group(1);
    final parsed = Uri.tryParse(text);
    final scheme = parsed?.scheme.toLowerCase();
    if (parsed == null ||
        rawAuthority == null ||
        rawAuthority.endsWith(':') ||
        parsed.host.isEmpty ||
        parsed.userInfo.isNotEmpty ||
        parsed.hasQuery ||
        parsed.hasFragment ||
        !RegExp(r'^(?:/[A-Za-z0-9_-]+)*/?$').hasMatch(
          text.substring(text.indexOf('://') + 3 + rawAuthority.length),
        ) ||
        (parsed.hasPort && (parsed.port <= 0 || parsed.port > 65535)) ||
        !(scheme == 'https' ||
            (scheme == 'http' && _isPrivateHost(parsed.host)))) {
      throw const ORClientFailure(ORClientFailure.invalidServer);
    }
    return Uri(
      scheme: scheme,
      host: parsed.host.toLowerCase(),
      port: parsed.hasPort ? parsed.port : null,
      path: parsed.path.replaceFirst(RegExp(r'/$'), ''),
    );
  }

  /// Loopback, RFC 1918 IPv4, `.local` and single-label hosts.
  static bool _isPrivateHost(String host) {
    final h = host.toLowerCase();
    if (h == 'localhost' ||
        h == '::1' ||
        h.endsWith('.local') ||
        !h.contains('.'))
      return true;
    final parts = h.split('.').map(int.tryParse).toList();
    if (parts.length != 4 || parts.any((p) => p == null || p < 0 || p > 255))
      return false;
    final a = parts[0]!, b = parts[1]!;
    return a == 127 ||
        a == 10 ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168);
  }

  /// Switches server; signs out locally when it changes.
  void setServer(String address) {
    final origin = _normalizeServer(address);
    if (origin == _origin) return;
    _origin = origin;
    _reset();
  }

  /// Drops the configured origin as well as the account session.
  /// The caller revokes any live session with signOut() first.
  void clearServer() {
    _origin = null;
    _reset();
  }

  /// Checks a proposed server without changing the active server or session.
  Future<void> checkServer(String address) async {
    final server = _normalizeServer(address);
    final (status, body) = await _send(
      'GET',
      '/healthz',
      server: server,
      responseLimit: 64,
      timeout: const Duration(seconds: 5),
    );
    if (status != 200 || ascii.decode(body, allowInvalid: true).trim() != 'ok') {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
  }

  Uri _requireServer() =>
      _origin ?? (throw const ORClientFailure(ORClientFailure.invalidServer));

  String _requireToken() {
    final token = _token;
    if (token == null || _expires <= OpenRemoteClient._now())
      throw const ORClientFailure(ORClientFailure.notAuthenticated);
    return token;
  }

  /// Reads the body (bounded), and maps non-2xx replies to a failure carrying
  /// the server's `error` text.
  Future<(int, Uint8List)> _send(
    String method,
    String path, {
    Uri? server,
    String? token,
    Object? json,
    String? query,
    int responseLimit = _responseLimit,
    Duration timeout = _baseTimeout,
  }) async {
    final origin = server ?? _requireServer();
    final request = http.Request(method, origin.replace(path: '${origin.path}$path', query: query))
      ..followRedirects = false
      ..maxRedirects = 0
      ..headers['Accept'] = 'application/json';
    if (token != null) request.headers['Authorization'] = 'Bearer $token';
    if (json != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(json);
    }
    final http.StreamedResponse response;
    final Uint8List body;
    try {
      response = await _client.send(request).timeout(timeout);
      if ((response.contentLength ?? 0) > responseLimit) {
        throw const ORClientFailure(ORClientFailure.invalidResponse);
      }
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(timeout)) {
        if (buffer.length + chunk.length > responseLimit) {
          throw const ORClientFailure(ORClientFailure.invalidResponse);
        }
        buffer.add(chunk);
      }
      body = buffer.takeBytes();
    } on ORClientFailure {
      rethrow;
    } catch (e) {
      throw ORClientFailure(ORClientFailure.network, null, _formatCause(e));
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      String? message;
      try {
        final m = jsonDecode(utf8.decode(body));
        if (m is Map && m['error'] is String) message = m['error'] as String;
      } catch (_) {}
      final code = switch (response.statusCode) {
        401 => ORClientFailure.notAuthenticated,
        410 => ORClientFailure.expired,
        _ => 'http_${response.statusCode}',
      };
      throw ORClientFailure(code, message);
    }
    return (response.statusCode, body);
  }

  static Object? _decodeBody(Uint8List body) {
    try {
      return jsonDecode(utf8.decode(body));
    } catch (_) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
  }

  /// Validates and stores a session reply.
  AccountSession _acceptSession(Object? data, {String? expectUser}) {
    if (data is! Map)
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    final token = data['token'], user = data['user'], expires = data['expires'];
    if (token is! String ||
        !_tokenPattern.hasMatch(token) ||
        user is! String ||
        !isValidEmail(user) ||
        (expectUser != null && user != expectUser) ||
        expires is! int ||
        expires <= OpenRemoteClient._now()) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    _token = token;
    _user = user;
    _expires = expires;
    return AccountSession(user: user, expires: expires);
  }

  /// "SocketException: No route to host (OS Error … errno = 65), address = …"
  /// → "No route to host (errno 65)".
  static String _formatCause(Object e) {
    final text = e.toString();
    final os = RegExp(r'OS Error: ([^,]+), errno = (\d+)').firstMatch(text);
    if (os != null) return '${os.group(1)!.trim()} (errno ${os.group(2)})';
    if (e is TimeoutException) return 'timeout';
    final line = text.split('\n').first;
    return line.length > 120 ? '${line.substring(0, 120)}…' : line;
  }

  /// Bounded binary GET for device thumbnails/icons, returning null on error,
  /// content-type mismatch, size overflow, or generation change.
  Future<Uint8List?> _fetchBinary({
    required Uri origin,
    required String path,
    required String token,
    required String accept,
    required int limit,
    required int generation,
  }) async {
    try {
      final request = http.Request('GET', origin.replace(path: '${origin.path}$path'))
        ..followRedirects = false
        ..headers['Accept'] = accept
        ..headers['Authorization'] = 'Bearer $token';
      final response = await _client.send(request).timeout(_baseTimeout);
      final type = response.headers['content-type']
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      if (response.statusCode != 200 ||
          (response.contentLength ?? 0) > limit ||
          type != accept) {
        await response.stream.listen(null).cancel();
        return null;
      }
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(_baseTimeout)) {
        if (buffer.length + chunk.length > limit) return null;
        buffer.add(chunk);
      }
      return generation == _generation ? buffer.takeBytes() : null;
    } catch (_) {
      return null;
    }
  }

  void close() {
    _presence?.close();
    _presence = null;
    _client.close();
  }
}

class OpenRemoteClient extends _OpenRemoteClientBase
    with _OpenRemoteAuthMixin, _OpenRemoteDevicesMixin {
  /// [presence]: whether [startPresence] connects. It opens its own
  /// WebSocket, bypassing [httpClient], so it is off by default when a
  /// custom (e.g. fake) client is passed.
  OpenRemoteClient({super.httpClient, super.presence});

  static String? normalizeProxyAddress(String raw) =>
      parseHttpProxyAuthority(raw);

  static int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  static Uri normalizeServer(String input) =>
      _OpenRemoteClientBase._normalizeServer(input);

  static bool isPrivateHost(String host) =>
      _OpenRemoteClientBase._isPrivateHost(host);

  static Object? _decode(Uint8List body) =>
      _OpenRemoteClientBase._decodeBody(body);

  static String _shortCause(Object e) => _OpenRemoteClientBase._formatCause(e);

  static const _timeout = _OpenRemoteClientBase._baseTimeout;
}
