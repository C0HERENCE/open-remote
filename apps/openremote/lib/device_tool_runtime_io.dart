// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_native/openremote_native.dart';

class DeviceToolsRuntime {
  DeviceToolsRuntime(this._client, this._approve, this._reportError);

  final OpenRemoteClient _client;
  final Future<bool> Function(IncomingDeviceTool) _approve;
  final void Function(String) _reportError;
  final _approvedPorts = <String, (int port, int expires)>{};
  final _hostStreams = <_ToolStream>{};
  final _mappings = <DevicePortMapping>{};
  ({String path, Map<String, String> environment})? _helper;
  Completer<List<Map<String, Object>>?>? _profile;
  Timer? _profileTimeout;
  bool _asking = false;
  int _epoch = 0;

  Future<List<Map<String, Object>>?> prepare() {
    if (!ORRemote.supported) return Future.value();
    if (_profile case final pending?) return pending.future;
    final result = Completer<List<Map<String, Object>>?>();
    _profile = result;
    void finish(List<Map<String, Object>>? interfaces) {
      if (!identical(_profile, result)) return;
      _profileTimeout?.cancel();
      _profileTimeout = null;
      _profile = null;
      result.complete(interfaces);
    }

    _profileTimeout = Timer(const Duration(seconds: 3), () => finish(null));
    unawaited(_readProfile().then(finish));
    return result.future;
  }

  Future<List<Map<String, Object>>?> _readProfile() async {
    final epoch = _epoch;
    try {
      final helper = await OpenRemoteNative.helperInfo();
      if (helper == null) return null;
      final result = jsonDecode(
        await _run(helper, {'operation': 'interfaces'}),
      );
      if (result is! List || epoch != _epoch) return null;
      _helper = helper;
      return [
        for (final item in result)
          if (item is Map && item['address'] is String && item['mac'] is String)
            {
              'address': item['address'] as String,
              'mac': item['mac'] as String,
            },
      ];
    } catch (_) {
      return null; // Existing helpers do not have the device-tools command.
    }
  }

  static Future<String> _run(
    ({String path, Map<String, String> environment}) helper,
    Map<String, Object> input,
  ) async {
    final process = await Process.start(helper.path, const [
      'device-tools',
    ], environment: helper.environment);
    const outputDecoder = Utf8Decoder(allowMalformed: true);
    final stdout = process.stdout.transform(outputDecoder).join();
    final stderr = process.stderr.transform(outputDecoder).join();
    process.stdin.done.ignore();
    try {
      process.stdin.writeln(jsonEncode(input));
      await process.stdin.close();
      final code = await process.exitCode.timeout(const Duration(seconds: 12));
      final errors = (await stderr).trim();
      final output = await stdout;
      if (code != 0) {
        throw ProcessException(
          helper.path,
          const ['device-tools'],
          errors,
          code,
        );
      }
      return output;
    } on TimeoutException {
      process.kill();
      rethrow;
    }
  }

  Future<void> localPower(String op, bool Function() current) async {
    final helper = await OpenRemoteNative.helperInfo();
    if (helper == null ||
        !current() ||
        !const {'shutdown', 'restart'}.contains(op)) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    await _run(helper, {'operation': op});
  }

  Future<void> handle(IncomingDeviceTool request) async {
    final session = _client.session;
    final helper = _helper;
    if (session == null || helper == null) return;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _approvedPorts.removeWhere((_, value) => value.$2 <= now);
    if (request.operation == 'stream') {
      final approved = _approvedPorts[request.tunnel];
      if (approved != null && request.port == approved.$1) {
        await _forwardIncoming(session, request);
      }
      return;
    }

    var accepted = false;
    try {
      if (request.operation != 'wake') {
        if (_asking) {
          await _client.answerDeviceTool(request, 'deny');
          return;
        }
        _asking = true;
        try {
          accepted = await _approve(request);
        } finally {
          _asking = false;
        }
        if (!_current(session)) return;
        if (!accepted) {
          await _client.answerDeviceTool(request, 'deny');
          return;
        }
      }
      await _client.answerDeviceTool(request, 'allow');
    } on ORClientFailure {
      return; // The request expired, or the account or server changed.
    }
    if (!_current(session)) return;

    try {
      if (request.operation == 'map') {
        _approvedPorts[request.id] = (request.port!, now + 31 * 60);
      } else {
        await _run(helper, {
          'operation': request.operation,
          'wake': ?request.wake,
        });
      }
      if (_current(session)) await _client.answerDeviceTool(request, 'done');
    } on ORClientFailure {
      _approvedPorts.remove(request.id);
    } catch (error) {
      if (!_current(session)) return;
      final message = error is ProcessException ? error.message.trim() : '';
      _reportError(message.length > 300 ? message.substring(0, 300) : message);
      try {
        await _client.answerDeviceTool(request, 'failed');
      } on ORClientFailure {
        // The initiating client may already have closed.
      }
    }
  }

  Future<void> _forwardIncoming(
    StoredSession session,
    IncomingDeviceTool request,
  ) async {
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        request.port!,
        timeout: const Duration(seconds: 3),
      );
      if (!_current(session)) {
        socket.destroy();
        return;
      }
      final stream = _ToolStream(socket);
      _hostStreams.add(stream);
      try {
        await stream.run(session, 'streams', request.id);
      } finally {
        _hostStreams.remove(stream);
      }
    } on SocketException {
      // The target's service stopped or is not listening on IPv4 loopback.
    }
  }

  bool _current(StoredSession session) {
    final current = _client.session;
    return current?.token == session.token && current?.server == session.server;
  }

  Future<DevicePortMapping> openMapping(
    String device,
    int local,
    int remote,
  ) async {
    final session = _client.session;
    if (session == null) {
      throw const ORClientFailure(ORClientFailure.notAuthenticated);
    }
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, local);
    try {
      final ticket = await _client.requestDeviceTool(
        device,
        'map',
        port: remote,
      );
      if (ticket == null || !_current(session)) {
        throw const ORClientFailure(ORClientFailure.superseded);
      }
      final mapping = DevicePortMapping._(_client, session, socket, ticket);
      _mappings.add(mapping);
      unawaited(mapping.done.then((_) => _mappings.remove(mapping)));
      return mapping;
    } catch (_) {
      await socket.close();
      rethrow;
    }
  }

  void stop() {
    _epoch++;
    _profileTimeout?.cancel();
    _profileTimeout = null;
    _profile?.complete(null);
    _profile = null;
    _helper = null;
    _approvedPorts.clear();
    for (final stream in _hostStreams.toList()) {
      stream.close();
    }
    for (final mapping in _mappings.toList()) {
      unawaited(mapping.close());
    }
  }
}

class DevicePortMapping {
  DevicePortMapping._(this._client, this._session, this._socket, this._ticket) {
    _socket.listen(_connect, onError: (Object _) => unawaited(close()));
    _expiry = Timer(
      Duration(
        seconds:
            _ticket.expires - DateTime.now().millisecondsSinceEpoch ~/ 1000,
      ),
      () => unawaited(close()),
    );
  }

  final OpenRemoteClient _client;
  final StoredSession _session;
  final ServerSocket _socket;
  final DeviceTunnelTicket _ticket;
  final _streams = <_ToolStream>{};
  final _closed = Completer<void>();
  late final Timer _expiry;

  int get localPort => _socket.port;
  Future<void> get done => _closed.future;

  Future<void> _connect(Socket socket) async {
    if (_closed.isCompleted || _streams.length >= 8) {
      socket.destroy();
      return;
    }
    final stream = _ToolStream(socket);
    _streams.add(stream);
    try {
      await stream.run(_session, 'tunnels', _ticket.id);
    } finally {
      _streams.remove(stream);
    }
  }

  Future<void> close() async {
    if (_closed.isCompleted) return;
    _closed.complete();
    _expiry.cancel();
    for (final stream in _streams.toList()) {
      stream.close();
    }
    await _socket.close();
    final current = _client.session;
    if (current?.server == _session.server &&
        current?.token == _session.token) {
      try {
        await _client.closeDeviceTunnel(_ticket);
      } on ORClientFailure {
        // The broker enforces expiry even if the client disconnected.
      }
    }
  }
}

class _ToolStream {
  _ToolStream(this._socket) {
    _socket.done.ignore();
  }

  final Socket _socket;
  WebSocket? _ws;
  bool _closed = false;

  Future<void> run(StoredSession session, String route, String id) async {
    final origin = Uri.parse(session.server);
    final url = origin.replace(
      scheme: origin.scheme == 'https' ? 'wss' : 'ws',
      path: '${origin.path}/api/account/tools/$route/$id',
    );
    final http = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..findProxy = (uri) => OpenRemoteClient.isPrivateHost(uri.host)
          ? 'DIRECT'
          : HttpClient.findProxyFromEnvironment(uri);
    StreamIterator<dynamic>? incoming;
    try {
      final ws = await WebSocket.connect(
        url.toString(),
        headers: {'Authorization': 'Bearer ${session.token}'},
        customClient: http,
        compression: CompressionOptions.compressionOff,
      );
      if (_closed) {
        await ws.close();
        return;
      }
      _ws = ws;
      incoming = StreamIterator<dynamic>(ws);
      if (!await incoming.moveNext().timeout(const Duration(seconds: 10)) ||
          incoming.current != 'ready') {
        return;
      }
      await Future.wait([
        _fromTarget(incoming),
        _toTarget(ws),
      ], eagerError: true);
    } catch (_) {
      // The TCP client observes its own connection closing.
    } finally {
      close();
      if (incoming != null) await incoming.cancel();
      http.close(force: true);
    }
  }

  Future<void> _fromTarget(StreamIterator<dynamic> incoming) async {
    while (await incoming.moveNext()) {
      final message = incoming.current;
      if (message == 'eof') {
        await _socket.close();
        return;
      }
      if (message is! List<int>) {
        throw const FormatException('Invalid TCP frame');
      }
      _socket.add(message);
      await _socket.flush();
    }
    throw const SocketException('Mapping disconnected');
  }

  Future<void> _toTarget(WebSocket ws) async {
    const chunk = 32 * 1024;
    await ws.addStream(
      _socket.expand((bytes) sync* {
        for (var start = 0; start < bytes.length; start += chunk) {
          final end = start + chunk;
          yield bytes.sublist(start, end < bytes.length ? end : bytes.length);
        }
      }),
    );
    ws.add('eof');
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _socket.destroy();
    _ws?.close().ignore();
  }
}
