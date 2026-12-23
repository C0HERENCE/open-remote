// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of '../openremote_client.dart';

/// Account authentication, password reset, two-factor authentication, and QR
/// sign-in endpoints on [OpenRemoteClient].
mixin _OpenRemoteAuthMixin on _OpenRemoteClientBase {
  /// Requests a single-use graphic captcha PNG for email code sending.
  Future<CaptchaChallenge> requestCaptcha() async {
    final generation = _generation;
    final (_, body) = await _send('POST', '/api/accounts/captcha');
    if (generation != _generation) {
      throw const ORClientFailure(ORClientFailure.superseded);
    }
    final m = OpenRemoteClient._decode(body);
    if (m is! Map ||
        m['id'] is! String ||
        !_captchaIdPattern.hasMatch(m['id'] as String) ||
        m['image'] is! String ||
        m['expires'] is! int ||
        (m['expires'] as int) <= OpenRemoteClient._now()) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    final Uint8List image;
    try {
      image = base64Decode(m['image'] as String);
    } catch (_) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    if (image.length < 8 ||
        image[0] != 0x89 ||
        image[1] != 0x50 ||
        image[2] != 0x4E ||
        image[3] != 0x47) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return CaptchaChallenge(
      id: m['id'] as String,
      image: image,
      expires: m['expires'] as int,
    );
  }

  /// Sends a 6-digit registration verification code to [email] after solving
  /// the graphic captcha ([captchaId], [captchaCode]).
  Future<EmailCodeTicket> sendRegisterCode({
    required String email,
    required String captchaId,
    required String captchaCode,
  }) => _sendEmailCode('/api/accounts/register/code', email, captchaId, captchaCode);

  /// Requests a reset code for the account's email after solving the captcha.
  Future<EmailCodeTicket> sendPasswordResetCode({
    required String email,
    required String captchaId,
    required String captchaCode,
  }) => _sendEmailCode('/api/accounts/password/reset/code', email, captchaId, captchaCode);

  Future<EmailCodeTicket> _sendEmailCode(
    String path,
    String email,
    String captchaId,
    String captchaCode,
  ) async {
    final addr = email.trim().toLowerCase();
    final answer = captchaCode.trim();
    if (!isValidEmail(addr) ||
        !_captchaIdPattern.hasMatch(captchaId) ||
        answer.isEmpty) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    final generation = _generation;
    final (_, body) = await _send(
      'POST',
      path,
      json: {'email': addr, 'captchaId': captchaId, 'captchaCode': answer},
    );
    if (generation != _generation) {
      throw const ORClientFailure(ORClientFailure.superseded);
    }
    final m = OpenRemoteClient._decode(body);
    if (m is! Map ||
        m['expires'] is! int ||
        (m['expires'] as int) <= OpenRemoteClient._now() ||
        m['cooldown'] is! int ||
        (m['cooldown'] as int) <= 0) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return EmailCodeTicket(
      expires: m['expires'] as int,
      cooldown: m['cooldown'] as int,
    );
  }

  /// Changes the password after verifying the emailed code. The account's
  /// previous login sessions expire and sign-in is required again.
  Future<void> resetPassword({
    required String email,
    required String code,
    required String password,
  }) async {
    final addr = email.trim().toLowerCase();
    final answer = code.trim();
    final length = password.runes.length;
    if (!isValidEmail(addr) || length < minPasswordLength || length > maxPasswordLength) {
      throw const ORClientFailure(ORClientFailure.invalidCredentials);
    }
    if (!isValidEmailCode(answer)) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    final generation = _generation;
    final (status, _) = await _send(
      'POST',
      '/api/accounts/password/reset',
      json: {'email': addr, 'code': answer, 'password': password},
    );
    if (generation != _generation) {
      throw const ORClientFailure(ORClientFailure.superseded);
    }
    if (status != 204) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
  }

  /// Signs in with email + password, or registers and signs in when [register]
  /// is true (requiring the 6-digit email verification [code]).
  Future<AccountSession> authenticate(
    String email,
    String password, {
    required bool register,
    String? code,
  }) async {
    final origin = _requireServer();
    _reset();
    final generation = _generation;
    final addr = email.trim().toLowerCase();
    final length = utf8.encode(password).length;
    final chars = password.runes.length;
    final trimmedCode = code?.trim();
    if (!isValidEmail(addr) ||
        length == 0 ||
        length > 256 ||
        (register &&
            (chars < minPasswordLength || chars > maxPasswordLength))) {
      throw const ORClientFailure(ORClientFailure.invalidCredentials);
    }
    if (register && (trimmedCode == null || !isValidEmailCode(trimmedCode))) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    final (_, body) = await _send(
      'POST',
      register ? '/api/accounts/register' : '/api/accounts/login',
      json: {
        'user': addr,
        'password': password,
        if (register) 'code': trimmedCode,
        'device': ?device?.toJson(),
      },
    );
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    final reply = OpenRemoteClient._decode(body);
    if (!register && reply is Map && reply['twoFactorRequired'] == true) {
      final ticket = reply['ticket'], expires = reply['expires'];
      if (ticket is! String ||
          !_tokenPattern.hasMatch(ticket) ||
          expires is! int ||
          expires <= OpenRemoteClient._now()) {
        throw const ORClientFailure(ORClientFailure.invalidResponse);
      }
      throw TwoFactorChallenge(user: addr, ticket: ticket, expires: expires);
    }
    return _acceptSession(reply, expectUser: addr);
  }

  /// Finishes a sign-in that needs a second factor: [code] is the 6-digit
  /// code from the authenticator or a recovery code. Wrong codes fail with
  /// `http_401` (a new ticket is needed once it expires or the account
  /// locks: `http_423`).
  Future<AccountSession> completeTwoFactor(
    TwoFactorChallenge challenge,
    String code,
  ) async {
    final origin = _requireServer();
    final generation = _generation;
    final answer = code.trim();
    if (!isValidTwoFactorCode(answer)) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    final (_, body) = await _send(
      'POST',
      '/api/accounts/login/2fa',
      json: {'ticket': challenge.ticket, 'code': answer},
    );
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    return _acceptSession(OpenRemoteClient._decode(body), expectUser: challenge.user);
  }

  /// Starts adding the account to an authenticator app.
  Future<TwoFactorSetup> setupTwoFactor() async {
    final token = _requireToken();
    final generation = _generation;
    final (_, body) = await _send('POST', '/api/account/2fa/setup', token: token);
    if (generation != _generation)
      throw const ORClientFailure(ORClientFailure.superseded);
    final m = OpenRemoteClient._decode(body);
    if (m is! Map ||
        m['secret'] is! String ||
        m['uri'] is! String ||
        !(m['uri'] as String).startsWith('otpauth://totp/') ||
        m['expires'] is! int) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return TwoFactorSetup(
      secret: m['secret'] as String,
      uri: m['uri'] as String,
      expires: m['expires'] as int,
    );
  }

  /// Confirms the setup with a code from the authenticator. The server ends
  /// every other sign-in and gives this client a new session (adopted here;
  /// the caller must save it and reconnect presence). Returns the recovery
  /// codes, shown once.
  Future<List<String>> enableTwoFactor(String code) async {
    final token = _requireToken();
    final generation = _generation;
    final user = _user;
    final (_, body) = await _send(
      'POST',
      '/api/account/2fa/enable',
      token: token,
      json: {'code': code.trim()},
    );
    if (generation != _generation)
      throw const ORClientFailure(ORClientFailure.superseded);
    final m = OpenRemoteClient._decode(body);
    if (m is! Map) throw const ORClientFailure(ORClientFailure.invalidResponse);
    final codes = _recoveryCodes(m['recoveryCodes']);
    _presence?.close();
    _presence = null;
    _generation++;
    _acceptSession(m['session'], expectUser: user);
    return codes;
  }

  /// Turns two-factor sign-in off; needs the password and a current code
  /// (or a recovery code).
  Future<void> disableTwoFactor(String password, String code) async {
    final token = _requireToken();
    await _send(
      'POST',
      '/api/account/2fa/disable',
      token: token,
      json: {'password': password, 'code': code.trim()},
    );
  }

  /// Replaces every recovery code after checking [code].
  Future<List<String>> regenerateRecoveryCodes(String code) async {
    final token = _requireToken();
    final generation = _generation;
    final (_, body) = await _send(
      'POST',
      '/api/account/2fa/recovery',
      token: token,
      json: {'code': code.trim()},
    );
    if (generation != _generation)
      throw const ORClientFailure(ORClientFailure.superseded);
    final m = OpenRemoteClient._decode(body);
    if (m is! Map) throw const ORClientFailure(ORClientFailure.invalidResponse);
    return _recoveryCodes(m['recoveryCodes']);
  }

  static List<String> _recoveryCodes(Object? value) {
    if (value is! List ||
        value.isEmpty ||
        value.length > 20 ||
        value.any((c) => c is! String || !isValidTwoFactorCode(c))) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return List.unmodifiable(value.cast<String>());
  }

  /// Revokes the session. The local token is dropped even if the server
  /// call fails.
  Future<void> signOut() async {
    final token = _token;
    _reset();
    if (token == null || _origin == null) return;
    try {
      await _send('DELETE', '/api/account/session', token: token);
    } on ORClientFailure {
      // Already signed out locally.
    }
  }

  // ---- QR sign-in -------------------------------------------------------

  /// Desktop: asks the server for a code to show. [platform] is one of
  /// `macos`, `windows`, `linux`, `android`.
  Future<QrTicket> startQr({
    required String deviceName,
    required String platform,
  }) async {
    final origin = _requireServer();
    final (_, body) = await _send(
      'POST',
      '/api/accounts/qr/start',
      json: {'name': deviceName, 'platform': platform, 'id': ?device?.id},
    );
    final m = OpenRemoteClient._decode(body);
    if (m is! Map ||
        m['code'] is! String ||
        !_qrCodePattern.hasMatch(m['code'] as String) ||
        m['poll'] is! String ||
        !_tokenPattern.hasMatch(m['poll'] as String) ||
        m['check'] is! String ||
        m['expires'] is! int) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    final code = m['code'] as String;
    return QrTicket(
      code: code,
      poll: m['poll'] as String,
      check: m['check'] as String,
      expires: m['expires'] as int,
      link: origin.replace(path: '${origin.path}/authorize', fragment: 'scan=$code'),
    );
  }

  /// Desktop: returns the session once the phone approved, null while still
  /// waiting. Throws [ORClientFailure.expired] when the code is gone.
  Future<AccountSession?> claimQr(QrTicket ticket) async {
    final origin = _requireServer();
    final generation = _generation;
    final (status, body) = await _send(
      'POST',
      '/api/accounts/qr/claim',
      json: {'code': ticket.code, 'poll': ticket.poll},
    );
    if (status == 202) return null;
    if (generation != _generation || origin != _origin)
      throw const ORClientFailure(ORClientFailure.superseded);
    _reset();
    return _acceptSession(OpenRemoteClient._decode(body));
  }

  /// Desktop: abandons a code (window closed, switched to password).
  Future<void> cancelQr(QrTicket ticket) async {
    try {
      await _send(
        'POST',
        '/api/accounts/qr/cancel',
        json: {'code': ticket.code, 'poll': ticket.poll},
      );
    } on ORClientFailure {
      // Expires on its own.
    }
  }

  /// Phone: what is asking to sign in.
  Future<QrRequest> qrInfo(String code) async {
    final (_, body) = await _send(
      'POST',
      '/api/accounts/qr/info',
      json: {'code': code},
    );
    final m = OpenRemoteClient._decode(body);
    final device = m is Map ? m['device'] : null;
    if (m is! Map ||
        device is! Map ||
        device['name'] is! String ||
        device['platform'] is! String ||
        m['check'] is! String) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return QrRequest(
      deviceName: device['name'] as String,
      platform: device['platform'] as String,
      check: m['check'] as String,
      expires: m['expires'] is int ? m['expires'] as int : 0,
      approved: m['approved'] == true,
    );
  }

  /// Phone: signs the desktop in to this account.
  Future<void> approveQr(String code) async {
    final token = _requireToken();
    await _send(
      'POST',
      '/api/accounts/qr/approve',
      token: token,
      json: {'code': code},
    );
  }
}
