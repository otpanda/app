import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Every failure is non-purging. In particular, a transport timeout means the
/// native mutation may have completed. The caller must read durable state before
/// deciding whether to retry. This adapter never retries, erases or re-enrolls.
enum SeedSyncFailureKind {
  notEnrolled,
  missingKey,
  unavailable,
  metadataUnavailable,
  invalidInput,
  eraseIncomplete,
  disableRefused,
  installIdUnreadable,
  installIdMismatch,
  busy,
  wire,
  custody,
  malformedReply,
  unknownOutcome,
}

final class SeedSyncFailure implements Exception {
  const SeedSyncFailure(this.kind);
  final SeedSyncFailureKind kind;
  @override
  String toString() => 'SeedSyncFailure(${kind.name})';
}

final class SeedEnrollment {
  SeedEnrollment(
    this.keyId,
    Uint8List publicKey,
    this.generation,
    this.installId,
  ) : _publicKey = Uint8List.fromList(publicKey);
  final String keyId, installId;
  final int generation;
  final Uint8List _publicKey;
  Uint8List get publicKey => Uint8List.fromList(_publicKey);
}

final class SeedEnrollmentState {
  const SeedEnrollmentState(this.keyId, this.provable);
  final String? keyId;

  /// Only enrollment proof availability in this process, not server acceptance.
  final bool provable;
}

enum SeedEnrollmentPhase { prepared, signed, confirmed }

/// Durable native record of the one enrollment attempt. Read-only on the Dart
/// side. A `signed` phase means a signature may have reached the server, so the
/// attempt is an unknown outcome until key-signed status says otherwise.
final class SeedEnrollmentJournal {
  SeedEnrollmentJournal(
    this.keyId,
    Uint8List publicKey,
    this.installId,
    this.generation,
    this.phase,
    this.actionDigest,
  ) : _publicKey = Uint8List.fromList(publicKey);
  final String keyId, installId;
  final int generation;
  final SeedEnrollmentPhase phase;

  /// Null exactly while prepared. Lowercase hex SHA-256 once signed.
  final String? actionDigest;
  final Uint8List _publicKey;
  Uint8List get publicKey => Uint8List.fromList(_publicKey);
}

final class SeedEraseResult {
  const SeedEraseResult(
    this.seedsPurged,
    this.keyDeleted,
    this.epoch,
    this.retiredThrough,
  );
  final bool seedsPurged, keyDeleted;
  final int epoch;

  /// Exact epoch bound applied to custody, even if physical cleanup is owed.
  final int retiredThrough;
  bool get complete => seedsPurged && keyDeleted;
}

typedef SeedDisableNotice = ({
  String keyId,
  String installId,
  int generation,
  String signature,
});

enum SeedEraseReason { signOut, disable, ownerSwitch }

final class SeedBatchEntry {
  const SeedBatchEntry(
    this.entryId,
    this.seedVersion,
    this.algorithm,
    this.digits,
    this.periodSeconds,
  );
  final String entryId, algorithm;
  final int seedVersion, digits, periodSeconds;
  Map<String, Object> toWire() => {
    'entryId': entryId,
    'seedVersion': seedVersion,
    'algorithm': algorithm,
    'digits': digits,
    'periodSeconds': periodSeconds,
  };
}

final class SeedBatchStart {
  const SeedBatchStart(this.handleId, this.ephemeralPublic);
  final String handleId;

  /// Canonical unpadded base64url public point, as the native wire sends it.
  final String ephemeralPublic;
}

/// Inactive client boundary for the existing native contract. It constructs no
/// platform host or session and has no network access. No seed/private key is an
/// input or reply. Native owns proof bytes, clock, key binding and sealed open.
/// After ANY uncertain batch mutation, abandon that handle locally. Finish is
/// idempotent best-effort cleanup, not permission to replay sign/open. Unknown
/// begin may occupy a native slot until its 150s TTL; BUSY is not an erase reason.
/// After uncertain enroll/erase, reconcile durable owner/enrollment state and
/// previously journaled intent. This wrapper stores no intent or confirmation.
/// The server's own bound on one pull request (its `MAX_PULL`): the most entries
/// one signed batch may carry. It bounds a request, never an account: a larger
/// vault is pulled as several batches and published once at the end.
const int seedSyncMaxPull = 100;

final class SeedSyncChannel {
  SeedSyncChannel(this.channel, {this.timeout = const Duration(seconds: 15)});
  final MethodChannel channel;
  final Duration timeout;
  static const max = 9007199254740991;
  static final _id = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  static final _hex = RegExp(r'^[a-f0-9]{32}$');
  static final _install = RegExp(r'^[A-Za-z0-9_-]{22,64}$');
  static const _errors = {
    'NOT_ENROLLED': SeedSyncFailureKind.notEnrolled,
    'MISSING_KEY': SeedSyncFailureKind.missingKey,
    'UNAVAILABLE': SeedSyncFailureKind.unavailable,
    'METADATA_UNAVAILABLE': SeedSyncFailureKind.metadataUnavailable,
    'INVALID_INPUT': SeedSyncFailureKind.invalidInput,
    'ERASE_INCOMPLETE': SeedSyncFailureKind.eraseIncomplete,
    'DISABLE_REFUSED': SeedSyncFailureKind.disableRefused,
    'INSTALL_ID_UNREADABLE': SeedSyncFailureKind.installIdUnreadable,
    'INSTALL_ID_MISMATCH': SeedSyncFailureKind.installIdMismatch,
    'BUSY': SeedSyncFailureKind.busy,
  };
  static const _custodyErrors = {
    'LOCKED',
    'NOT_FOUND',
    'TAMPER',
    'VERSION_CONFLICT',
    'STALE_EPOCH',
    'EPOCH_MISMATCH',
    'DENIED',
    'DISABLED',
    'STALE_SNAPSHOT',
    'INVALID_SNAPSHOT',
    'UNSUPPORTED_SEED',
  };
  Never _bad() =>
      throw const SeedSyncFailure(SeedSyncFailureKind.malformedReply);
  Never _input() =>
      throw const SeedSyncFailure(SeedSyncFailureKind.invalidInput);
  Future<Object?> _call(
    String method,
    Map<String, Object?> args, {
    bool mutation = false,
  }) async {
    try {
      return await channel.invokeMethod<Object?>(method, args).timeout(timeout);
    } on TimeoutException {
      throw SeedSyncFailure(
        mutation
            ? SeedSyncFailureKind.unknownOutcome
            : SeedSyncFailureKind.unavailable,
      );
    } on MissingPluginException catch (e) {
      debugPrint(
        'otpanda: seed channel $method has no native handler: ${e.message ?? ''}',
      );
      throw const SeedSyncFailure(SeedSyncFailureKind.unavailable);
    } on PlatformException catch (e) {
      // The kind alone hides which native call refused and why, and every one of
      // these refusals is silent from outside. Name the platform code.
      debugPrint(
        'otpanda: seed channel $method refused: ${e.code} ${e.message ?? ''}',
      );
      final kind =
          _errors[e.code] ??
          (e.code.startsWith('WIRE_')
              ? SeedSyncFailureKind.wire
              : _custodyErrors.contains(e.code)
              ? SeedSyncFailureKind.custody
              : mutation
              ? SeedSyncFailureKind.unknownOutcome
              : SeedSyncFailureKind.unavailable);
      throw SeedSyncFailure(kind);
    } catch (e) {
      debugPrint('otpanda: seed channel $method threw ${e.runtimeType}: $e');
      throw SeedSyncFailure(
        mutation
            ? SeedSyncFailureKind.unknownOutcome
            : SeedSyncFailureKind.unavailable,
      );
    }
  }

  /// Malformed mutation replies include failed echoes after a successful call.
  /// None establish whether the side effect happened. Never replay blindly.
  Future<T> _mutation<T>(Future<T> Function() run) async {
    try {
      return await run();
    } on SeedSyncFailure catch (e) {
      if (e.kind == SeedSyncFailureKind.malformedReply) {
        throw const SeedSyncFailure(SeedSyncFailureKind.unknownOutcome);
      }
      rethrow;
    } catch (_) {
      throw const SeedSyncFailure(SeedSyncFailureKind.unknownOutcome);
    }
  }

  Map<Object?, Object?> _map(Object? value, Set<String> keys) {
    if (value is! Map ||
        value.length != keys.length ||
        !keys.every(value.containsKey)) {
      _bad();
    }
    return value;
  }

  String _str(Object? v, RegExp pattern) {
    if (v is! String || !pattern.hasMatch(v)) _bad();
    return v;
  }

  int _num(Object? v) {
    if (v is! int || v < 0 || v > max) _bad();
    return v;
  }

  bool _bool(Object? v) {
    if (v is! bool) _bad();
    return v;
  }

  void _owner(String owner) {
    if (!_id.hasMatch(owner)) _input();
  }

  void _number(int v) {
    if (v < 0 || v > max) _input();
  }

  Uint8List _point(Object? v) {
    if (v is! Uint8List || v.length != 65 || v[0] != 4) _bad();
    // Native already verifies the curve. This is strict channel shape only.
    return v;
  }

  String _publicText(Object? value) {
    if (value is! String || value.length != 87) _bad();
    try {
      final bytes = base64Url.decode('$value=');
      if (bytes.length != 65 ||
          bytes[0] != 4 ||
          base64UrlEncode(bytes).replaceAll('=', '') != value) {
        _bad();
      }
    } on FormatException {
      _bad();
    }
    return value;
  }

  String _signature(Object? v) {
    if (v is! String || !RegExp(r'^[A-Za-z0-9_-]{86}$').hasMatch(v)) _bad();
    try {
      final b = base64Url.decode('$v==');
      if (b.length != 64 || base64UrlEncode(b).replaceAll('=', '') != v) _bad();
    } on FormatException {
      _bad();
    }
    return v;
  }

  Future<SeedEnrollmentState> state(String owner) async {
    _owner(owner);
    final m = _map(await _call('syncEnrollmentState', {'owner': owner}), {
      'keyId',
      'provable',
    });
    final key = m['keyId'] == null ? null : _str(m['keyId'], _hex),
        provable = _bool(m['provable']);
    if (key == null && provable) _bad();
    return SeedEnrollmentState(key, provable);
  }

  /// A fresh key is created on every invocation. Never use as an automatic
  /// retry for timeout, missing key, install mismatch or unconfirmed enrollment.
  Future<SeedEnrollment> enroll({
    required String owner,
    required String installId,
    required int generation,
  }) async {
    return _mutation(() async {
      _owner(owner);
      _number(generation);
      if (!_install.hasMatch(installId)) _input();
      final m = _map(
        await _call('syncEnroll', {
          'owner': owner,
          'installId': installId,
          'generation': generation,
        }, mutation: true),
        {'keyId', 'publicKey', 'generation', 'installId'},
      );
      final key = _str(m['keyId'], _hex),
          returnedInstall = _str(m['installId'], _install),
          gen = _num(m['generation']);
      if (returnedInstall != installId || gen != generation) _bad();
      return SeedEnrollment(key, _point(m['publicKey']), gen, returnedInstall);
    });
  }

  /// Create-only: native refuses with eraseIncomplete when any key exists. Never
  /// a retry for a timeout; read [enrollmentJournal] first.
  Future<SeedEnrollment> prepareEnrollment({
    required String owner,
    required String installId,
    required int generation,
    int? grantEpoch,
  }) async {
    return _mutation(() async {
      _owner(owner);
      _number(generation);
      if (!_install.hasMatch(installId)) _input();
      final m = _map(
        await _call('syncPrepareEnrollment', {
          'owner': owner,
          'installId': installId,
          'generation': generation,
          'grantEpoch': ?grantEpoch,
        }, mutation: true),
        {'keyId', 'publicKey', 'generation', 'installId'},
      );
      final key = _str(m['keyId'], _hex),
          returnedInstall = _str(m['installId'], _install),
          gen = _num(m['generation']);
      if (returnedInstall != installId || gen != generation) _bad();
      return SeedEnrollment(key, _point(m['publicKey']), gen, returnedInstall);
    });
  }

  /// The durable preflight for enrollment without a new passkey assertion.
  Future<bool> permitsAutomaticEnrollment(String owner) async {
    _owner(owner);
    final raw = await _call('syncPermitsAutomaticEnrollment', {'owner': owner});
    if (raw is! bool) _bad();
    return raw;
  }

  /// Durable read. Null means no enrollment key exists for the owner.
  Future<SeedEnrollmentJournal?> enrollmentJournal(String owner) async {
    _owner(owner);
    final raw = await _call('syncEnrollmentJournal', {'owner': owner});
    if (raw == null) return null;
    final m = _map(raw, {
      'keyId',
      'publicKey',
      'installId',
      'generation',
      'phase',
      'actionDigest',
    });
    final phase = switch (m['phase']) {
      'prepared' => SeedEnrollmentPhase.prepared,
      'signed' => SeedEnrollmentPhase.signed,
      'confirmed' => SeedEnrollmentPhase.confirmed,
      _ => _bad(),
    };
    final digest = m['actionDigest'];
    if (phase == SeedEnrollmentPhase.prepared) {
      if (digest != null) _bad();
    } else {
      if (digest is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
        _bad();
      }
    }
    return SeedEnrollmentJournal(
      _str(m['keyId'], _hex),
      _point(m['publicKey']),
      _str(m['installId'], _install),
      _num(m['generation']),
      phase,
      digest as String?,
    );
  }

  /// Only after an exact successful finish or key-signed status `active` for
  /// this key. Returns false when native does not hold that exact signed tuple.
  Future<bool> confirmEnrollment({
    required String owner,
    required String keyId,
    required String actionDigest,
    int? grantEpoch,
  }) async {
    return _mutation(() async {
      _owner(owner);
      if (!_hex.hasMatch(keyId) ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(actionDigest)) {
        _input();
      }
      return _bool(
        await _call('syncConfirmEnrollment', {
          'owner': owner,
          'keyId': keyId,
          'actionDigest': actionDigest,
          'grantEpoch': ?grantEpoch,
        }, mutation: true),
      );
    });
  }

  Future<String> enrollProof({
    required String owner,
    required String keyId,
    required String challenge,
    required String actionDigest,
    required int expiresAt,
    int? grantEpoch,
  }) => _proof('syncSignEnrollProof', owner, keyId, challenge, expiresAt, {
    'actionDigest': actionDigest,
    'grantEpoch': ?grantEpoch,
  });
  Future<String> snapshotProof({
    required String owner,
    required String keyId,
    required String deviceId,
    required int generation,
    required int epoch,
    required String challenge,
    required int expiresAt,
  }) => _proof('syncSignSnapshotProof', owner, keyId, challenge, expiresAt, {
    'deviceId': deviceId,
    'generation': generation,
    'epoch': epoch,
  });
  Future<String> revokeProof({
    required String owner,
    required String keyId,
    required String deviceId,
    required int generation,
    required String challenge,
    required int expiresAt,
  }) => _proof('syncSignRevokeProof', owner, keyId, challenge, expiresAt, {
    'deviceId': deviceId,
    'generation': generation,
  });

  /// Signature over a `seed-sync-ready` challenge: the install has published the
  /// whole set, so the server may mark this key ready for "Works offline".
  Future<String> readyProof({
    required String owner,
    required String keyId,
    required String deviceId,
    required int generation,
    required String challenge,
    required int expiresAt,
  }) => _proof('syncSignReadyProof', owner, keyId, challenge, expiresAt, {
    'deviceId': deviceId,
    'generation': generation,
  });
  Future<String> _proof(
    String method,
    String owner,
    String keyId,
    String challenge,
    int expiresAt,
    Map<String, Object> extra,
  ) async {
    _owner(owner);
    _number(expiresAt);
    for (final field in ['generation', 'epoch', 'grantEpoch']) {
      if (extra.containsKey(field)) _number(extra[field] as int);
    }
    if (extra.containsKey('deviceId')) _owner(extra['deviceId'] as String);
    if (extra.containsKey('actionDigest') &&
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(extra['actionDigest'] as String)) {
      _input();
    }
    if (!_hex.hasMatch(keyId) ||
        !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(challenge)) {
      _input();
    }
    return _signature(
      await _call(method, {
        'owner': owner,
        'keyId': keyId,
        'challenge': challenge,
        'expiresAt': expiresAt,
        ...extra,
      }),
    );
  }

  /// Read a native-observed loss; Dart never asks to delete from this path.
  Future<({int through, bool denied, bool complete})?> nativeLossReceipt(
    String owner,
  ) async {
    _owner(owner);
    final raw = await _call('syncNativeLossReceipt', {'owner': owner});
    if (raw == null) return null;
    final m = _map(raw, {'through', 'denied', 'complete'});
    final denied = _bool(m['denied']), complete = _bool(m['complete']);
    if (complete && !denied) _bad();
    return (through: _num(m['through']), denied: denied, complete: complete);
  }

  Future<SeedEraseResult> erase({
    required String owner,
    required int epoch,
    required SeedEraseReason reason,
  }) async {
    return _mutation(() async {
      _owner(owner);
      _number(epoch);
      final trigger = switch (reason) {
        SeedEraseReason.signOut => 'sign_out',
        SeedEraseReason.disable => 'disable',
        SeedEraseReason.ownerSwitch => 'owner_switch',
      };
      final m = _map(
        await _call('syncErase', {
          'owner': owner,
          'epoch': epoch,
          'trigger': trigger,
        }, mutation: true),
        {'seedsPurged', 'keyDeleted', 'epoch', 'retiredThrough'},
      );
      final e = _num(m['epoch']);
      final through = _num(m['retiredThrough']);
      if (through < epoch || through >= e) _bad();
      return SeedEraseResult(
        _bool(m['seedsPurged']),
        _bool(m['keyDeleted']),
        e,
        through,
      );
    });
  }

  /// Explicit OFF, bound to the confirmed enrollment that the user saw.
  Future<SeedEraseResult> disableBound({
    required String owner,
    required String install,
    required int epoch,
    required String keyId,
    required bool discardQueue,
  }) => _mutation(() async {
    _owner(owner);
    _number(epoch);
    if (!_install.hasMatch(install) || !_hex.hasMatch(keyId)) _input();
    final m = _map(
      await _call('syncDisableBound', {
        'owner': owner,
        'install': install,
        'epoch': epoch,
        'keyId': keyId,
        'queue': discardQueue ? 'discard' : 'keep',
      }, mutation: true),
      {'seedsPurged', 'keyDeleted', 'epoch', 'retiredThrough'},
    );
    final next = _num(m['epoch']);
    if (_num(m['retiredThrough']) != epoch || next != epoch + 1) _bad();
    return SeedEraseResult(
      _bool(m['seedsPurged']),
      _bool(m['keyDeleted']),
      next,
      epoch,
    );
  });

  Future<List<SeedDisableNotice>> disableNotices(String owner) async {
    _owner(owner);
    final rows = _map(await _call('syncDisableNotices', {'owner': owner}), {
      'notices',
    })['notices'];
    if (rows is! List || rows.length > 16) _bad();
    final results = <SeedDisableNotice>[];
    final installs = <String>{};
    for (final row in rows) {
      final value = _map(row, {
        'keyId',
        'installId',
        'generation',
        'signature',
      });
      final install = _str(value['installId'], _install);
      if (!installs.add(install)) _bad();
      results.add((
        keyId: _str(value['keyId'], _hex),
        installId: install,
        generation: _num(value['generation']),
        signature: _signature(value['signature']),
      ));
    }
    return List.unmodifiable(results);
  }

  Future<void> acknowledgeDisabled(
    String owner,
    SeedDisableNotice notice,
  ) async {
    _owner(owner);
    _str(notice.keyId, _hex);
    _str(notice.installId, _install);
    _number(notice.generation);
    _bool(
      await _call('syncAcknowledgeDisabled', {
        'owner': owner,
        'keyId': notice.keyId,
        'installId': notice.installId,
        'generation': notice.generation,
      }, mutation: true),
    );
  }

  Future<SeedBatchStart> begin({
    required String owner,
    required String deviceId,
    required int generation,
    required int epoch,
    required int revision,
    required List<SeedBatchEntry> entries,
  }) async {
    return _mutation(() async {
      _owner(owner);
      _owner(deviceId);
      _number(generation);
      _number(epoch);
      _number(revision);
      if (revision < 1) _input();
      if (entries.isEmpty ||
          entries.length > seedSyncMaxPull ||
          entries.map((e) => e.entryId).toSet().length != entries.length) {
        _input();
      }
      for (final e in entries) {
        _owner(e.entryId);
        _number(e.seedVersion);
        if (!{'SHA-1', 'SHA-256', 'SHA-512'}.contains(e.algorithm) ||
            e.digits < 6 ||
            e.digits > 10 ||
            e.periodSeconds < 1 ||
            e.periodSeconds > 86400) {
          _input();
        }
      }
      final m = _map(
        await _call('syncBatchBegin', {
          'owner': owner,
          'deviceId': deviceId,
          'generation': generation,
          'epoch': epoch,
          'revision': revision,
          'entries': entries.map((e) => e.toWire()).toList(),
        }, mutation: true),
        {'handleId', 'ephemeralPublic'},
      );
      return SeedBatchStart(
        _str(m['handleId'], _hex),
        _publicText(m['ephemeralPublic']),
      );
    });
  }

  Future<void> bind(
    String handleId, {
    required String challenge,
    required int expiresAt,
  }) async {
    return _mutation(() async {
      _handle(handleId);
      _number(expiresAt);
      if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(challenge)) _input();
      if (await _call('syncBatchBind', {
            'handleId': handleId,
            'challenge': challenge,
            'expiresAt': expiresAt,
          }, mutation: true) !=
          null) {
        _bad();
      }
    });
  }

  void _handle(String handleId) {
    if (!_hex.hasMatch(handleId)) _input();
  }

  Future<String> signBatch(String handleId) async {
    return _mutation(() async {
      _handle(handleId);
      return _signature(
        await _call('syncBatchSign', {'handleId': handleId}, mutation: true),
      );
    });
  }

  void _encodedInput(
    String value, {
    int? exact,
    int min = 0,
    int maxBytes = 144,
  }) {
    if (value.length > maxBytes * 2 ||
        !RegExp(r'^[A-Za-z0-9_-]*$').hasMatch(value)) {
      _input();
    }
    try {
      final b = base64Url.decode(base64Url.normalize(value));
      if ((exact != null && b.length != exact) ||
          b.length < min ||
          b.length > maxBytes ||
          base64UrlEncode(b).replaceAll('=', '') != value) {
        _input();
      }
    } on FormatException {
      _input();
    }
  }

  List<String> _pending(Object? value) {
    final rows = _map(value, {'pending'})['pending'];
    if (rows is! List ||
        rows.length > seedSyncMaxPull ||
        rows.toSet().length != rows.length) {
      _bad();
    }
    return List.unmodifiable(rows.map((v) => _str(v, _id)));
  }

  Future<List<String>> open(
    String handleId, {
    required String entryId,
    required String serverPublicKey,
    required String nonce,
    required String ciphertext,
  }) async {
    return _mutation(() async {
      _handle(handleId);
      _owner(entryId);
      _encodedInput(serverPublicKey, exact: 65, maxBytes: 65);
      _encodedInput(nonce, exact: 12, maxBytes: 12);
      _encodedInput(ciphertext, min: 26, maxBytes: 144);
      return _pending(
        await _call('syncBatchOpen', {
          'handleId': handleId,
          'entryId': entryId,
          'serverPublicKey': serverPublicKey,
          'nonce': nonce,
          'ciphertext': ciphertext,
        }, mutation: true),
      );
    });
  }

  /// Opens every sealed entry of one batch in ONE native call. Native decrypts
  /// them all before the first one reaches custody, so the reply means the whole
  /// set is published or none of it is; a failure leaves custody untouched and
  /// discards the handle.
  Future<List<String>> openAll(
    String handleId, {
    required String serverPublicKey,
    required List<({String entryId, String nonce, String ciphertext})> entries,
  }) async {
    return _mutation(() async {
      _handle(handleId);
      if (entries.isEmpty || entries.length > seedSyncMaxPull) _input();
      _encodedInput(serverPublicKey, exact: 65, maxBytes: 65);
      final seen = <String>{};
      for (final e in entries) {
        _owner(e.entryId);
        if (!seen.add(e.entryId)) _input();
        _encodedInput(e.nonce, exact: 12, maxBytes: 12);
        _encodedInput(e.ciphertext, min: 26, maxBytes: 144);
      }
      return _pending(
        await _call('syncBatchOpenAll', {
          'handleId': handleId,
          'serverPublicKey': serverPublicKey,
          'entries': [
            for (final e in entries)
              {
                'entryId': e.entryId,
                'nonce': e.nonce,
                'ciphertext': e.ciphertext,
              },
          ],
        }, mutation: true),
      );
    });
  }

  Future<List<String>> skip(String handleId, String entryId) async {
    return _mutation(() async {
      _handle(handleId);
      _owner(entryId);
      return _pending(
        await _call('syncBatchSkip', {
          'handleId': handleId,
          'entryId': entryId,
        }, mutation: true),
      );
    });
  }

  Future<void> finish(String handleId) async {
    return _mutation(() async {
      _handle(handleId);
      if (await _call('syncBatchFinish', {
            'handleId': handleId,
          }, mutation: true) !=
          null) {
        _bad();
      }
    });
  }

  /// Publishes every batch staged for this pull in ONE custody save. This is the
  /// only call that makes a pull visible; anything else leaves the offline set
  /// exactly as it was. It names the snapshot, not a handle: each batch has its
  /// own handle, and the commit follows the last of them.
  Future<int> commitBatch({
    required String owner,
    required int epoch,
    required int revision,
    required int generation,
  }) async {
    return _mutation(() async {
      _owner(owner);
      _number(epoch);
      _number(revision);
      _number(generation);
      if (revision < 1) _input();
      final m = _map(
        await _call('syncBatchCommit', {
          'owner': owner,
          'epoch': epoch,
          'revision': revision,
          'generation': generation,
        }, mutation: true),
        {'published'},
      );
      final published = m['published'];
      if (published is! int || published < 0) _bad();
      return published;
    });
  }

  /// Drops a staged pull (run start, or a pull that can never commit). Nothing
  /// was visible, so this changes no read path.
  Future<void> discardStage(String owner) async {
    return _mutation(() async {
      _owner(owner);
      final m = _map(
        await _call('syncStageDiscard', {'owner': owner}, mutation: true),
        {'discarded'},
      );
      if (m['discarded'] is! bool) _bad();
    });
  }
}
