import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show protected;

import 'native_handoff.dart';
import 'native_passkey.dart';
import 'native_signing.dart';

/// Platform adapters. Real implementations (AndroidKeystore EC P-256 key,
/// Custom Tab + App Link, Credential Manager Google sign-in) live behind
/// these so the state machine is testable with fakes.
abstract class NativeKeystore {
  /// The active renewal key's public point (65 bytes, 0x04 || X || Y),
  /// created only if none exists. Never replaces a valid key.
  Future<Uint8List> ensureKey();

  /// Generates a NEW pending key (the active key stays valid) and returns
  /// its public point. Used by every new sign-in.
  Future<Uint8List> beginNewKey();

  /// After the server accepted the new key (exchange/complete 200): the
  /// pending key becomes active and the old key is deleted.
  Future<void> commitNewKey();

  /// Drops the pending key; the active key is untouched.
  Future<void> discardNewKey();

  /// True when a pending key exists (a sign-in was interrupted between the
  /// server accepting the new key and the local commit).
  Future<bool> hasPendingKey();

  /// ECDSA-SHA256 over [message], DER encoded (as Keystore returns it).
  Future<Uint8List> signDer(Uint8List message, {bool pending = false});
  Future<void> deleteKey();
}

abstract class BrowserHandoff {
  /// Opens [url] in a Custom Tab and completes with the App Link URI that
  /// returns to the app, or null if the user cancelled.
  Future<Uri?> run(Uri url);
}

abstract class GoogleIdTokenSource {
  bool get available;

  /// Native Google sign-in with the server-issued [nonce]. Null if cancelled.
  Future<String?> idToken({required String nonce});
}

typedef GooglePickerCredential = ({String idToken, String? displayName});

/// An optional cosmetic label from the same result as the ID token.
abstract interface class GooglePickerSource implements GoogleIdTokenSource {
  Future<GooglePickerCredential?> credential({required String nonce});
}

abstract class NativeSecureStore {
  Future<String?> readDeviceId();
  Future<void> writeDeviceId(String id);
  Future<void> clear();
}

/// Opaque Google recognition secret (server-issued, <=200 chars). Hardware
/// Keystore-backed on Android, never in plain prefs or logs.
abstract class RecognitionStore {
  Future<String?> read();
  Future<void> write(String value);
  Future<void> clear();
}

class NativeAuthException implements Exception {
  const NativeAuthException(this.kind);

  /// invalid_grant, invalid_request, rate_limited, browser_required,
  /// unavailable, network, cancelled, protocol.
  final String kind;
  @override
  String toString() => 'NativeAuthException($kind)';
}

/// A signed logout was not even dispatched when there was no registration.
/// Only an actual 204 can return [NativeLogoutOutcome.confirmed] or
/// [NativeLogoutOutcome.cleanupPending]. Neither
/// confirms anything about an encrypted offline workspace.
enum NativeLogoutOutcome { noRegistration, confirmed, cleanupPending }

/// Positive remote acknowledgement with a failed local credential step.
/// The wrapper retains the original exception shape for legacy callers.
class _ConfirmedLogoutLocalFailure implements Exception {
  const _ConfirmedLogoutLocalFailure(this.error, this.stackTrace);
  final Object error;
  final StackTrace stackTrace;
}

class NativeSession {
  const NativeSession(
    this.deviceId,
    this.access,
    this.accessExpiresAt, {
    this.enrollGrant,
    this.grantAtMs,
    this.seedGrant,
    this.seedSecret,
    this._seedGrantIsFresh,
  });
  final String deviceId;
  final String access;
  final int accessExpiresAt;

  /// One-time first-enrollment grant (bearer secret, about 120 s). Only the
  /// browser exchange and Google complete responses may carry it. Memory only:
  /// never persist or log it. Absent unless the server issued one.
  final String? enrollGrant;

  /// Local time the grant arrived, to hide first-passkey set-up once it is
  /// stale (the server enforces the real expiry).
  final int? grantAtMs;

  /// One-time offline-key grant this sign-in left (about 120 s) and the secret
  /// whose hash the sign-in carried. Together they enroll this phone's offline
  /// key with no passkey prompt. Memory only: never persist or log them.
  final String? seedGrant, seedSecret;
  final bool Function()? _seedGrantIsFresh;
  bool get hasFreshSeedGrant =>
      seedGrant != null &&
      seedSecret != null &&
      _seedGrantIsFresh?.call() == true;

  NativeSession _withSeedGrant(
    String grant,
    String secret,
    bool Function() isFresh,
  ) => NativeSession(
    deviceId,
    access,
    accessExpiresAt,
    enrollGrant: enrollGrant,
    grantAtMs: grantAtMs,
    seedGrant: grant,
    seedSecret: secret,
    seedGrantIsFresh: isFresh,
  );

  /// Copy the existing deadline with the grant; renewal never starts a new one.
  NativeSession keepFreshSeedGrantFrom(NativeSession from) =>
      deviceId == from.deviceId && seedGrant == null && from.hasFreshSeedGrant
      ? _withSeedGrant(
          from.seedGrant!,
          from.seedSecret!,
          from._seedGrantIsFresh!,
        )
      : this;
}

/// JSON POST transport. Must send no cookies and no Origin header.
typedef JsonPost = Future<({int status, Map<String, dynamic>? body})> Function(
  String path,
  Map<String, dynamic> body,
);

class NativeAuth {
  NativeAuth({
    required this.post,
    required this.keystore,
    required this.browser,
    required this.google,
    required this.store,
    required this.apiOrigin,
    required this.launchUrl,
    this.passkeys,
    this.recognition,
    this.deviceLabel,
    int Function()? now,
    int Function()? elapsedMilliseconds,
  }) : _now = now ?? (() => DateTime.now().millisecondsSinceEpoch),
       _elapsedMilliseconds = elapsedMilliseconds ?? _elapsedClock();

  static int Function() _elapsedClock() {
    final clock = Stopwatch()..start();
    return () => clock.elapsedMilliseconds;
  }

  final int Function() _elapsedMilliseconds;

  NativeSession _captureSeedGrant(
    NativeSession session,
    String grant,
    String secret,
  ) {
    final issued = _elapsedMilliseconds();
    return session._withSeedGrant(grant, secret, () {
      final age = _elapsedMilliseconds() - issued;
      return age >= 0 && age < 100000;
    });
  }

  final JsonPost post;
  final NativeKeystore keystore;
  final BrowserHandoff browser;
  final GoogleIdTokenSource google;
  final NativeSecureStore store;
  final String apiOrigin;

  /// OS passkey (Credential Manager). Null or unavailable: no OS passkey.
  final PasskeyAssertionSource? passkeys;
  final RecognitionStore? recognition;

  /// The device's display label (user-set name, else model). Reported once at
  /// sign-in with the OS; display only.
  final Future<String?> Function()? deviceLabel;
  final int Function() _now;

  /// The platform report every session-creating sign-in request carries: the OS
  /// and device name, fixed for the session by the server. A label the server
  /// would refuse is dropped here: a report must never break a sign-in.
  Future<Map<String, Object?>> _platform() => platformReport(deviceLabel);

  /// Builds the URL the Custom Tab opens (the Pages app, which signs in and
  /// continues to /auth/native/approve) for a PKCE challenge and state.
  final Uri Function(String challenge, String state) launchUrl;

  Uri get _redirect => Uri.parse('$apiOrigin/app-return');

  Future<String> _newRenewalKey() async {
    final p = await keystore.beginNewKey();
    if (p.length != 65 || p[0] != 4) {
      throw const NativeAuthException('protocol');
    }
    return encodeRenewalKey(p.sublist(1, 33), p.sublist(33));
  }

  NativeAuthException _fail(int status, Map<String, dynamic>? b) {
    final e = b?['error'];
    if (status == 429) return const NativeAuthException('rate_limited');
    if (status == 409 && e == 'browser_required') {
      return const NativeAuthException('browser_required');
    }
    if (status == 503) return const NativeAuthException('unavailable');
    if (status == 400) return const NativeAuthException('invalid_request');
    if (status == 401) return const NativeAuthException('invalid_grant');
    return const NativeAuthException('protocol');
  }

  static final _grantShape = RegExp(r'^otpda_[A-Za-z0-9_-]{55}$');

  NativeSession _session(
    Map<String, dynamic>? b, [
    String? knownDevice,
    bool allowGrant = false,
  ]) {
    if (knownDevice != null &&
        b?.containsKey('device_id') == true &&
        b?['device_id'] != knownDevice) {
      // A signed renewal for one registration cannot adopt another. Some
      // normal renewal replies omit the redundant device id entirely.
      throw const NativeAuthException('protocol');
    }
    final d = b?['device_id'] ?? knownDevice,
        a = b?['access'],
        x = b?['access_expires_at'];
    if (d is! String || a is! String || x is! int) {
      throw const NativeAuthException('protocol');
    }
    // Absent key = no grant. Present must be a well-formed token (never null);
    // renewal responses never carry one, so it is ignored there.
    String? grant;
    if (allowGrant && (b?.containsKey('enroll_grant') ?? false)) {
      final g = b!['enroll_grant'];
      if (g is! String || !_grantShape.hasMatch(g)) {
        throw const NativeAuthException('protocol');
      }
      grant = g;
    }
    return NativeSession(
      d,
      a,
      x,
      enrollGrant: grant,
      grantAtMs: grant == null ? null : _now(),
    );
  }

  Future<({int status, Map<String, dynamic>? body})> _post(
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

  /// Browser path (the only path on the F-Droid flavor).
  /// [provider] 'google' asks Pages to start Google directly; [remember]
  /// carries the shared screen's checkbox. Both are optional fragment params.
  Future<NativeSession> signInWithBrowser({
    String? provider,
    bool? remember,
  }) async {
    final pkce = PkcePair.generate();
    final state = generateState();
    return _withNewKey((key) async {
      var url = launchUrl(pkce.challenge, state);
      if (provider != null || remember != null) {
        final extra = [
          if (provider != null) 'provider=$provider',
          if (provider == 'google') 'remember=1',
        ].join('&');
        url = url.replace(fragment: '${url.fragment}&$extra');
      }
      final ret = await browser.run(url);
      if (ret == null) throw const NativeAuthException('cancelled');
      final parsed = parseAppReturn(
        ret,
        apiOrigin: apiOrigin,
        expectedState: state,
      );
      if (parsed == null) throw const NativeAuthException('protocol');
      return _post('/auth/native/exchange', {
        'code': parsed.code,
        'verifier': pkce.verifier,
        'redirect_uri': _redirect.toString(),
        'renewal_key': key,
        'platform': await _platform(),
        // A browser sign-in on a native client sets the device up for offline
        // codes exactly like a passkey or Google one: ask for the enroll grant
        // here so the admission after sign-in can enroll with no extra prompt.
        'enroll': _newSeedEnroll(),
      });
    });
  }

  /// OS passkey sign-in (discoverable, user-verified). The ceremony is bound
  /// to the new renewal key. Cancel leaves everything as it was. Every server
  /// verification failure is an opaque 401 (invalid_grant).
  Future<NativeSession> signInWithPasskey() async {
    final source = passkeys;
    if (source == null || !source.available) {
      throw const NativeAuthException('unavailable');
    }
    String? issued;
    final session = await _withNewKey((key) async {
      final enroll = _newSeedEnroll();
      String? known;
      try {
        known = await recognition?.read();
      } catch (_) {
        known = null;
      }
      final b = await _post('/auth/native/passkey/begin', {
        'renewal_key': key,
        'enroll': enroll,
      });
      if (b.status != 200 || b.body == null) throw _fail(b.status, b.body);
      final String request;
      try {
        request = passkeyLoginRequestJson(b.body!, nowMs: _now());
      } on PasskeyException {
        throw const NativeAuthException('protocol');
      }
      final String? raw;
      try {
        raw = await source.get(request);
      } on PasskeyException catch (e) {
        throw NativeAuthException(
          e.code == 'cancelled' ? 'cancelled' : 'passkey_failed',
        );
      }
      if (raw == null) throw const NativeAuthException('cancelled');
      final Map<String, dynamic> response;
      try {
        response = passkeyAssertionBody(raw);
      } on PasskeyException {
        throw const NativeAuthException('protocol');
      }
      // Discoverable sign-in must carry the user handle.
      if ((response['response'] as Map)['userHandle'] is! String) {
        throw const NativeAuthException('protocol');
      }
      final r = await _post('/auth/native/passkey/complete', {
        'renewal_key': key,
        'token': b.body!['token'],
        'response': response,
        'platform': await _platform(),
        'enroll': enroll,
        if (known != null && known.isNotEmpty && known.length <= 200)
          'recognition': known,
      });
      final n = r.body?['recognition'];
      if (r.status == 200 && n is String && n.isNotEmpty && n.length <= 200) {
        issued = n;
      }
      return r;
    });
    // Storage failure must not undo a completed sign-in.
    final v = issued;
    if (v != null) {
      try {
        await recognition?.write(v);
      } catch (_) {}
    }
    return session;
  }

  /// Google flavor only. 409 browser_required means the account needs the
  /// browser path; callers fall back to [signInWithBrowser].
  Future<NativeSession> signInWithGoogle({bool? remember}) async {
    if (!google.available) throw const NativeAuthException('unavailable');
    String? issued;
    final session = await _withNewKey((key) async {
      final b = await _post('/auth/native/google/begin', const {});
      if (b.status != 200 || b.body?['nonce'] is! String) {
        throw _fail(b.status, b.body);
      }
      final nonce = b.body!['nonce'] as String;
      final source = google;
      final picked = source is GooglePickerSource
          ? await source.credential(nonce: nonce)
          : (idToken: await source.idToken(nonce: nonce), displayName: null);
      final token = picked?.idToken;
      if (token == null) throw const NativeAuthException('cancelled');
      final label = picked?.displayName?.trim();
      final name = label != null && label.isNotEmpty && label.length <= 100
          ? label
          : null;
      String? known;
      try {
        known = await recognition?.read();
      } catch (_) {
        known = null;
      }
      final platform = await _platform();
      final enroll = _newSeedEnroll();
      Map<String, dynamic> body({required bool verify, bool withName = true}) =>
          {
            'id_token': token,
            if (withName && name != null) 'display_name': name,
            'platform': platform,
            'enroll': enroll,
            'renewal_key': key,
            'remember': true,
            if (verify) 'verify': true,
            if (known != null && known.isNotEmpty && known.length <= 200)
              'recognition': known,
          };
      var r = await _post('/auth/native/google/complete', body(verify: true));
      // Older APIs reject the optional name before reading the token. Preserve
      // the same verification request when resending without the display field.
      if (r.status == 400 && name != null) {
        r = await _post(
          '/auth/native/google/complete',
          body(verify: true, withName: false),
        );
      }
      // An API that predates the second factor rejects the unknown key with a
      // 400 before it reads the token, so the same call without it is safe and
      // gives the old behavior (409 browser_required). Deploy the API first.
      if (r.status == 400) {
        r = await _post(
          '/auth/native/google/complete',
          body(verify: false, withName: false),
        );
      }
      if (r.status == 200 && r.body?['status'] == 'verification_required') {
        if (!_holdGoogleVerify(r.body!, key)) {
          throw const NativeAuthException('protocol');
        }
        throw const NativeAuthException('verification_required');
      }
      if (r.status == 200 && r.body?['status'] == 'continue_required') {
        if (!_holdGoogleLink(r.body!, key)) {
          throw const NativeAuthException('protocol');
        }
        throw const NativeAuthException('continue_required');
      }
      final n = r.body?['recognition'];
      if (r.status == 200 && n is String && n.isNotEmpty && n.length <= 200) {
        issued = n;
      }
      return r;
    });
    // Storage failure must not undo a completed sign-in.
    final v = issued;
    if (v != null) {
      try {
        await recognition?.write(v);
      } catch (_) {}
    }
    return session;
  }

  // ---- Google continue (existing account, kind "link"). Install-bound: the
  // same renewal key goes to complete, begin and finish, so the pending key is
  // held (sign-in 'busy') until finish succeeds or the attempt is dropped.
  // Contract: native-google-continue-CONTRACT-05a958d8. There is no email
  // step natively; only kind "link" exists.
  String? _glKey, _glContinuation, _glEmail;
  int _glExpires = 0;
  static final _glToken = RegExp(r'^otpda_[A-Za-z0-9_-]{55}$');

  /// 'google-link' while a continuation is held, else null.
  String? get googleLinkStage => _glKey == null ? null : 'google-link';
  String get googleLinkEmail => _glEmail ?? '';

  bool _holdGoogleLink(Map<String, dynamic> b, String key) {
    final c = b['continuation'], e = b['email'], x = b['expires_at'];
    if (b['kind'] != 'link' ||
        c is! String ||
        !_glToken.hasMatch(c) ||
        e is! String ||
        e.isEmpty ||
        e.length > 254 ||
        x is! int ||
        x <= _now() ||
        x > _now() + 660000) {
      return false;
    }
    _glKey = key;
    _glContinuation = c;
    _glEmail = e;
    _glExpires = x;
    _keepPending = true;
    return true;
  }

  // ---- Google sign-in on a protected account: a signed-in client approves by
  // number. Install-bound like the link continuation: the renewal key stays
  // pending (sign-in 'busy') until the session is issued or the attempt ends.
  String? _gvKey, _gvPending;
  int _gvExpires = 0;
  String _gvNumber = '';
  bool _gvPasskeyAvailable = false;
  bool get googleVerifyPasskeyAvailable =>
      _gvKey != null && _gvPasskeyAvailable;
  // One offline-key enroll for the whole verification attempt: generated when
  // the attempt starts so every verify/complete retry sends the identical
  // request, and captured when the session is built.
  Map<String, String>? _gvEnroll;
  String? _gvSecret;

  /// 'extra-verification' (the shared screen's waiting state) while held.
  String? get googleVerifyStage => _gvKey == null ? null : 'extra-verification';

  /// The number to show; empty until the server has provided it.
  String get googleVerifyNumber => _gvNumber;

  bool _holdGoogleVerify(Map<String, dynamic> b, String key) {
    final p = b['pending'], x = b['expires_at'];
    if (p is! String ||
        !_glToken.hasMatch(p) ||
        x is! int ||
        x <= _now() ||
        x > _now() + 660000) {
      return false;
    }
    _gvKey = key;
    _gvPending = p;
    _gvExpires = x;
    _gvNumber = '';
    _gvPasskeyAvailable = b['passkey_available'] == true;
    _gvApproved = false;
    final enroll = _newSeedEnroll();
    _gvEnroll = enroll;
    _gvSecret = _seedSecret;
    _seedSecret = null;
    _keepPending = true;
    return true;
  }

  Future<void> googleVerifyAbort() async {
    final held = _gvKey != null;
    _gvKey = null;
    _gvPending = null;
    _gvExpires = 0;
    _gvNumber = '';
    _gvPasskeyAvailable = false;
    _gvApproved = false;
    _gvEnroll = null;
    _gvSecret = null;
    if (held) {
      _keepPending = false;
      try {
        await keystore.discardNewKey();
      } finally {
        _signingIn = false;
      }
    }
  }

  Future<void> googleVerifyPasskey(PasskeyAssertionSource source) async {
    final key = _gvKey, pending = _gvPending;
    if (key == null ||
        pending == null ||
        !googleVerifyPasskeyAvailable ||
        !source.available) {
      throw const NativeAuthException('protection_passkey_failed');
    }
    if (_gvExpires <= _now()) {
      await googleVerifyAbort();
      throw const NativeAuthException('invalid_grant');
    }
    final common = {'pending': pending, 'renewal_key': key};
    final b = await _post('/auth/native/google/verify/passkey-begin', common);
    if (b.status != 200 || b.body == null) {
      if (b.status == 401) {
        throw const NativeAuthException('protection_passkey_failed');
      }
      throw _fail(b.status, b.body);
    }
    final Map<String, dynamic> response;
    try {
      final request = passkeyStepUpRequestJson(b.body!, nowMs: _now());
      final raw = await source.get(request);
      if (raw == null) throw const NativeAuthException('cancelled');
      response = passkeyAssertionBody(raw);
    } on FormatException {
      throw const NativeAuthException('protection_passkey_failed');
    } on PasskeyException catch (e) {
      throw NativeAuthException(
        e.code == 'cancelled' ? 'cancelled' : 'protection_passkey_failed',
      );
    }
    // Never send a result from an OS prompt after this attempt was replaced.
    if (_gvKey != key || _gvPending != pending) return;
    final r = await _post('/auth/native/google/verify/passkey-finish', {
      ...common,
      'token': b.body!['token'],
      'response': response,
    });
    if (_gvKey != key || _gvPending != pending) return;
    if (r.status != 200 || r.body?['status'] != 'approved') {
      if (r.status == 401 || r.status == 200) {
        throw const NativeAuthException('protection_passkey_failed');
      }
      throw _fail(r.status, r.body);
    }
    _gvApproved = true;
  }

  bool _gvApproved = false;

  /// True once the server said approved and completion has not finished yet.
  /// The bridge uses it to retry completion on a bounded backoff (the socket
  /// will not send another hint after the decision).
  bool get googleVerifyApproved => _gvKey != null && _gvApproved;

  static final _gvTicket = RegExp(
    r'^pw1\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{43}$',
  );

  /// One-use ticket for the requester wait socket, or null when it cannot be
  /// had right now (no hub, rate limited, server trouble, attempt over). Null
  /// never ends the attempt: the caller backs off and re-reads status.
  Future<String?> googleVerifyWaitTicket() async {
    final key = _gvKey, pending = _gvPending;
    if (key == null || pending == null || _gvExpires <= _now()) return null;
    try {
      final r = await post('/auth/native/google/verify/wait-ticket', {
        'pending': pending,
        'renewal_key': key,
      });
      final t = r.body?['ticket'];
      if (r.status == 200 && t is String && _gvTicket.hasMatch(t)) return t;
    } catch (_) {}
    return null;
  }

  /// One status read. Null means keep waiting (still waiting, or a transient
  /// failure: nothing changed). Approved completes once and returns the
  /// session. Denied, expired or refused ends the attempt with invalid_grant.
  /// A wrong number picked on the approving device denies for good.
  ///
  /// Completion is idempotent on the server: the approval is consumed in the
  /// same write that creates the device, and an identical repeat from the same
  /// install key answers with only the device id (outcome "existing"). So a
  /// lost response, a timeout, a 429 or a 5xx is never a reason to abort: the
  /// same request is simply repeated on the next hint or backoff tick, and the
  /// pending key stays held until the attempt really ends.
  Future<NativeSession?> googleVerifyCheck() async {
    final key = _gvKey, pending = _gvPending;
    if (key == null || pending == null) {
      throw const NativeAuthException('protocol');
    }
    if (_gvExpires <= _now()) {
      await googleVerifyAbort();
      throw const NativeAuthException('invalid_grant');
    }
    ({int status, Map<String, dynamic>? body}) s;
    try {
      s = await post('/auth/native/google/verify/status', {
        'pending': pending,
        'renewal_key': key,
      });
    } catch (_) {
      return null;
    }
    if (s.status == 429 || s.status >= 500) return null;
    if (s.status != 200 || s.body == null) {
      await googleVerifyAbort();
      throw const NativeAuthException('invalid_grant');
    }
    final state = s.body!['status'];
    if (state == 'waiting') {
      final n = s.body!['number'];
      if (n is String && RegExp(r'^[1-9][0-9]$').hasMatch(n)) _gvNumber = n;
      return null;
    }
    // A consumed attempt reads as denied. After an approval was seen, that is
    // the lost-response case: go on to the idempotent completion below.
    if (state != 'approved' && !(_gvApproved && state == 'denied')) {
      await googleVerifyAbort();
      throw const NativeAuthException('invalid_grant');
    }
    _gvApproved = true;
    String? known;
    try {
      known = await recognition?.read();
    } catch (_) {
      known = null;
    }
    ({int status, Map<String, dynamic>? body}) r;
    try {
      r = await post('/auth/native/google/verify/complete', {
        'pending': pending,
        'renewal_key': key,
        'platform': await _platform(),
        if (_gvEnroll != null) 'enroll': _gvEnroll,
        if (known != null && known.isNotEmpty && known.length <= 200)
          'recognition': known,
      });
    } catch (_) {
      return null; // outcome unknown: repeat the identical request later
    }
    if (r.status == 409 || r.status == 429 || r.status >= 500) return null;
    if (r.status != 200) {
      await googleVerifyAbort();
      throw const NativeAuthException('invalid_grant');
    }
    NativeSession session;
    if (r.body?['outcome'] == 'existing') {
      // The earlier attempt did create this install's device but its response
      // never arrived. No secret is replayed: store the id and recover access
      // with the signed renewal under the still-pending key (the same step an
      // interrupted sign-in uses), then promote that key.
      final id = r.body?['device_id'];
      if (id is! String || id.isEmpty || id.length > 64) {
        throw const NativeAuthException('protocol');
      }
      // The id is stored only after the signed renew succeeds (below, with
      // the session), so a failed or abandoned attempt leaves the prior id.
      ({int status, Map<String, dynamic>? body}) p;
      try {
        p = await _post(
          '/auth/native/renew',
          await _signed(NativePurpose.renew, id, pending: true),
        );
      } catch (_) {
        return null; // nothing stored yet; the next tick repeats this branch
      }
      if (p.status == 429 || p.status >= 500) return null;
      if (p.status != 200) {
        await googleVerifyAbort();
        throw const NativeAuthException('invalid_grant');
      }
      session = _session(p.body, id);
    } else {
      session = _session(r.body, null, false);
      // A fresh issue can carry the offline-key grant the attempt asked for;
      // the 'existing' recovery above cannot (its first response was lost).
      final g = r.body?['seed_enroll_grant'], secret = _gvSecret;
      if (secret != null && g is String && _seedGrantShape.hasMatch(g)) {
        session = _captureSeedGrant(session, g, secret);
      }
    }
    final n = r.body?['recognition'];
    await store.writeDeviceId(session.deviceId);
    await keystore.commitNewKey();
    _gvKey = null;
    _gvPending = null;
    _gvNumber = '';
    _gvPasskeyAvailable = false;
    _gvApproved = false;
    _gvEnroll = null;
    _gvSecret = null;
    _keepPending = false;
    _signingIn = false;
    if (n is String && n.isNotEmpty && n.length <= 200) {
      try {
        await recognition?.write(n);
      } catch (_) {}
    }
    return session;
  }

  /// Drops the continuation and its pending key. Nothing was created.
  Future<void> googleLinkAbort() async {
    final held = _glKey != null;
    _glKey = null;
    _glContinuation = null;
    _glEmail = null;
    _glExpires = 0;
    if (held) {
      _keepPending = false;
      try {
        await keystore.discardNewKey();
      } finally {
        _signingIn = false;
      }
    }
  }

  /// OS passkey step-up for the owner of the mailbox, then the finish call.
  /// A dismissed prompt keeps the continuation so the person can retry or
  /// cancel. A refused begin ends it. Once finish is sent, any failure ends it
  /// as google_link_unconfirmed (never a blind retry).
  Future<NativeSession> googleLinkFinish(PasskeyAssertionSource source) async {
    final key = _glKey, cont = _glContinuation;
    if (key == null || cont == null) {
      throw const NativeAuthException('protocol');
    }
    if (!source.available) throw const NativeAuthException('unavailable');
    if (_glExpires <= _now()) {
      await googleLinkAbort();
      throw const NativeAuthException('invalid_grant');
    }
    final b = await _post('/auth/native/google/continue/begin', {
      'continuation': cont,
      'renewal_key': key,
    });
    if (b.status != 200 || b.body == null) {
      if (b.status == 401 || b.status == 409) await googleLinkAbort();
      throw _fail(b.status, b.body);
    }
    final String request;
    try {
      request = passkeyStepUpRequestJson(b.body!, nowMs: _now());
    } on PasskeyException {
      await googleLinkAbort();
      throw const NativeAuthException('protocol');
    }
    final String? raw;
    try {
      raw = await source.get(request);
    } on PasskeyException catch (e) {
      throw NativeAuthException(
        e.code == 'cancelled' ? 'cancelled' : 'passkey_failed',
      );
    }
    if (raw == null) throw const NativeAuthException('cancelled');
    final Map<String, dynamic> response;
    try {
      response = passkeyAssertionBody(raw);
    } on PasskeyException {
      await googleLinkAbort();
      throw const NativeAuthException('protocol');
    }
    String? known;
    try {
      known = await recognition?.read();
    } catch (_) {
      known = null;
    }
    ({int status, Map<String, dynamic>? body}) r;
    try {
      r = await post('/auth/native/google/continue/finish', {
        'continuation': cont,
        'renewal_key': key,
        'platform': await _platform(),
        'token': b.body!['token'],
        'response': response,
        if (known != null && known.isNotEmpty && known.length <= 200)
          'recognition': known,
      });
    } catch (_) {
      // Outcome unknown: the continuation is single use. Start over.
      await googleLinkAbort();
      throw const NativeAuthException('google_link_unconfirmed');
    }
    if (r.status != 200) {
      // The identity may be linked even when session issue failed. Never
      // retry the link blindly: point to passkey sign-in.
      await googleLinkAbort();
      throw const NativeAuthException('google_link_unconfirmed');
    }
    final s = _session(r.body, null, false);
    final n = r.body?['recognition'];
    await store.writeDeviceId(s.deviceId);
    await keystore.commitNewKey();
    _glKey = null;
    _glContinuation = null;
    _glEmail = null;
    _keepPending = false;
    _signingIn = false;
    if (n is String && n.isNotEmpty && n.length <= 200) {
      try {
        await recognition?.write(n);
      } catch (_) {}
    }
    return s;
  }

  /// New-key sign-in: the previous valid key survives until the server
  /// answers 200; any failure or cancel discards only the pending key.
  bool _signingIn = false;

  // The secret a sign-in's offline-key grant is bound to. Random, in memory only;
  // the server sees just its hash until the grant is spent after sign-in.
  String? _seedSecret;
  static final _seedGrantShape = RegExp(r'^otpda_[A-Za-z0-9_-]{55}$');

  /// A fresh secret for this sign-in and the `enroll` request member that carries
  /// its hash.
  Map<String, String> _newSeedEnroll() {
    final r = Random.secure();
    final secret = base64UrlEncode(
      List<int>.generate(32, (_) => r.nextInt(256)),
    ).replaceAll('=', '');
    _seedSecret = secret;
    return {
      'secretHash': base64UrlEncode(sha256.convert(utf8.encode(secret)).bytes)
          .replaceAll('=', ''),
    };
  }

  /// Set by a step that keeps the pending key for a continuation.
  bool _keepPending = false;

  Future<NativeSession> _withNewKey(
    Future<({int status, Map<String, dynamic>? body})> Function(String key)
    step,
  ) async {
    // One sign-in at a time: a second would rotate or delete the first's
    // pending key.
    if (_signingIn) throw const NativeAuthException('busy');
    _signingIn = true;
    var accepted = false;
    try {
      final key = await _newRenewalKey();
      try {
        final r = await step(key);
        if (r.status != 200) throw _fail(r.status, r.body);
        var s = _session(r.body, null, true);
        // A grant is kept only when this sign-in asked for one and the answer
        // is well formed. Anything else leaves enrollment to settings.
        final g = r.body?['seed_enroll_grant'], secret = _seedSecret;
        if (secret != null && g is String && _seedGrantShape.hasMatch(g)) {
          s = _captureSeedGrant(s, g, secret);
        }
        accepted = true;
        // Device id first, then commit: a crash in between leaves a pending
        // key that matches the stored device (see renew fallback). The
        // reverse order would strand a device id that no stored key matches.
        await store.writeDeviceId(s.deviceId);
        await keystore.commitNewKey();
        return s;
      } catch (_) {
        if (!accepted && !_keepPending) await keystore.discardNewKey();
        rethrow;
      }
    } finally {
      _seedSecret = null;
      if (!_keepPending) _signingIn = false;
    }
  }

  Future<({String nonce, int expiresAt})> _challenge(
    String deviceId,
    NativePurpose purpose,
  ) async {
    final r = await _post('/auth/native/challenge', {
      'device_id': deviceId,
      'purpose': purpose.name,
    });
    final n = r.body?['nonce'], x = r.body?['expires_at'];
    if (r.status != 200 ||
        r.body?['device_id'] != deviceId ||
        n is! String ||
        x is! int) {
      throw _fail(r.status, r.body);
    }
    return (nonce: n, expiresAt: x);
  }

  Future<Map<String, dynamic>> _signed(
    NativePurpose p,
    String deviceId, {
    bool pending = false,
    void Function()? requireCurrent,
  }) async {
    requireCurrent?.call();
    final c = await _challenge(deviceId, p);
    requireCurrent?.call();
    final der = await keystore.signDer(
      nativeMessage(
        purpose: p,
        deviceId: deviceId,
        nonce: c.nonce,
        expiresAt: c.expiresAt,
      ),
      pending: pending,
    );
    requireCurrent?.call();
    return {
      'device_id': deviceId,
      'nonce': c.nonce,
      'expires_at': c.expiresAt,
      'signature': base64UrlNoPad(ecdsaDerToRaw(der)),
    };
  }

  /// Killed-app renewal. Null when nothing is stored (signed out). A 401 may
  /// be an expired or replayed nonce, not revocation, so it is retried once
  /// with a fresh challenge and then surfaced as invalid_grant. Local key and
  /// device id are never deleted on an ambiguous failure.
  Future<NativeSession?>? _renewing;
  int _renewalEpoch = 0;
  bool _finalizingLogout = false;

  /// Renewals coalesce within one registration lifetime only. A confirmed
  /// logout retires the old future before clearing the device registration.
  Future<NativeSession?> renew() {
    if (_finalizingLogout) {
      return Future.error(const NativeAuthException('superseded'));
    }
    final running = _renewing;
    if (running != null) return running;
    final epoch = _renewalEpoch;
    void requireCurrent() {
      if (_renewalEpoch != epoch || _finalizingLogout) {
        throw const NativeAuthException('superseded');
      }
    }

    Future<NativeSession?> read() async {
      try {
        final result = await renewRegistration(requireCurrent);
        requireCurrent();
        return result;
      } catch (_) {
        // A reply or error from an old registration must not affect the new one.
        requireCurrent();
        rethrow;
      }
    }

    late final Future<NativeSession?> pending;
    pending = read().whenComplete(() {
      if (identical(_renewing, pending)) _renewing = null;
    });
    return _renewing = pending;
  }

  @protected
  Future<NativeSession?> renewRegistration(
    void Function() requireCurrent,
  ) async {
    final id = await store.readDeviceId();
    requireCurrent();
    if (id == null) return null;
    Future<({int status, Map<String, dynamic>? body})> send({
      bool pending = false,
    }) async {
      final proof = await _signed(
        NativePurpose.renew,
        id,
        pending: pending,
        requireCurrent: requireCurrent,
      );
      requireCurrent();
      final reply = await _post('/auth/native/renew', proof);
      requireCurrent();
      return reply;
    }

    var r = await send();
    if (r.status == 401) r = await send();
    if (r.status == 401) {
      final hasPending = await keystore.hasPendingKey();
      requireCurrent();
      if (hasPending) {
        // A pending key from an interrupted sign-in becomes active only
        // for a successful renewal that still belongs to this registration.
        final p = await send(pending: true);
        if (p.status == 200) {
          final s = _session(p.body, id);
          requireCurrent();
          await keystore.commitNewKey();
          requireCurrent();
          return s;
        }
      }
    }
    if (r.status != 200) throw _fail(r.status, r.body);
    return _session(r.body, id);
  }

  // ---- Native signup (email code, then a new passkey). Install-bound: the
  // same renewal key goes to all three calls, so one pending key is held for
  // the whole flow and sign-in is blocked ('busy') until it ends.
  String? _signupKey;
  String? _signupToken;
  Map<String, dynamic>? _signupOptions;
  int _signupExpires = 0;
  bool _signupCodeInvalid = false;

  /// 'email-code', 'code-invalid', 'signup-ready' or null (not signing up).
  String? get signupStage {
    if (_signupKey == null) return null;
    if (_signupToken != null) return 'signup-ready';
    return _signupCodeInvalid ? 'code-invalid' : 'email-code';
  }

  Future<void> signupAbort() async {
    final held = _signupKey != null;
    _signupKey = null;
    _signupToken = null;
    _signupOptions = null;
    _signupCodeInvalid = false;
    if (held) {
      try {
        await keystore.discardNewKey();
      } finally {
        _signingIn = false;
      }
    }
  }

  /// Sends the code. The server always answers 202 (no existence oracle).
  Future<void> signupEmail(String email) async {
    if (_signupKey == null) {
      if (_signingIn) throw const NativeAuthException('busy');
      _signingIn = true;
      try {
        _signupKey = await _newRenewalKey();
      } catch (_) {
        _signingIn = false;
        rethrow;
      }
    }
    final r = await _post('/auth/native/signup/email', {
      'email': email,
      'renewal_key': _signupKey,
    });
    if (r.status != 202) throw _fail(r.status, r.body);
    _signupToken = null;
    _signupCodeInvalid = false;
  }

  /// Verifies the emailed code. An existing account ends the flow and says so.
  Future<void> signupBegin(String email, String code) async {
    final key = _signupKey;
    if (key == null) throw const NativeAuthException('protocol');
    final r = await _post('/auth/native/signup/begin', {
      'email': email,
      'email_code': code,
      'renewal_key': key,
    });
    if (r.status == 401) {
      _signupCodeInvalid = true;
      return;
    }
    if (r.status != 200 || r.body == null) throw _fail(r.status, r.body);
    if (r.body!['existing'] == true) {
      await signupAbort();
      throw const NativeAuthException('signup_existing');
    }
    final t = r.body!['token'],
        o = r.body!['options'],
        x = r.body!['expires_at'];
    if (t is! String || o is! Map<String, dynamic> || x is! int) {
      await signupAbort();
      throw const NativeAuthException('protocol');
    }
    _signupToken = t;
    _signupOptions = o;
    _signupExpires = x;
    _signupCodeInvalid = false;
  }

  /// OS passkey creation, then the finish call. Cancel keeps the ceremony.
  Future<NativeSession> signupFinish(PasskeyCreationSource source) async {
    final key = _signupKey, token = _signupToken, options = _signupOptions;
    if (key == null || token == null || options == null) {
      throw const NativeAuthException('protocol');
    }
    if (!source.available) throw const NativeAuthException('unavailable');
    final String request;
    try {
      request = passkeyCreationRequestJson(
        {'token': token, 'options': options, 'expiresAt': _signupExpires},
        nowMs: _now(),
        first: true,
        strictToken: false,
      );
    } on PasskeyException {
      await signupAbort();
      throw const NativeAuthException('protocol');
    }
    final String? raw;
    try {
      raw = await source.create(request);
    } on PasskeyException {
      throw const NativeAuthException('passkey_failed');
    }
    if (raw == null) throw const NativeAuthException('cancelled');
    final Map<String, dynamic> response;
    try {
      response = passkeyRegistrationBody(raw);
    } on PasskeyException {
      await signupAbort();
      throw const NativeAuthException('protocol');
    }
    // Once finish is sent the account may exist even if the answer is lost or
    // refused (for example a session issue failed after creation). Never
    // repeat creation: end the attempt and point to passkey sign-in.
    ({int status, Map<String, dynamic>? body}) r;
    try {
      r = await post('/auth/native/signup/finish', {
        'renewal_key': key,
        'platform': await _platform(),
        'token': token,
        'response': response,
      });
    } catch (_) {
      r = (status: 0, body: null);
    }
    if (r.status != 200) {
      await signupAbort();
      throw const NativeAuthException('signup_unconfirmed');
    }
    final s = _session(r.body, null, false);
    await store.writeDeviceId(s.deviceId);
    await keystore.commitNewKey();
    _signupKey = null;
    _signupToken = null;
    _signupOptions = null;
    _signingIn = false;
    final n = r.body?['recognition'];
    if (n is String && n.isNotEmpty && n.length <= 200) {
      try {
        await recognition?.write(n);
      } catch (_) {}
    }
    return s;
  }

  /// Legacy behavior: current callers have not adopted typed outcomes yet.
  Future<void> logout() async {
    try {
      await _logoutWithProof();
    } on _ConfirmedLogoutLocalFailure catch (failure) {
      Error.throwWithStackTrace(failure.error, failure.stackTrace);
    }
  }

  /// A protocol or transport failure remains an exception. Local credential
  /// failures are classed as pending only from behind the confirmed boundary.
  /// This capture alone grants no authority to delete an offline workspace.
  Future<NativeLogoutOutcome> logoutOutcome() async {
    try {
      return await _logoutWithProof();
    } on _ConfirmedLogoutLocalFailure {
      return NativeLogoutOutcome.cleanupPending;
    }
  }

  Future<NativeLogoutOutcome> _logoutWithProof() async {
    final sentAndConfirmed = await submitSignedLogout();
    if (!sentAndConfirmed) return NativeLogoutOutcome.noRegistration;
    try {
      await finalizeConfirmedLogout();
    } catch (error, stackTrace) {
      throw _ConfirmedLogoutLocalFailure(error, stackTrace);
    }
    return NativeLogoutOutcome.confirmed;
  }

  /// A new logout capture is not allowed between device-id publication and
  /// the key commit, while renewal rotates a key, or during finalization.
  bool get canCaptureSignOutRegistration =>
      !_signingIn && _renewing == null && !_finalizingLogout;

  /// Prepare one signed request for the journal, with the device checked on
  /// both sides of the signing await. Does not submit it or clear anything.
  Future<String> prepareLogoutReplay(
    String expectedDevice, {
    bool Function()? current,
  }) async {
    final epoch = _renewalEpoch;
    void requireCurrent() {
      if (_renewalEpoch != epoch ||
          !canCaptureSignOutRegistration ||
          current?.call() == false) {
        throw const NativeAuthException('superseded');
      }
    }

    requireCurrent();
    if (await store.readDeviceId() != expectedDevice) {
      throw const NativeAuthException('superseded');
    }
    final signed = await signedLogoutBody(expectedDevice, requireCurrent);
    if (await store.readDeviceId() != expectedDevice) {
      throw const NativeAuthException('superseded');
    }
    requireCurrent();
    return jsonEncode(signed);
  }

  /// Production journal preparation also requires exact proof of the current
  /// renewal key, not just the displayed device registration. The host reads
  /// the fingerprint without creating a key or allowing a pending one to win.
  Future<String> prepareLogoutReplayWithCredential(
    String device,
    String fingerprint,
    Future<String> Function(String device) readFingerprint, {
    bool Function()? current,
  }) async {
    if (await readFingerprint(device) != fingerprint) {
      throw const NativeAuthException('superseded');
    }
    final request = await prepareLogoutReplay(device, current: current);
    if (await readFingerprint(device) != fingerprint) {
      throw const NativeAuthException('superseded');
    }
    return request;
  }

  /// Settle an already-prepared exact request. It needs neither a new
  /// challenge nor the current key, and cannot affect the local registration.
  /// The only caller should hold the corresponding protected journal entry.
  Future<int> replaySignedLogout(String expectedDevice, String signed) async {
    final Map<String, Object?> body;
    try {
      if (utf8.encode(signed).length > 4096) throw const FormatException();
      final raw = jsonDecode(signed);
      if (raw is! Map<String, dynamic> ||
          raw.length != 4 ||
          raw['device_id'] != expectedDevice ||
          raw['nonce'] is! String ||
          raw['expires_at'] is! int ||
          raw['signature'] is! String ||
          jsonEncode(raw) != signed) {
        throw const FormatException();
      }
      body = raw;
    } catch (_) {
      throw const NativeAuthException('protocol');
    }
    return postSignedLogout(body);
  }

  @protected
  Future<Map<String, dynamic>> signedLogoutBody(
    String device,
    void Function() requireCurrent,
  ) => _signed(NativePurpose.logout, device, requireCurrent: requireCurrent);

  @protected
  Future<int> postSignedLogout(Map<String, dynamic> body) async =>
      (await _post('/auth/native/logout', body)).status;

  /// The only platform-specific part: true means its signed endpoint returned
  /// 204. False means no registration was found and nothing was dispatched.
  @protected
  Future<bool> submitSignedLogout() async {
    final id = await store.readDeviceId();
    if (id == null) return false;
    final r = await _post(
      '/auth/native/logout',
      await _signed(NativePurpose.logout, id),
    );
    if (r.status != 204) throw _fail(r.status, r.body);
    return true;
  }

  /// A protected receipt confirmed remote revocation. Fence old in-flight
  /// renewals without invoking the legacy unscoped credential deletion path.
  void fenceProtectedLogoutRenewal() {
    _renewalEpoch++;
    _renewing = null;
  }

  /// Platform-specific callers must have an actual successful logout reply.
  @protected
  Future<void> finalizeConfirmedLogout() async {
    _renewalEpoch++;
    _renewing = null;
    _finalizingLogout = true;
    try {
      await store.clear();
      await keystore.deleteKey();
    } finally {
      _finalizingLogout = false;
    }
  }
}

/// The platform a native client reports when it signs in: the OS family and
/// device name, fixed for the session by the server. A label the server would
/// refuse is dropped here: a report must never break a sign-in. Only the
/// Android app wires a label source; any other client reports nothing it
/// cannot vouch for.
Future<Map<String, Object?>> platformReport(
  Future<String?> Function()? deviceLabel,
) async {
  String? name;
  try {
    name = await deviceLabel?.call();
  } catch (_) {
    name = null;
  }
  name = name
      ?.replaceAll(RegExp(r'[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', unicode: true), '')
      .trim();
  if (name != null && (name.isEmpty || name.runes.length > 40)) name = null;
  return {
    'browser': null,
    'os': deviceLabel == null ? null : 'android',
    'name': name,
  };
}
