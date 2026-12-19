import 'dart:convert';
import 'dart:typed_data';

import '../native_auth.dart';
import '../native_passkey.dart';
import '../native_signing.dart';

/// Signed-message domain and endpoints the API fixes for the desktop client
/// kind (native-sessions.js DESKTOP_DOMAIN / DESKTOP_ENDPOINTS at API 5821c5f).
/// It is NOT the Android domain: a signature made for one kind never verifies
/// for the other.
const desktopDomain = 'otpanda-desktop-v1';

String desktopEndpoint(NativePurpose p) => switch (p) {
  NativePurpose.renew => 'POST /auth/desktop/renew',
  NativePurpose.logout => 'POST /auth/desktop/logout',
};

/// Exactly five lines joined by LF, UTF-8, no trailing newline, like the native
/// message but with the desktop domain and endpoints.
Uint8List desktopMessage({
  required NativePurpose purpose,
  required String deviceId,
  required String nonce,
  required int expiresAt,
}) => Uint8List.fromList(
  utf8.encode(
    [
      desktopDomain,
      desktopEndpoint(purpose),
      deviceId,
      nonce,
      '$expiresAt',
    ].join('\n'),
  ),
);

class _NoBrowser implements BrowserHandoff {
  const _NoBrowser();
  @override
  Future<Uri?> run(Uri url) =>
      Future.error(const NativeAuthException('platform_unsupported'));
}

class _NoGoogle implements GoogleIdTokenSource {
  const _NoGoogle();
  @override
  bool get available => false;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}

const _unsupported = NativeAuthException('platform_unsupported');

/// The desktop session. Sign-in happens only through the phone requester
/// (composed by the root), never here. This type owns what the shared session
/// controller calls on a stored desktop session: [renew] and [logout], with the
/// desktop domain and /auth/desktop/* endpoints. Every Android sign-in entry
/// is closed with `platform_unsupported`, so the Android client kind and
/// domain can never be reached from a desktop root by mistake.
class DesktopNativeAuth extends NativeAuth {
  DesktopNativeAuth({
    required super.post,
    required super.keystore,
    required super.store,
    required super.apiOrigin,
    super.recognition,
    super.now,
  }) : super(
         browser: const _NoBrowser(),
         google: const _NoGoogle(),
         launchUrl: _noLaunch,
       );

  static Uri _noLaunch(String challenge, String state) => throw _unsupported;

  NativeAuthException _failure(int status, Map<String, dynamic>? b) {
    if (status == 429) return const NativeAuthException('rate_limited');
    if (status == 503) return const NativeAuthException('unavailable');
    if (status == 400) return const NativeAuthException('invalid_request');
    if (status == 401) return const NativeAuthException('invalid_grant');
    return const NativeAuthException('protocol');
  }

  Future<({int status, Map<String, dynamic>? body})> _send(
    String path,
    Map<String, dynamic> body,
  ) async {
    try {
      return await post(path, body);
    } on NativeAuthException {
      rethrow;
    } catch (_) {
      throw const NativeAuthException('network');
    }
  }

  Future<Map<String, dynamic>> _signedDesktop(
    NativePurpose p,
    String deviceId, {
    bool pending = false,
    void Function()? requireCurrent,
  }) async {
    requireCurrent?.call();
    final r = await _send('/auth/desktop/challenge', {
      'device_id': deviceId,
      'purpose': p.name,
    });
    requireCurrent?.call();
    final n = r.body?['nonce'], x = r.body?['expires_at'];
    if (r.status != 200 ||
        r.body?['device_id'] != deviceId ||
        n is! String ||
        x is! int) {
      throw _failure(r.status, r.body);
    }
    final der = await keystore.signDer(
      desktopMessage(purpose: p, deviceId: deviceId, nonce: n, expiresAt: x),
      pending: pending,
    );
    requireCurrent?.call();
    return {
      'device_id': deviceId,
      'nonce': n,
      'expires_at': x,
      'signature': base64UrlNoPad(ecdsaDerToRaw(der)),
    };
  }

  NativeSession _sessionFrom(Map<String, dynamic>? b, String id) {
    final a = b?['access'], x = b?['access_expires_at'];
    if (a is! String || x is! int || (b?['device_id'] ?? id) != id) {
      throw const NativeAuthException('protocol');
    }
    return NativeSession(id, a, x);
  }

  @override
  Future<NativeSession?> renewRegistration(
    void Function() requireCurrent,
  ) async {
    final id = await store.readDeviceId();
    requireCurrent();
    if (id == null) return null;
    Future<({int status, Map<String, dynamic>? body})> send({
      bool pending = false,
    }) async {
      final proof = await _signedDesktop(
        NativePurpose.renew,
        id,
        pending: pending,
        requireCurrent: requireCurrent,
      );
      requireCurrent();
      final reply = await _send('/auth/desktop/renew', proof);
      requireCurrent();
      return reply;
    }

    var r = await send();
    // A 401 may be an expired or replayed nonce. Retry once; do not infer erase.
    if (r.status == 401) r = await send();
    if (r.status == 401) {
      final hasPending = await keystore.hasPendingKey();
      requireCurrent();
      if (hasPending) {
        final p = await send(pending: true);
        if (p.status == 200) {
          final s = _sessionFrom(p.body, id);
          requireCurrent();
          await keystore.commitNewKey();
          requireCurrent();
          return s;
        }
      }
    }
    if (r.status != 200) throw _failure(r.status, r.body);
    return _sessionFrom(r.body, id);
  }

  @override
  Future<Map<String, dynamic>> signedLogoutBody(
    String device,
    void Function() requireCurrent,
  ) => _signedDesktop(NativePurpose.logout, device, requireCurrent: requireCurrent);

  @override
  Future<int> postSignedLogout(Map<String, dynamic> body) async =>
      (await _send('/auth/desktop/logout', body)).status;

  /// Local material is removed only after the server answered 204. Any other
  /// answer, including 401, leaves it so logout can be retried.
  @override
  Future<bool> submitSignedLogout() async {
    final id = await store.readDeviceId();
    if (id == null) return false;
    final r = await _send(
      '/auth/desktop/logout',
      await _signedDesktop(NativePurpose.logout, id),
    );
    if (r.status != 204) throw _failure(r.status, r.body);
    return true;
  }

  // ---- closed Android entries ---------------------------------------------
  @override
  Future<NativeSession> signInWithBrowser({String? provider, bool? remember}) =>
      Future.error(_unsupported);
  @override
  Future<NativeSession> signInWithPasskey() => Future.error(_unsupported);
  @override
  Future<NativeSession> signInWithGoogle({bool? remember}) =>
      Future.error(_unsupported);
  @override
  Future<NativeSession> googleLinkFinish(PasskeyAssertionSource source) =>
      Future.error(_unsupported);
  @override
  Future<void> signupEmail(String email) => Future.error(_unsupported);
  @override
  Future<void> signupBegin(String email, String code) =>
      Future.error(_unsupported);
  @override
  Future<NativeSession> signupFinish(PasskeyCreationSource source) =>
      Future.error(_unsupported);
}
