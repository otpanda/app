import 'dart:convert';
import 'dart:math';

import '../import_recovery_journal.dart';

import '../native/native_device_routes.dart' show DevicePost;
import '../offline_totp/otp_account.dart';
import '../offline_totp/otpauth_uri.dart';
import 'import_review.dart';

/// One whole selection, one authenticated request, one atomic server batch
/// (protocol 3: importing never needs a passkey). A durable admission journal
/// blocks resend after process death. Nothing auto-retries, chunks, replaces
/// an entry or invents a new nonce after an unknown outcome. Restart recovery
/// reconciles the exact client-chosen admission, never replays the
/// seed-bearing selection.
class BatchImportSaver
    implements RecoverableImportSaver, ImportAcknowledgementSource {
  BatchImportSaver({
    required this.post,
    required this.current,
    required this.recovery,
    int Function()? nowMs,
  }) : nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  final DevicePost post;
  final Future<bool> Function() current;
  final int Function() nowMs;
  final ImportRecoveryBarrier recovery;
  ImportAttempt? _attempt;
  ImportAttempt? _shown;
  bool _busy = false;
  @override
  bool get atomic => true;

  static String _randomId(String prefix) =>
      '$prefix${base64UrlEncode(List.generate(24, (_) => Random.secure().nextInt(256)))}'
          .replaceAll('=', '');
  List<String>? _ids(Map<String, dynamic>? body, int count) {
    final raw = body?['entryIds'];
    if (raw is! List ||
        raw.length != count ||
        raw.any((x) => x is! String || x.isEmpty || x.length > 256) ||
        raw.toSet().length != raw.length) {
      return null;
    }
    return raw.cast<String>();
  }

  ImportSaveOutcome _mapped(ImportRecovery r) => switch (r) {
    ImportRecovery.saved => ImportSaveOutcome.saved,
    ImportRecovery.fenced => ImportSaveOutcome.notSaved,
    _ => ImportSaveOutcome.unknown,
  };
  @override
  Future<ImportSaveOutcome> reconcile() async {
    if (_busy) return ImportSaveOutcome.unknown;
    _busy = true;
    try {
      return await _reconcile();
    } finally {
      _busy = false;
    }
  }

  Future<ImportSaveOutcome> _reconcile() async {
    final attempt = _attempt;
    if (attempt == null) return ImportSaveOutcome.unknown;
    final rec = await recovery.journal.read();
    if (rec == null || !_sameAttempt(rec, attempt)) {
      return ImportSaveOutcome.unknown;
    }
    final result = _mapped(await recovery.reconcile());
    return _present(result);
  }

  bool _sameAttempt(ImportAttempt a, ImportAttempt b) =>
      a.ownerId == b.ownerId &&
      a.deviceId == b.deviceId &&
      a.nonce == b.nonce &&
      a.admissionId == b.admissionId &&
      a.count == b.count;
  Future<ImportSaveOutcome> _present(ImportSaveOutcome result) async {
    final rec = await recovery.journal.read(), attempt = _attempt;
    if (rec != null &&
        attempt != null &&
        _sameAttempt(rec, attempt) &&
        ((result == ImportSaveOutcome.saved && rec.outcome == 'saved') ||
            (result == ImportSaveOutcome.notSaved &&
                rec.outcome == 'fenced'))) {
      _shown = rec;
    }
    return result;
  }

  @override
  Future<bool> Function() captureShownAcknowledgement() {
    final shown = _shown;
    return () async {
      if (_busy) return false;
      if (shown == null) return true;
      _busy = true;
      try {
        final cleared = await recovery.acknowledge(shown);
        if (cleared && _shown?.encode() == shown.encode()) _shown = null;
        return cleared;
      } finally {
        _busy = false;
      }
    };
  }

  @override
  Future<bool> acknowledgeShown() => captureShownAcknowledgement()();

  @override
  Future<ImportSaveOutcome> save(List<OtpAccount> accounts) async {
    if (_busy) return ImportSaveOutcome.blocked;
    _busy = true;
    var finishStarted = false;
    try {
      final prior = await recovery.journal.read();
      if (prior != null) return ImportSaveOutcome.blocked;
      _attempt = null;
      _shown = null;
      if (accounts.isEmpty || accounts.length > 200) {
        return ImportSaveOutcome.notSaved;
      }
      final items = [
        for (final a in accounts)
          {
            // Never duplicate the name into the account field: when the source
            // gave no separate account name (or an identical one), it stays empty.
            'label': a.issuer ?? a.accountName,
            'account': a.issuer == null || a.issuer == a.accountName
                ? ''
                : a.accountName,
            'secret': encodeOtpauthUri(a),
          },
      ];
      if (items.any(
        (i) =>
            i['label']!.trim().isEmpty ||
            i['label']!.length > 120 ||
            i['account']!.length > 120 ||
            i['secret']!.length > 2048,
      )) {
        return ImportSaveOutcome.notSaved;
      }
      if (!await current()) {
        return ImportSaveOutcome.notSaved;
      }
      final nonce = _randomId('v2:'), admissionId = _randomId('');
      final body = {
        'protocol': 3,
        'admissionId': admissionId,
        'batchNonce': nonce,
        'items': items,
      };
      if (utf8.encode(jsonEncode(body)).length > 262000) {
        return ImportSaveOutcome.notSaved;
      }
      _attempt = ImportAttempt(
        ownerId: recovery.ownerId,
        deviceId: recovery.deviceId,
        nonce: nonce,
        admissionId: admissionId,
        count: accounts.length,
      );
      // The begin request itself commits, so the durable barrier is claimed
      // before it may leave the process, exactly like a finish under protocol 2.
      if (!await recovery.beforeFinish(_attempt!)) {
        return ImportSaveOutcome.unknown;
      }
      finishStarted = true;
      final begin = await post('/v1/manage/totp/batch-begin', body);
      if (!await current()) {
        // The begin itself commits; after it was sent, an unverifiable session
        // means the outcome is unknown, never "cancelled, nothing was saved".
        return await _reconcile();
      }
      final savedReply =
          (begin.status == 200 || begin.status == 201) &&
          begin.body != null &&
          begin.body!['status'] == 'saved';
      if (savedReply && begin.body!['protocol'] == 3) {
        final ids = _ids(begin.body, accounts.length);
        if (ids == null) return ImportSaveOutcome.unknown;
        final terminal = await recovery.recordSaved(_attempt!, ids);
        return terminal == ImportRecovery.saved
            ? await _present(ImportSaveOutcome.saved)
            : await _reconcile();
      }
      if (begin.status != 0) {
        // The server ANSWERED without saving. The commit is one atomic batch at
        // the end of the request, so a non-saved reply means nothing committed
        // and nothing is still in flight: the journal record can be dropped.
        // A lost reply (no answer at all) never reaches here; it reconciles.
        await recovery.journal.clear(_attempt!);
        if (begin.status == 429 && begin.body?['error'] == 'import_capacity') {
          return ImportSaveOutcome.capacity;
        }
        return ImportSaveOutcome.notSaved;
      }
      // A lost reply can coexist with a committed batch, and a plain read of
      // "none" cannot exclude a late commit. Only the server receipt is
      // terminal. The begin is never sent twice with these seeds.
      return await _reconcile();
    } catch (_) {
      return finishStarted ? await _reconcile() : ImportSaveOutcome.blocked;
    } finally {
      _busy = false;
    }
  }
}
