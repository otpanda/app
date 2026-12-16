import 'dart:typed_data';

import '../session_contract.dart';
import 'base32.dart';
import 'encrypted_workspace_database.dart';
import 'otp_account.dart';

/// A TOTP key added while offline that the server has not confirmed yet.
///
/// One batch shares a nonce and an admission id, so a retry of the same batch
/// is recognised by the server and never saves the keys twice. [sent] means an
/// upload was started and its outcome is not known: such a batch is only ever
/// checked or retried with the SAME nonce, never given a new one.
final class PendingAdd {
  PendingAdd({
    required this.localId,
    required this.batchNonce,
    required this.admissionId,
    required this.issuer,
    required this.account,
    required this.algorithm,
    required this.digits,
    required this.period,
    required String secretBase32,
    required this.createdAtMs,
    this.sent = false,
    this.catalogId,
  }) : _secret = secretBase32;

  factory PendingAdd.fromAccount(
    OtpAccount a, {
    required String localId,
    required String batchNonce,
    required String admissionId,
    required int createdAtMs,
    String? catalogId,
  }) => PendingAdd(
    localId: localId,
    batchNonce: batchNonce,
    admissionId: admissionId,
    issuer: a.issuer,
    account: a.accountName,
    algorithm: a.algorithm,
    digits: a.digits,
    period: a.period,
    secretBase32: encodeBase32(a.secretBytes()).replaceAll('=', ''),
    createdAtMs: createdAtMs,
    catalogId: catalogId,
  );

  final String localId, batchNonce, admissionId, account;
  final String? issuer;

  /// The catalogue entry picked when the key was added (brand icon), if any.
  final String? catalogId;
  final OtpAlgorithm algorithm;
  final int digits, period, createdAtMs;
  final bool sent;
  final String _secret;

  /// A fresh copy; the caller zeroes it when done.
  Uint8List secretBytes() => decodeBase32(_secret);

  /// How this key shows in the list before the server has it.
  ManagedEntry toEntry() => ManagedEntry.local(
    localId,
    issuer ?? account,
    issuer == null ? '' : account,
    digits,
    issuer: issuer,
    catalogId: catalogId,
  );

  /// The exact batch item the server's protocol 3 import expects. Built the
  /// same way every time, so a retry of a sent batch is byte-identical.
  Map<String, String> toUploadItem() {
    final label = issuer ?? account;
    final name = issuer == null || issuer == account ? '' : account;
    final q = <String>[
      'secret=${_secret.replaceAll('=', '')}',
      if (issuer != null) 'issuer=${Uri.encodeComponent(issuer!)}',
      'algorithm=${switch (algorithm) {
        OtpAlgorithm.sha1 => 'SHA1',
        OtpAlgorithm.sha256 => 'SHA256',
        OtpAlgorithm.sha512 => 'SHA512',
      }}',
      'digits=$digits',
      'period=$period',
    ];
    final path = issuer == null
        ? Uri.encodeComponent(account)
        : '${Uri.encodeComponent(issuer!)}:${Uri.encodeComponent(account)}';
    return {
      'label': label,
      'account': name,
      'secret': 'otpauth://totp/$path?${q.join('&')}',
      'catalogId': ?catalogId,
    };
  }

  PendingAdd asSent() => PendingAdd(
    localId: localId,
    batchNonce: batchNonce,
    admissionId: admissionId,
    issuer: issuer,
    account: account,
    algorithm: algorithm,
    digits: digits,
    period: period,
    secretBase32: _secret,
    createdAtMs: createdAtMs,
    sent: true,
    catalogId: catalogId,
  );

  Map<String, Object?> toJson() => {
    'localId': localId,
    'batchNonce': batchNonce,
    'admissionId': admissionId,
    'issuer': ?issuer,
    'catalogId': ?catalogId,
    'account': account,
    'algorithm': algorithm.name,
    'digits': digits,
    'period': period,
    'secretBase32': _secret,
    'createdAtMs': createdAtMs,
    'state': sent ? 'sent' : 'queued',
  };

  static PendingAdd fromJson(Map<String, Object?> v) => PendingAdd(
    localId: v['localId']! as String,
    batchNonce: v['batchNonce']! as String,
    admissionId: v['admissionId']! as String,
    issuer: v['issuer'] as String?,
    account: v['account']! as String,
    algorithm: OtpAlgorithm.values.byName(v['algorithm']! as String),
    digits: v['digits']! as int,
    period: v['period']! as int,
    secretBase32: v['secretBase32']! as String,
    createdAtMs: v['createdAtMs']! as int,
    sent: v['state'] == 'sent',
    catalogId: v['catalogId'] as String?,
  );

  @override
  String toString() => 'PendingAdd(redacted)';
}

/// The durable list of pending adds, in the encrypted workspace database.
final class PendingAddStore {
  PendingAddStore(this.database);
  final EncryptedWorkspaceDatabase database;
  static const maxPending = 500;

  /// Saves a whole batch or nothing. [alsoInTransaction] runs inside the same
  /// transaction (for example to write the custody-visible snapshot), so a
  /// failure there rolls the batch back too.
  void addBatch(List<PendingAdd> batch, {void Function()? alsoInTransaction}) {
    if (batch.isEmpty) throw ArgumentError('Empty batch');
    final nonces = {for (final p in batch) p.batchNonce};
    final admissions = {for (final p in batch) p.admissionId};
    if (nonces.length != 1 || admissions.length != 1) {
      throw ArgumentError('A batch shares one nonce and admission id');
    }
    database.transaction(() {
      final existing = database.records(
        EncryptedWorkspaceDatabase.pendingAddKind,
      );
      if (existing.length + batch.length > maxPending) {
        throw StateError('Too many keys waiting to sync');
      }
      for (final p in batch) {
        if (existing.containsKey(p.localId)) {
          throw StateError('Duplicate local id');
        }
        database.put(
          EncryptedWorkspaceDatabase.pendingAddKind,
          p.localId,
          p.toJson(),
        );
      }
      alsoInTransaction?.call();
    });
  }

  List<PendingAdd> list() =>
      [
        for (final r
            in database
                .records(EncryptedWorkspaceDatabase.pendingAddKind)
                .values)
          PendingAdd.fromJson(r),
      ]..sort((a, b) {
        final c = a.createdAtMs.compareTo(b.createdAtMs);
        return c != 0 ? c : a.localId.compareTo(b.localId);
      });

  int count() =>
      database.records(EncryptedWorkspaceDatabase.pendingAddKind).length;

  /// The OFF discard choice: forget every key added offline that the server
  /// never confirmed. Caller holds the transaction. Their seeds leave custody
  /// through the same OFF erase as everything else on this device.
  void dropAllInTransaction() {
    for (final id
        in database.records(EncryptedWorkspaceDatabase.pendingAddKind).keys) {
      database.remove(EncryptedWorkspaceDatabase.pendingAddKind, id);
    }
  }

  /// Marks a whole batch as uploaded-with-unknown-outcome.
  void markSent(String batchNonce) => database.transaction(() {
    for (final p in list().where((p) => p.batchNonce == batchNonce)) {
      database.put(
        EncryptedWorkspaceDatabase.pendingAddKind,
        p.localId,
        p.asSent().toJson(),
      );
    }
  });

  /// Removes confirmed adds. [alsoInTransaction] lets reconcile commit its own
  /// bookkeeping in the same transaction.
  void remove(
    Iterable<String> localIds, {
    void Function()? alsoInTransaction,
  }) => database.transaction(() {
    for (final id in localIds) {
      database.remove(EncryptedWorkspaceDatabase.pendingAddKind, id);
    }
    alsoInTransaction?.call();
  });
}
