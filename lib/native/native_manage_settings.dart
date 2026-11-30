import '../recovery_contract.dart';
import 'native_passkey.dart';

/// A non-200 answer from a read, with the server's error code when readable.
class ManageFailure implements Exception {
  const ManageFailure(this.status, [this.error]);
  final int status;
  final String? error;
}

/// The person dismissed the OS passkey prompt. Nothing was sent to finish.
class ManageDismissed implements Exception {
  const ManageDismissed();
}

/// Bearer request to the API. [body] null means no body (GET).
typedef ManageRequest =
    Future<({int status, Map<String, dynamic>? body})> Function(
      String method,
      String path,
      Map<String, dynamic>? body,
    );

/// Native recovery, security settings, passkey rename and Google link calls,
/// per native-settings-parity-CONTRACT-a9fb1af3 (same bodies as the web
/// routes, native Bearer, no Origin). NOT WIRED IN: nothing constructs this
/// yet and no screen offers these controls. security/approve,
/// security/approve-change and recovery/approve-* are not supported on any
/// client (503 local_verification_unavailable on web too).
class NativeManageSettings {
  NativeManageSettings({
    required this.request,
    required this.passkeys,
    int Function()? nowMs,
  }) : _now = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final ManageRequest request;
  final PasskeyAssertionSource passkeys;
  final int Function() _now;

  static final _kinds = {for (final k in RecoveryKind.values) k.wire};

  Future<Map<String, dynamic>> _read(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    final ({int status, Map<String, dynamic>? body}) r;
    try {
      r = await request(method, path, body);
    } catch (_) {
      throw StateError('Network error');
    }
    final b = r.body;
    if (r.status != 200 || b == null) throw StateError('Refused');
    return b;
  }

  /// The one request that may commit a change. Unreadable outcomes are
  /// unknown, never "nothing changed".
  Future<Map<String, dynamic>> _commit(
    String path,
    Map<String, dynamic> body,
  ) async {
    ({int status, Map<String, dynamic>? body}) r;
    try {
      r = await request('POST', path, body);
    } catch (_) {
      throw const RecoveryOutcomeUnknown();
    }
    if (r.status >= 500 || r.status == 408 || r.status == 0) {
      throw const RecoveryOutcomeUnknown();
    }
    if (r.status < 200 || r.status >= 300) throw const RecoveryRefused();
    final b = r.body;
    if (b == null) throw const RecoveryOutcomeUnknown();
    return b;
  }

  /// OS passkey assertion for a manage begin reply ({token, options,
  /// expiresAt}). Null when the person dismissed the prompt.
  Future<Map<String, dynamic>?> _assert(
    Map<String, dynamic> begin, {
    String expiresKey = 'expiresAt',
    int maxAllow = 50,
    int maxWindowMs = 120000,
  }) async {
    if (!passkeys.available) throw StateError('Passkeys unavailable');
    final String req;
    try {
      req = passkeyStepUpRequestJson(
        begin,
        nowMs: _now(),
        expiresKey: expiresKey,
        maxAllow: maxAllow,
        maxWindowMs: maxWindowMs,
      );
    } on PasskeyException {
      throw StateError('Invalid passkey verification');
    }
    final String? raw;
    try {
      raw = await passkeys.get(req);
    } on PasskeyException {
      return null;
    }
    if (raw == null) return null;
    try {
      return passkeyAssertionBody(raw);
    } on PasskeyException {
      throw StateError('Invalid passkey verification');
    }
  }

  /// Like [_assert] but a passkey error keeps its code instead of reading as
  /// a dismissed prompt.
  Future<Map<String, dynamic>?> _assertCoded(
    Map<String, dynamic> begin, {
    String expiresKey = 'expiresAt',
    int maxAllow = 50,
    int maxWindowMs = 120000,
  }) async {
    if (!passkeys.available) throw StateError('Passkeys unavailable');
    final String req;
    try {
      req = passkeyStepUpRequestJson(
        begin,
        nowMs: _now(),
        expiresKey: expiresKey,
        maxAllow: maxAllow,
        maxWindowMs: maxWindowMs,
      );
    } on PasskeyException {
      throw StateError('Invalid passkey verification');
    }
    final String? raw;
    try {
      raw = await passkeys.get(req);
    } on PasskeyException catch (e) {
      if (e.code == 'cancelled') return null;
      rethrow;
    }
    if (raw == null) return null;
    try {
      return passkeyAssertionBody(raw);
    } on PasskeyException {
      throw StateError('Invalid passkey verification');
    }
  }

  Future<Map<String, dynamic>> recoveryStatus() =>
      _read('GET', '/v1/manage/recovery/status');

  Future<Map<String, dynamic>> securityStatus() =>
      _read('GET', '/v1/manage/security/status');

  /// One fresh passkey step-up bound to exactly this change. A dismissed
  /// prompt is [RecoveryRefused] (nothing was sent to finish).
  Future<void> recoveryChange(RecoveryChange c) async {
    if (!_kinds.contains(c.kind.wire)) throw const RecoveryRefused();
    final needsTarget =
        c.kind == RecoveryKind.passkeyRevoke ||
        c.kind == RecoveryKind.sessionRevoke;
    final on = c.kind == RecoveryKind.emailEscapeOn;
    final t = c.target;
    if (needsTarget && (t == null || t.isEmpty || t.length > 512)) {
      throw const RecoveryRefused();
    }
    if (on && !c.warningAccepted) throw const RecoveryRefused();
    final base = <String, dynamic>{
      'kind': c.kind.wire,
      if (needsTarget) 'target': t,
      if (on) 'warningAccepted': true,
    };
    final begin = await _beginOrRefuse('/v1/manage/recovery/begin', base);
    final response = await _assert(begin);
    if (response == null) throw const RecoveryRefused();
    await _commit('/v1/manage/recovery/finish', {
      ...base,
      'response': response,
      'token': begin['token'],
    });
  }

  Future<void> cancelRequest(String requestId) async {
    if (requestId.isEmpty || requestId.length > 128) {
      throw const RecoveryRefused();
    }
    await _commit('/v1/manage/recovery/cancel-request', {
      'requestId': requestId,
    });
  }

  /// Extra verification on new devices on/off (passkey step-up). Each stage
  /// fails with its own readable [StepFailure], so a failure says which of the
  /// three steps (start, passkey, confirm) stopped and why.
  Future<void> setExtraVerification(bool enabled) async {
    final base = {'enabled': enabled, 'warningAccepted': true};
    final ({int status, Map<String, dynamic>? body}) b;
    try {
      b = await request('POST', '/v1/manage/security/begin', base);
    } catch (_) {
      throw const StepFailure(
        'Step 1 of 3 (start) failed: no connection to the server.',
      );
    }
    final begin = b.body;
    if (b.status != 200 || begin == null) {
      final e = b.body?['error'];
      throw StepFailure(
        'Step 1 of 3 (start) was refused by the server (HTTP ${b.status}'
        '${e is String ? ', $e' : ''}).',
      );
    }
    final Map<String, dynamic>? response;
    try {
      response = await _assertCoded(begin);
    } on PasskeyException catch (e) {
      throw StepFailure(
        'Step 2 of 3 (passkey) failed: Android reported ${e.code}. Nothing changed.',
      );
    } on StateError catch (e) {
      throw StepFailure(
        'Step 2 of 3 (passkey) failed: ${e.message}. Nothing changed.',
      );
    }
    if (response == null) {
      throw const StepFailure(
        'Step 2 of 3 (passkey): the passkey prompt was cancelled or closed before it finished. Nothing changed.',
      );
    }
    final ({int status, Map<String, dynamic>? body}) f;
    try {
      f = await request('POST', '/v1/manage/security/finish', {
        ...base,
        'token': begin['token'],
        'response': response,
      });
    } catch (_) {
      throw const StepFailure(
        'Step 3 of 3 (confirm): lost connection before the server answered. The setting may or may not have changed.',
      );
    }
    if (f.status >= 200 && f.status < 300 && f.body != null) return;
    final e = f.body?['error'];
    if (f.status >= 500 || f.status == 408 || f.status == 0) {
      throw StepFailure(
        'Step 3 of 3 (confirm): the server failed (HTTP ${f.status}). The setting may or may not have changed.',
      );
    }
    throw StepFailure(
      'Step 3 of 3 (confirm) was refused by the server (HTTP ${f.status}'
      '${e is String ? ', $e' : ''}). Nothing changed.',
    );
  }

  Future<Map<String, dynamic>> requestSecurityChange(bool enabled) => _read(
    'POST',
    '/v1/manage/security/request-change',
    {'enabled': enabled, 'warningAccepted': true},
  );

  Future<Map<String, dynamic>> consumeSecurityChange(String changeId) => _read(
    'POST',
    '/v1/manage/security/consume-change',
    {'changeId': changeId},
  );

  /// Deny a pending new-device sign-in from this enrolled device. Approve is
  /// deliberately absent: /v1/manage/security/approve answers 503
  /// local_verification_unavailable on every client until a verifier that
  /// enforces local verification exists.
  Future<void> denyPending(String pendingId) async {
    await _read('POST', '/v1/manage/security/deny', {'pendingId': pendingId});
  }

  /// Approve a pending new-device sign-in from this signed-in device by
  /// picking the number shown on the requesting screen. A wrong number from
  /// an eligible approver denies the attempt for good: returns 'denied'.
  /// Any other refusal throws; the server decides eligibility and expiry.
  Future<String> approveWithNumber(String pendingId, String number) async {
    if (pendingId.isEmpty ||
        pendingId.length > 128 ||
        !RegExp(r'^[1-9][0-9]$').hasMatch(number)) {
      throw StateError('Invalid request');
    }
    final ({int status, Map<String, dynamic>? body}) r;
    try {
      r = await request('POST', '/v1/manage/security/approve', {
        'pendingId': pendingId,
        'number': number,
      });
    } catch (_) {
      throw StateError('Network error');
    }
    if (r.status == 200) return 'approved';
    if (r.status == 403 && r.body?['status'] == 'denied') return 'denied';
    throw StateError('Refused');
  }

  /// Display name only: no passkey check. A null or empty label removes it.
  Future<void> renamePasskey(String credentialId, String? label) async {
    if (credentialId.isEmpty || credentialId.length > 512) {
      throw const RecoveryRefused();
    }
    String? name;
    if (label != null && label.isNotEmpty) {
      name = label.trim();
      if (name.isEmpty ||
          name.runes.length > passkeyLabelMax ||
          RegExp(r'[\u0000-\u001f\u007f-\u009f]').hasMatch(name)) {
        throw const RecoveryRefused();
      }
    }
    final done = await _commit('/v1/manage/passkey/rename', {
      'credentialId': credentialId,
      'label': name,
    });
    if (done['ok'] != true) throw const RecoveryOutcomeUnknown();
  }

  /// Google link ticket for the browser leg. [state] is 43 opaque chars.
  /// Throws [ManageFailure] with the status and error code on refusal.
  Future<String> googleLinkTicket(String state) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(state)) {
      throw StateError('Invalid state');
    }
    final ({int status, Map<String, dynamic>? body}) r;
    try {
      r = await request('POST', '/v1/manage/google/link/ticket', {
        'state': state,
      });
    } catch (_) {
      throw const ManageFailure(0);
    }
    final e = r.body?['error'];
    if (r.status != 200) throw ManageFailure(r.status, e is String ? e : null);
    final t = r.body?['ticket'];
    if (t is! String || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(t)) {
      throw const ManageFailure(200);
    }
    return t;
  }

  /// After the browser leg returns the link-only continuation: passkey
  /// step-up links the identity. No session is issued (already signed in).
  Future<void> googleLinkFinish(String continuation) async {
    if (continuation.isEmpty || continuation.length > 512) {
      throw const RecoveryRefused();
    }
    final begin = await _beginOrRefuse('/v1/manage/google/link/begin', {
      'continuation': continuation,
    });
    final response = await _assert(
      begin,
      expiresKey: 'expires_at',
      maxAllow: 20,
      maxWindowMs: 300000,
    );
    if (response == null) throw const ManageDismissed();
    final done = await _commit('/v1/manage/google/link/finish', {
      'continuation': continuation,
      'token': begin['token'],
      'response': response,
    });
    if (done['status'] != 'linked') throw const RecoveryOutcomeUnknown();
  }

  Future<Map<String, dynamic>> _beginOrRefuse(
    String path,
    Map<String, dynamic> body,
  ) async {
    try {
      return await _read('POST', path, body);
    } on StateError {
      throw const RecoveryRefused();
    }
  }
}
