// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of '../openremote_client.dart';

/// A device registered to the signed-in account.
class RemoteDevice {
  const RemoteDevice({
    required this.id,
    this.assistId,
    required this.name,
    required this.platform,
    required this.online,
    required this.busy,
    required this.accepts,
    this.renamed = false,
    this.filesOnline = false,
    this.displayReady = false,
    this.lanBusy = false,
    this.lastSeen = 0,
    this.wallpaperVersion,
    this.quickLaunchVersion,
    this.controllerId,
    this.controllerName,
    this.controllerPlatform,
    this.details,
    this.tools = false,
    this.canWake = false,
    this.software,
  });

  /// While [busy]: the device on the account in the session with it.
  final String? controllerId, controllerName, controllerPlatform;

  /// 32 lowercase hex characters.
  final String id;

  /// 9-digit remote assistance ID, if assigned by the server.
  final String? assistId;
  final String name;

  /// `macos`, `windows`, `linux`, `android`, `ios`, … as sent by the server.
  final String platform;
  /// Account-defined names must be displayed verbatim, even if they look like hostnames.
  final bool renamed;
  final bool online, busy, accepts;
  final bool filesOnline, displayReady;
  /// A LAN session is occupying this desktop. The account cannot end it.
  final bool lanBusy;

  /// Unix seconds; 0 when unknown.
  final int lastSeen;
  final String? wallpaperVersion, quickLaunchVersion;
  final DeviceDetails? details;
  final bool tools, canWake;
  final DeviceSoftware? software;

  /// Online, not in another session and accepting requests.
  bool get available => online && accepts && !busy;
}

/// A short-lived invitation from a desktop to this device's display receiver.
class SecondDisplayInvite {
  const SecondDisplayInvite(this.id, this.host, this.name, this.profile, this.expires);

  final String id, host, name, profile;
  final DateTime expires;

  static SecondDisplayInvite? fromJson(Object? json) {
    if (json case {
      'id': final String id,
      'host': final String host,
      'name': final String name,
      'profile': final String profile,
      'expires': final int expires,
    }) {
      final validId = RegExp(r'^[a-f0-9]{32}$');
      final now = DateTime.now();
      final nowSeconds = now.millisecondsSinceEpoch ~/ 1000;
      if (validId.hasMatch(id) && validId.hasMatch(host) &&
          name.isNotEmpty && name.runes.length <= 48 &&
          const {'uhd', 'balanced', 'smooth'}.contains(profile) &&
          expires > nowSeconds && expires <= nowSeconds + 120) {
        return SecondDisplayInvite(id, host, name, profile,
          DateTime.fromMillisecondsSinceEpoch(expires * 1000));
      }
    }
    return null;
  }
}

/// Hardware and OS details reported by a device. Every field is optional.
class DeviceDetails {
  const DeviceDetails({
    this.cpu,
    this.network,
    this.memoryBytes,
    this.osVersion,
    this.gpu,
    this.mainboard,
  });

  final String? cpu, network, osVersion, gpu, mainboard;
  final int? memoryBytes;
  static final _controlCharacters = RegExp(r'[\x00-\x1f\x7f-\x9f]');

  Map<String, Object> toJson() => {
    'cpu': ?cpu,
    'network': ?network,
    'memoryBytes': ?memoryBytes,
    'osVersion': ?osVersion,
    'gpu': ?gpu,
    'mainboard': ?mainboard,
  };

  static DeviceDetails? fromJson(Object? value) {
    if (value is! Map) return null;
    String? field(String key) {
      final raw = value[key];
      if (raw is! String) return null;
      final text = raw.trim();
      return text.isNotEmpty &&
              text.runes.length <= 160 &&
              !_controlCharacters.hasMatch(text)
          ? text
          : null;
    }

    final memory = value['memoryBytes'];
    final details = DeviceDetails(
      cpu: field('cpu'),
      network: field('network'),
      memoryBytes: memory is int && memory > 0 ? memory : null,
      osVersion: field('osVersion'),
      gpu: field('gpu'),
      mainboard: field('mainboard'),
    );
    return details.toJson().isEmpty ? null : details;
  }
}

/// Remote assistance settings for one of this account's devices.
class AssistSettings {
  const AssistSettings({
    required this.deviceId,
    required this.assistId,
    required this.enabled,
    required this.verifyMode,
    required this.refreshPolicy,
    required this.tempCode,
    required this.tempCodeAt,
    required this.hasFixedPassword,
  });

  static const verifyTempOnly = 'temp_only';
  static const verifyTempAndFixed = 'temp_and_fixed';
  static const verifyAllowNoCode = 'allow_no_code';

  static const refreshAfterSession = 'after_session';
  static const refreshDaily = 'daily';
  static const refreshManual = 'manual';

  final String deviceId;
  final String assistId;
  final bool enabled;
  final String verifyMode;
  final String refreshPolicy;
  final String tempCode;
  final int tempCodeAt;
  final bool hasFixedPassword;
}

/// A bookmarked partner device saved on the signed-in account.
class FavoriteDevice {
  const FavoriteDevice({
    required this.assistId,
    this.alias = '',
    this.name = '',
    this.platform = '',
    required this.online,
    required this.busy,
    required this.acceptsAssist,
    required this.hasSavedCode,
    this.addedAt = 0,
    this.lastUsedAt = 0,
  });

  final String assistId;
  final String alias;
  final String name;
  final String platform;
  final bool online;
  final bool busy;
  final bool acceptsAssist;
  final bool hasSavedCode;
  final int addedAt;
  final int lastUsedAt;

  bool get available => online && acceptsAssist && !busy;
  String get displayName => alias.isNotEmpty
      ? alias
      : (name.isNotEmpty ? name : formatAssistId(assistId));
}

class AccountSession {
  const AccountSession({required this.user, required this.expires});
  final String user;

  /// Unix seconds.
  final int expires;
}

/// This installation, sent when signing in. Signing in binds it to the
/// account until it is deleted there (which also ends its sessions).
class LocalDevice {
  const LocalDevice({
    required this.id,
    required this.name,
    required this.platform,
    this.details,
  });

  /// Stable 32 lowercase hex characters, generated once per installation.
  final String id;
  final String name;

  /// `macos`, `windows`, `linux`, `android`, `ios` or `web`.
  final String platform;
  final DeviceDetails? details;

  Map<String, String> toJson() => {
    'id': id,
    'name': name,
    'platform': platform,
  };
}

/// A session saved by the app so sign-in survives restarts.
class StoredSession {
  const StoredSession({
    required this.server,
    required this.user,
    required this.token,
    required this.expires,
  });
  final String server, user, token;
  final int expires;

  Map<String, Object> toJson() => {
    'server': server,
    'user': user,
    'token': token,
    'expires': expires,
  };

  static StoredSession? fromJson(Object? v) {
    if (v is! Map ||
        v['server'] is! String ||
        v['user'] is! String ||
        v['token'] is! String ||
        v['expires'] is! int) {
      return null;
    }
    return StoredSession(
      server: v['server'] as String,
      user: v['user'] as String,
      token: v['token'] as String,
      expires: v['expires'] as int,
    );
  }
}

/// A server-wide announcement pushed by an administrator.
class ServerNotification {
  const ServerNotification({
    required this.id,
    this.category = 'notice',
    required this.title,
    required this.body,
    this.url = '',
    this.linkLabel = '',
    required this.createdAt,
  });

  final String id;

  /// One of `notice`, `maintenance`, `update`, `event`.
  final String category;
  final String title;
  final String body;
  final String url;
  final String linkLabel;

  /// Unix seconds.
  final int createdAt;

  Map<String, Object?> toJson() => {
    'id': id,
    'category': category,
    'title': title,
    'body': body,
    if (url.isNotEmpty) 'url': url,
    if (linkLabel.isNotEmpty) 'linkLabel': linkLabel,
    'createdAt': createdAt,
  };

  static ServerNotification? fromJson(Object? value) {
    if (value is! Map) return null;
    final id = value['id'],
        title = value['title'],
        body = value['body'],
        createdAt = value['createdAt'];
    if (id is! String ||
        id.isEmpty ||
        title is! String ||
        title.isEmpty ||
        body is! String ||
        body.isEmpty ||
        createdAt is! int) {
      return null;
    }
    final rawCategory = value['category'];
    final category = switch (rawCategory) {
      'maintenance' || 'update' || 'event' => rawCategory as String,
      _ => 'notice',
    };
    final rawUrl = value['url'];
    final url = rawUrl is String &&
            (rawUrl.startsWith('https://') || rawUrl.startsWith('http://'))
        ? rawUrl
        : '';
    final rawLabel = value['linkLabel'];
    final linkLabel = rawLabel is String ? rawLabel.trim() : '';
    return ServerNotification(
      id: id,
      category: category,
      title: title,
      body: body,
      url: url,
      linkLabel: linkLabel,
      createdAt: createdAt,
    );
  }
}

/// The signed-in account as reported by the server.
class AccountInfo {
  const AccountInfo({
    required this.user,
    required this.devices,
    required this.deviceLimit,
    this.twoFactor = false,
    this.recoveryRemaining = 0,
    this.admin = false,
    this.wallpaperUploadEnabled = false,
  });
  final String user;

  /// Devices bound to the account, and how many it may bind.
  final int devices, deviceLimit;

  /// Two-factor sign-in is on; [recoveryRemaining] unused recovery codes.
  final bool twoFactor;
  final int recoveryRemaining;

  /// The account may use the server's /admin console.
  final bool admin;

  /// Only an explicit opt-in by the server permits account wallpaper uploads.
  final bool wallpaperUploadEnabled;
}

/// Thrown by [OpenRemoteClient.authenticate] when the password was right
/// and the account has two-factor sign-in on. Pass it with a code to
/// [OpenRemoteClient.completeTwoFactor] within [expires].
class TwoFactorChallenge implements Exception {
  const TwoFactorChallenge({
    required this.user,
    required this.ticket,
    required this.expires,
  });
  final String user, ticket;

  /// Unix seconds.
  final int expires;

  @override
  String toString() => 'TwoFactorChallenge($user)';
}

/// A pending authenticator setup: show [uri] as a QR code and [secret] for
/// manual entry, then confirm with a code ([OpenRemoteClient.enableTwoFactor]).
class TwoFactorSetup {
  const TwoFactorSetup({
    required this.secret,
    required this.uri,
    required this.expires,
  });
  final String secret, uri;
  final int expires;

  /// [secret] in groups of four for reading aloud or typing.
  String get groupedSecret => [
    for (var i = 0; i < secret.length; i += 4)
      secret.substring(i, i + 4 > secret.length ? secret.length : i + 4),
  ].join(' ');
}

/// A TOTP code (6 digits) or a recovery code (`xxxxx-xxxxx`).
bool isValidTwoFactorCode(String code) {
  final c = code.trim().toLowerCase().replaceAll(RegExp(r'[\s-]'), '');
  return RegExp(r'^[0-9]{6}$').hasMatch(c) ||
      RegExp(r'^[a-z2-7]{10}$').hasMatch(c);
}

/// Code shown by the desktop. Encode [link] as the QR image: the phone app
/// reads the code from it, and a plain camera app opens the server's
/// approval page.
class QrTicket {
  const QrTicket({
    required this.code,
    required this.poll,
    required this.check,
    required this.expires,
    required this.link,
  });
  final String code;

  /// Secret used only by the desktop to collect the session.
  final String poll;

  /// Six characters both screens show so the user can compare them.
  final String check;
  final int expires;
  final Uri link;
}

/// What the phone sees after scanning.
class QrRequest {
  const QrRequest({
    required this.deviceName,
    required this.platform,
    required this.check,
    required this.expires,
    required this.approved,
  });
  final String deviceName, platform, check;
  final int expires;
  final bool approved;
}

/// A scanned QR link: which server and which code.
class QrScan {
  const QrScan(this.server, this.code);
  final Uri server;
  final String code;

  /// Parses an OpenRemote authorization URL on a valid server origin.
  static QrScan? parse(String text) {
    final input = text.trim();
    if (input.length > 2048) return null;
    final uri = Uri.tryParse(input);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        !uri.path.endsWith('/authorize') ||
        (uri.scheme != 'https' && uri.scheme != 'http')) {
      return null;
    }
    final fragment = uri.fragment;
    if (!fragment.startsWith('scan=')) return null;
    final code = fragment.substring(5);
    if (!_qrCodePattern.hasMatch(code)) return null;
    try {
      final origin = OpenRemoteClient.normalizeServer(
        '${uri.scheme}://${uri.authority}${uri.path.substring(0, uri.path.length - '/authorize'.length)}',
      );
      return QrScan(origin, code);
    } on ORClientFailure {
      return null;
    }
  }
}

/// Graphic captcha challenge required before sending an email code.
class CaptchaChallenge {
  const CaptchaChallenge({
    required this.id,
    required this.image,
    required this.expires,
  });
  final String id;

  /// PNG image bytes.
  final Uint8List image;

  /// Unix seconds.
  final int expires;
}

/// Confirmation returned after the server accepts an email code request.
class EmailCodeTicket {
  const EmailCodeTicket({required this.expires, required this.cooldown});

  /// Unix seconds.
  final int expires;

  /// Seconds before another code may be requested for the same email.
  final int cooldown;
}

/// Failure with a stable [code] and, when the server sent one, its
/// user-facing [message] (Chinese on the reference server).
class ORClientFailure implements Exception {
  const ORClientFailure(this.code, [this.message, this.cause]);
  final String code;

  /// Text from the server, shown as is.
  final String? message;

  /// For [network]: the underlying error (e.g. "Connection refused",
  /// "No route to host"), to tell a blocked connection from a down server.
  final String? cause;

  static const invalidServer = 'invalid_server';
  static const invalidCredentials = 'invalid_credentials';
  static const notAuthenticated = 'not_authenticated';
  static const network = 'network';
  static const superseded = 'superseded';
  static const invalidResponse = 'invalid_response';
  static const expired = 'expired';
  static const invalidRequest = 'invalid_request';

  @override
  String toString() =>
      'ORClientFailure($code${message == null ? '' : ': $message'})';
}

final _idPattern = RegExp(r'^[a-f0-9]{32}$');
final _assistIdPattern = RegExp(r'^[0-9]{9}$');
final _tokenPattern = RegExp(r'^[a-f0-9]{64}$');
final _qrCodePattern = RegExp(r'^[a-f0-9]{48}$');
final _captchaIdPattern = RegExp(r'^[a-f0-9]{32}$');
final _emailCodePattern = RegExp(r'^[0-9]{6}$');

/// Strips whitespace and hyphens from a 9-digit assist ID.
String normalizeAssistId(String raw) =>
    raw.trim().replaceAll(RegExp(r'[\s-]+'), '');

/// Formats a 9-digit assist ID as `472 033 235`.
String formatAssistId(String raw) {
  final n = normalizeAssistId(raw);
  if (!_assistIdPattern.hasMatch(n)) return raw;
  return '${n.substring(0, 3)} ${n.substring(3, 6)} ${n.substring(6, 9)}';
}

/// Whether [raw] normalizes to a valid 9-digit assist ID.
bool isValidAssistId(String raw) =>
    _assistIdPattern.hasMatch(normalizeAssistId(raw));

final _emailPattern = RegExp(
  r'^[a-z0-9](?:[a-z0-9._%+-]{0,62}[a-z0-9])?@[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$',
);

/// Whether [input] is a valid account email address accepted by the server.
bool isValidEmail(String input) {
  final email = input.trim().toLowerCase();
  if (email.isEmpty || email.length > 254 || !_emailPattern.hasMatch(email))
    return false;
  final at = email.indexOf('@');
  return at > 0 && !email.substring(0, at).contains('..');
}

/// Whether [input] is a 6-digit numeric email verification code.
bool isValidEmailCode(String input) => _emailCodePattern.hasMatch(input.trim());

/// Minimum password length the reference server accepts at registration.
/// Password length for new accounts, in characters (sign-in accepts any
/// length up to 256 bytes).
const minPasswordLength = 6;
const maxPasswordLength = 18;
