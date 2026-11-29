import 'dart:convert' show utf8;

import 'package:crypto/crypto.dart' show sha256;

import '../native/native_device_routes.dart' show DevicePost;
import '../native/native_passkey.dart';
import 'export_plan.dart' show ExportAuthException, ExportAuthOutcome;
import 'export_routes.dart';
import 'sealed_export_source.dart';

/// More than [max] exportable accounts and no explicit selection (or the
/// selection was too large). Nothing was exported.
final class ExportTooManyException implements Exception {
  const ExportTooManyException(this.max);
  final int max;
  @override
  String toString() => 'ExportTooManyException($max)';
}

/// The server refused for a reason the owner can act on. Nothing was exported.
enum ExportRefusal {
  passkeyRequired,
  nothingToExport,
  rateLimited,
  invalid,
  identityMismatch,
}

final class ExportRefusedException implements Exception {
  const ExportRefusedException(this.reason);
  final ExportRefusal reason;
  @override
  String toString() => 'ExportRefusedException(${reason.name})';
}

/// The verified identity the host is exporting for: exactly one of two forms.
/// [ExportIdentity.native] has the raw device (generation optional, null when
/// unknown). [ExportIdentity.web] has the verified owner and the session
/// namespace, which is lowercase hex SHA-256 of
/// `otpanda-session-id-v1`, newline, owner, newline, device. Web does not know
/// the raw device or the generation, so the server's binding at finish stays
/// the only generation check there. A host cannot build an identity with
/// neither form, and must read it fresh after begin (never from begin's reply
/// or a value cached before begin). A malformed namespace never matches.
final class ExportIdentity {
  const ExportIdentity.native({
    required this.ownerId,
    required String this.deviceId,
    this.generation,
  }) : sessionId = null;
  const ExportIdentity.web({
    required this.ownerId,
    required String this.sessionId,
  }) : deviceId = null,
       generation = null;
  final String ownerId;
  final String? deviceId, sessionId;
  final int? generation;
}

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

/// The session namespace the API derives for an owner and device.
String exportSessionNamespace(String ownerId, String deviceId) => sha256
    .convert(utf8.encode('otpanda-session-id-v1\n$ownerId\n$deviceId'))
    .toString();

/// Real-route [ExportTransport]. [post] is bound by the shell to the signed-in
/// session (the bearer never reaches this code). The passkey step-up is
/// prompted between begin and finish, exactly once per begin. Finish is never
/// sent twice and a lost reply is an error that shows nothing, so a new export
/// is always a new attempt with a new key and a new prompt.
final class PasskeyExportTransport
    implements ExportTransport, ExportAttemptAware {
  PasskeyExportTransport({
    required this.post,
    required this.passkeys,
    required this.current,
    required this.identity,
    int Function()? nowMs,
  }) : nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  final DevicePost post;
  final PasskeyAssertionSource passkeys;

  /// True while the same signed-in identity that started the export is live.
  final Future<bool> Function() current;

  /// The verified signed-in owner, device and (if known) generation, read
  /// fresh. Null means no live verified session. A begin reply that names any
  /// other owner or device is refused before the passkey prompt.
  final Future<ExportIdentity?> Function() identity;
  final int Function() nowMs;
  final Set<Object> _finished = {};
  bool Function()? _live;
  @override
  void attempt(bool Function() live) => _live = live;
  bool get _ended => _live != null && !_live!();

  static final _id = RegExp(r'^[A-Za-z0-9._-]{1,256}$');
  static final _version = RegExp(r'^[0-9a-f]{64}$');

  @override
  Future<ExportBegin> begin({
    required String ephemeralKey,
    List<String>? entryIds,
  }) async {
    if (!passkeys.available) {
      throw const ExportAuthException(ExportAuthOutcome.unavailable);
    }
    final body = <String, dynamic>{
      'ephemeralKey': ephemeralKey,
      'entryIds': ?entryIds,
    };
    if (!exportRequestAllowed('/v1/manage/totp/export-begin', body)) {
      throw StateError('export request');
    }
    if (!await current()) {
      throw const ExportAuthException(ExportAuthOutcome.cancelled);
    }
    final r = await post('/v1/manage/totp/export-begin', body);
    if (!await current()) {
      throw const ExportAuthException(ExportAuthOutcome.cancelled);
    }
    final b = r.body;
    if (r.status == 413 && b?['error'] == 'too_many') {
      throw const ExportTooManyException(exportMaxEntries);
    }
    if (r.status == 409 && b?['error'] == 'passkey_required') {
      throw const ExportRefusedException(ExportRefusal.passkeyRequired);
    }
    if (r.status == 409 && b?['error'] == 'nothing_to_export') {
      throw const ExportRefusedException(ExportRefusal.nothingToExport);
    }
    if (r.status == 429) {
      throw const ExportRefusedException(ExportRefusal.rateLimited);
    }
    if (r.status == 400) {
      throw const ExportRefusedException(ExportRefusal.invalid);
    }
    if (r.status != 200 || b == null) throw StateError('export begin');
    final rows = b['entries'];
    final un = b['unavailable'];
    if (b['ownerId'] is! String ||
        b['deviceId'] is! String ||
        b['generation'] is! int ||
        rows is! List ||
        rows.isEmpty ||
        rows.length > exportMaxEntries ||
        un is! List ||
        un.any((x) => x is! String)) {
      throw StateError('export begin shape');
    }
    String? last;
    final entries = <ApprovedExportEntry>[];
    for (final x in rows) {
      if (x is! Map ||
          x['entryId'] is! String ||
          !_id.hasMatch(x['entryId'] as String) ||
          x['version'] is! String ||
          !_version.hasMatch(x['version'] as String) ||
          (x['label'] != null && x['label'] is! String) ||
          (x['account'] != null && x['account'] is! String) ||
          (x['issuer'] != null && x['issuer'] is! String) ||
          (x['catalogId'] != null && x['catalogId'] is! String)) {
        throw StateError('export begin entry');
      }
      final id = x['entryId'] as String;
      if (last != null && last.compareTo(id) >= 0) {
        throw StateError('export begin order');
      }
      last = id;
      entries.add(
        ApprovedExportEntry(
          entryId: id,
          version: x['version'] as String,
          label: x['label'] as String?,
          account: x['account'] as String?,
          issuer: x['issuer'] as String?,
          catalogId: x['catalogId'] as String?,
        ),
      );
    }
    final me = await identity();
    if (me == null) {
      throw const ExportAuthException(ExportAuthOutcome.cancelled);
    }
    final bo = b['ownerId'], bd = b['deviceId'];
    final unbound = me.deviceId == null && me.sessionId == null;
    if (unbound ||
        bo is! String ||
        bd is! String ||
        bo != me.ownerId ||
        (me.deviceId != null && bd != me.deviceId) ||
        (me.sessionId != null &&
            (!_hex64.hasMatch(me.sessionId!) ||
                exportSessionNamespace(bo, bd) != me.sessionId)) ||
        (me.generation != null && b['generation'] != me.generation)) {
      throw const ExportRefusedException(ExportRefusal.identityMismatch);
    }
    // If the caller picked ids, the frozen set must be exactly that.
    if (entryIds != null) {
      final want = [...entryIds]..sort();
      if (want.length != entries.length ||
          [for (final e in entries) e.entryId].toString() != want.toString()) {
        throw StateError('export begin set');
      }
    }
    return ExportBegin(
      ownerId: b['ownerId'] as String,
      deviceId: b['deviceId'] as String,
      generation: b['generation'] as int,
      entries: entries,
      unavailable: un.cast<String>(),
      handle: (
        token: b['token'],
        options: b['options'],
        expiresAt: b['expiresAt'],
      ),
    );
  }

  @override
  Future<Map<String, Object?>> finish({
    required ExportBegin begin,
    required String ephemeralKey,
  }) async {
    if (!_finished.add(begin)) throw StateError('finish once per begin');
    final h =
        begin.handle as ({Object? token, Object? options, Object? expiresAt});
    final String request;
    try {
      request = passkeyRequestJson({
        'token': h.token,
        'options': h.options,
        'expiresAt': h.expiresAt,
      }, nowMs: nowMs());
    } on PasskeyException {
      throw const ExportAuthException(ExportAuthOutcome.failed);
    }
    if (_ended) throw const ExportAuthException(ExportAuthOutcome.cancelled);
    final assertion = await passkeys.get(request);
    if (assertion == null || _ended) {
      throw const ExportAuthException(ExportAuthOutcome.cancelled);
    }
    // `current` may wait for the app to resume; Back or dispose can happen
    // meanwhile, so the attempt is checked again after it, before any POST.
    if (!await current() || _ended) {
      throw const ExportAuthException(ExportAuthOutcome.cancelled);
    }
    final body = <String, dynamic>{
      'ephemeralKey': ephemeralKey,
      'entries': [
        for (final e in begin.entries)
          {'entryId': e.entryId, 'version': e.version},
      ],
      'token': h.token,
      'response': passkeyAssertionBody(assertion),
    };
    if (!exportRequestAllowed('/v1/manage/totp/export-finish', body)) {
      throw StateError('export request');
    }
    final r = await post('/v1/manage/totp/export-finish', body);
    if (!await current()) {
      throw const ExportAuthException(ExportAuthOutcome.cancelled);
    }
    if (r.status == 200 && r.body != null) {
      return Map<String, Object?>.from(r.body!);
    }
    if (r.status == 409 && r.body?['error'] == 'changed') {
      throw const ExportChangedException();
    }
    if (r.status == 403 || r.status == 401) {
      throw const ExportAuthException(ExportAuthOutcome.failed);
    }
    if (r.status == 429) {
      throw const ExportRefusedException(ExportRefusal.rateLimited);
    }
    throw StateError('export finish');
  }
}
