// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of '../openremote_client.dart';

/// Account devices, remote assistance, favorites, and wallpaper endpoints on
/// [OpenRemoteClient].
mixin _OpenRemoteDevicesMixin on _OpenRemoteClientBase {
  /// Devices registered to the account.
  Future<List<RemoteDevice>> devices() async {
    final origin = _requireServer();
    final token = _requireToken();
    final generation = _generation;
    final (_, body) = await _send('GET', '/api/account/devices', token: token);
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    final values = OpenRemoteClient._decode(body);
    if (values is! List || values.length > 64)
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    return List.unmodifiable([
      for (final v in values)
        if (v is Map &&
            v['id'] is String &&
            _idPattern.hasMatch(v['id'] as String) &&
            v['name'] is String &&
            (v['name'] as String).isNotEmpty &&
            (v['name'] as String).runes.length <= 48 &&
            v['platform'] is String &&
            v['online'] is bool &&
            v['busy'] is bool &&
            v['accepts'] is bool)
          RemoteDevice(
            id: v['id'] as String,
            assistId:
                v['assistId'] is String &&
                    _assistIdPattern.hasMatch(v['assistId'] as String)
                ? v['assistId'] as String
                : null,
            name: v['name'] as String,
            renamed: v['renamed'] == true,
            platform: v['platform'] as String,
            online: v['online'] as bool,
            busy: v['busy'] as bool,
            accepts: v['accepts'] as bool,
            filesOnline: v['filesOnline'] == true,
            displayReady: v['displayReady'] == true,
            lanBusy: v['lanBusy'] == true,
            lastSeen: v['lastSeen'] is int ? v['lastSeen'] as int : 0,
            details: DeviceDetails.fromJson(v['details']),
            tools: v['tools'] == true,
            canWake: v['canWake'] == true,
            software: DeviceSoftware.fromJson(v),
            wallpaperVersion: _wallpaperVersion(v['wallpaper']),
            quickLaunchVersion: _wallpaperVersion(v['quickLaunch']),
            controllerId:
                v['controllerId'] is String &&
                    _idPattern.hasMatch(v['controllerId'] as String)
                ? v['controllerId'] as String
                : null,
            controllerName: v['controller'] is Map
                ? (v['controller'] as Map)['name'] as String?
                : null,
            controllerPlatform: v['controller'] is Map
                ? (v['controller'] as Map)['platform'] as String?
                : null,
          )
        else
          throw const ORClientFailure(ORClientFailure.invalidResponse),
    ]);
  }

  /// Server-wide notifications published by administrators.
  Future<List<ServerNotification>> notifications() async {
    final origin = _requireServer();
    final token = _requireToken();
    final generation = _generation;
    final (_, body) = await _send(
      'GET',
      '/api/account/notifications',
      token: token,
    );
    if (generation != _generation || origin != _origin) {
      throw const ORClientFailure(ORClientFailure.superseded);
    }
    final values = OpenRemoteClient._decode(body);
    if (values is! List || values.length > 100) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return List.unmodifiable([
      for (final v in values)
        if (ServerNotification.fromJson(v) case final item?) item,
    ]);
  }

  /// Account name and bound-device count.
  Future<AccountInfo> account() async {
    final origin = _requireServer();
    final token = _requireToken();
    final generation = _generation;
    final (_, body) = await _send('GET', '/api/account', token: token);
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    final v = OpenRemoteClient._decode(body);
    if (v is! Map ||
        v['user'] is! String ||
        v['devices'] is! int ||
        v['deviceLimit'] is! int) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return AccountInfo(
      user: v['user'] as String,
      devices: v['devices'] as int,
      deviceLimit: v['deviceLimit'] as int,
      twoFactor: v['twoFactor'] == true,
      recoveryRemaining: v['recoveryRemaining'] is int
          ? v['recoveryRemaining'] as int
          : 0,
      admin: v['admin'] == true,
      wallpaperUploadEnabled: v['wallpaperUploadEnabled'] == true,
    );
  }

  /// Renames a device on the account (1–48 characters). The device keeps
  /// this name when it registers again.
  Future<void> renameDevice(String id, String name) async {
    final token = _requireToken();
    final trimmed = name.trim();
    if (!_idPattern.hasMatch(id) ||
        trimmed.isEmpty ||
        trimmed.runes.length > 48) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    await _send(
      'PATCH',
      '/api/account/devices/$id',
      token: token,
      json: {'name': trimmed},
    );
  }

  /// Unbinds an offline device from the account. Online devices are refused
  /// (`http_409`).
  Future<void> removeDevice(String id) async {
    final token = _requireToken();
    if (!_idPattern.hasMatch(id))
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    await _send('DELETE', '/api/account/devices/$id', token: token);
  }

  /// Ends the session device [id] is serving ("断开远控").
  Future<void> disconnect(String id) async {
    final token = _requireToken();
    if (!_idPattern.hasMatch(id))
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    await _send('POST', '/api/account/devices/$id/disconnect', token: token);
  }

  /// Ends the session device [id] is serving so this client can connect
  /// ("接管设备"); completes once the device accepts sessions again.
  Future<void> takeOver(String id) async {
    final token = _requireToken();
    if (!_idPattern.hasMatch(id))
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    await _send('POST', '/api/account/devices/$id/takeover', token: token);
  }

  // ---- Remote assistance & favorite devices ----------------------------

  static AssistSettings _parseAssistSettings(Object? v) {
    if (v is! Map ||
        v['deviceId'] is! String ||
        v['assistId'] is! String ||
        v['enabled'] is! bool ||
        v['verifyMode'] is! String ||
        v['refreshPolicy'] is! String ||
        v['tempCode'] is! String) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return AssistSettings(
      deviceId: v['deviceId'] as String,
      assistId: v['assistId'] as String,
      enabled: v['enabled'] as bool,
      verifyMode: v['verifyMode'] as String,
      refreshPolicy: v['refreshPolicy'] as String,
      tempCode: v['tempCode'] as String,
      tempCodeAt: v['tempCodeAt'] is int ? v['tempCodeAt'] as int : 0,
      hasFixedPassword: v['hasFixedPassword'] == true,
    );
  }

  static FavoriteDevice _parseFavoriteDevice(Object? v) {
    if (v is! Map ||
        v['assistId'] is! String ||
        !_assistIdPattern.hasMatch(v['assistId'] as String)) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return FavoriteDevice(
      assistId: v['assistId'] as String,
      alias: v['alias'] is String ? v['alias'] as String : '',
      name: v['name'] is String ? v['name'] as String : '',
      platform: v['platform'] is String ? v['platform'] as String : '',
      online: v['online'] == true,
      busy: v['busy'] == true,
      acceptsAssist: v['acceptsAssist'] == true,
      hasSavedCode: v['hasSavedCode'] == true,
      addedAt: v['addedAt'] is int ? v['addedAt'] as int : 0,
      lastUsedAt: v['lastUsedAt'] is int ? v['lastUsedAt'] as int : 0,
    );
  }

  /// Remote assistance configuration for device [deviceId] on this account.
  Future<AssistSettings> assistSettings(String deviceId) async {
    final origin = _requireServer();
    final token = _requireToken();
    if (!_idPattern.hasMatch(deviceId))
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    final generation = _generation;
    final (_, body) = await _send(
      'GET',
      '/api/account/devices/$deviceId/assist',
      token: token,
    );
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    return _parseAssistSettings(OpenRemoteClient._decode(body));
  }

  /// Updates remote assistance configuration for device [deviceId].
  /// Pass empty string `""` as [fixedPassword] to clear the fixed password.
  Future<AssistSettings> updateAssistSettings(
    String deviceId, {
    bool? enabled,
    String? verifyMode,
    String? refreshPolicy,
    String? fixedPassword,
  }) async {
    final origin = _requireServer();
    final token = _requireToken();
    if (!_idPattern.hasMatch(deviceId))
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    final generation = _generation;
    final payload = <String, Object?>{
      if (enabled != null) 'enabled': enabled,
      if (verifyMode != null) 'verifyMode': verifyMode,
      if (refreshPolicy != null) 'refreshPolicy': refreshPolicy,
      if (fixedPassword != null) 'fixedPassword': fixedPassword,
    };
    final (_, body) = await _send(
      'PUT',
      '/api/account/devices/$deviceId/assist',
      token: token,
      json: payload,
    );
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    return _parseAssistSettings(OpenRemoteClient._decode(body));
  }

  /// Generates a fresh temporary verification code for [deviceId].
  Future<AssistSettings> refreshAssistCode(String deviceId) async {
    final origin = _requireServer();
    final token = _requireToken();
    if (!_idPattern.hasMatch(deviceId))
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    final generation = _generation;
    final (_, body) = await _send(
      'POST',
      '/api/account/devices/$deviceId/assist/refresh',
      token: token,
    );
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    return _parseAssistSettings(OpenRemoteClient._decode(body));
  }

  /// Partner devices bookmarked on the signed-in account.
  Future<List<FavoriteDevice>> favorites() async {
    final origin = _requireServer();
    final token = _requireToken();
    final generation = _generation;
    final (_, body) = await _send(
      'GET',
      '/api/account/favorites',
      token: token,
    );
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    final values = OpenRemoteClient._decode(body);
    if (values is! List || values.length > 64)
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    return List.unmodifiable([for (final v in values) _parseFavoriteDevice(v)]);
  }

  /// Bookmarks a partner device by 9-digit [assistId], optional [code], and optional [alias].
  Future<FavoriteDevice> addFavorite({
    required String assistId,
    String? code,
    String? alias,
  }) async {
    final origin = _requireServer();
    final token = _requireToken();
    final normalized = normalizeAssistId(assistId);
    if (!_assistIdPattern.hasMatch(normalized))
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    final trimmedAlias = alias?.trim();
    if (trimmedAlias != null && trimmedAlias.runes.length > 48) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    final generation = _generation;
    final (_, body) = await _send(
      'POST',
      '/api/account/favorites',
      token: token,
      json: {
        'assistId': normalized,
        if (code != null && code.trim().isNotEmpty) 'code': code.trim(),
        if (trimmedAlias != null && trimmedAlias.isNotEmpty)
          'alias': trimmedAlias,
      },
    );
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    return _parseFavoriteDevice(OpenRemoteClient._decode(body));
  }

  /// Updates alias and/or stored verification code for a favorite device.
  Future<FavoriteDevice> updateFavorite(
    String assistId, {
    String? alias,
    String? code,
    bool clearCode = false,
  }) async {
    final origin = _requireServer();
    final token = _requireToken();
    final normalized = normalizeAssistId(assistId);
    if (!_assistIdPattern.hasMatch(normalized))
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    final trimmedAlias = alias?.trim();
    if (trimmedAlias != null && trimmedAlias.runes.length > 48) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    final generation = _generation;
    final (_, body) = await _send(
      'PATCH',
      '/api/account/favorites/$normalized',
      token: token,
      json: {
        if (trimmedAlias != null) 'alias': trimmedAlias,
        if (code != null) 'code': code.trim(),
        if (clearCode) 'clearCode': true,
      },
    );
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    return _parseFavoriteDevice(OpenRemoteClient._decode(body));
  }

  /// Removes a partner device from the account's favorites.
  Future<void> removeFavorite(String assistId) async {
    final token = _requireToken();
    final normalized = normalizeAssistId(assistId);
    if (!_assistIdPattern.hasMatch(normalized))
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    await _send('DELETE', '/api/account/favorites/$normalized', token: token);
  }

  static String? _wallpaperVersion(Object? v) =>
      v is String &&
          v.isNotEmpty &&
          v.length <= 32 &&
          RegExp(r'^[0-9a-z]+$').hasMatch(v)
      ? v
      : null;

  /// Uploads this device's wallpaper thumbnail (JPEG, at most 96 KiB and
  /// 1280×1280) so the account's other devices can show it. The device must
  /// be online through [startPresence] on this session.
  Future<void> uploadWallpaper(Uint8List jpeg) async {
    final origin = _requireServer();
    final token = _requireToken();
    final id = device?.id;
    if (id == null ||
        !_idPattern.hasMatch(id) ||
        jpeg.length > 96 * 1024 ||
        jpeg.length < 4) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    final request =
        http.Request(
            'PUT',
            origin.replace(path: '${origin.path}/api/account/devices/$id/wallpaper'),
          )
          ..followRedirects = false
          ..headers['Authorization'] = 'Bearer $token'
          ..headers['Content-Type'] = 'image/jpeg'
          ..bodyBytes = jpeg;
    final http.StreamedResponse response;
    try {
      response = await _client.send(request).timeout(OpenRemoteClient._timeout);
      await response.stream.drain<void>();
    } catch (e) {
      throw ORClientFailure(
        ORClientFailure.network,
        null,
        OpenRemoteClient._shortCause(e),
      );
    }
    if (response.statusCode == 401)
      throw const ORClientFailure(ORClientFailure.notAuthenticated);
    if (response.statusCode != 204 && response.statusCode != 200) {
      throw ORClientFailure('http_${response.statusCode}');
    }
  }

  /// JPEG thumbnail of the device's wallpaper, or null when unavailable.
  Future<Uint8List?> wallpaper(RemoteDevice device) async {
    final version = device.wallpaperVersion, origin = _origin, token = _token;
    if (version == null ||
        origin == null ||
        token == null ||
        !_idPattern.hasMatch(device.id))
      return null;
    final key = '${device.id}/$version';
    final cached = _wallpapers[key];
    if (cached != null) return cached;
    final bytes = await _fetchBinary(
      origin: origin,
      path: '/api/account/devices/${device.id}/wallpaper',
      token: token,
      accept: 'image/jpeg',
      limit: 96 * 1024,
      generation: _generation,
    );
    if (bytes == null || bytes.length < 4 || bytes[0] != 0xff || bytes[1] != 0xd8) {
      return null;
    }
    _wallpapers[key] = bytes;
    return bytes;
  }
}
