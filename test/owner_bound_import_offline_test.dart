import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/import_recovery_journal.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/transfer/import_review.dart';
import 'package:otpanda_client/transfer/owner_bound_import_coordinator.dart';

final class _Journal implements ImportJournal {
  @override
  Future<ImportAttempt?> read() async => null;
  @override
  Future<bool> claim(ImportAttempt value) async => true;
  @override
  Future<bool> replace(ImportAttempt expected, ImportAttempt terminal) async =>
      true;
  @override
  Future<bool> clear(ImportAttempt expected) async => true;
}

void main() {
  final account = OtpAccount(
    issuer: 'Acme',
    accountName: 'me',
    secret: Uint8List.fromList(List.filled(20, 7)),
  );
  OwnerBoundImportCoordinator make({
    required bool offline,
    required List<int> added,
    bool ok = true,
    bool withLocal = true,
  }) => OwnerBoundImportCoordinator(
    deviceId: 'd',
    current: () async => true,
    readSession: () async => throw StateError('no connection'),
    post: (path, body) async => throw StateError('no connection'),
    journal: _Journal(),
    offline: () => offline,
    localAdd: withLocal
        ? (accounts) async {
            added.add(accounts.length);
            return ok;
          }
        : null,
  );

  test('an import with no connection is saved on this device', () async {
    final added = <int>[];
    final c = make(offline: true, added: added);
    expect(await c.save([account]), ImportSaveOutcome.saved);
    expect(added, [1]);
  });
  test('a local save that fails reports nothing saved', () async {
    final added = <int>[];
    final c = make(offline: true, added: added, ok: false);
    expect(await c.save([account]), ImportSaveOutcome.notSaved);
  });
  test('online imports never use the local path', () async {
    final added = <int>[];
    final c = make(offline: false, added: added);
    expect(await c.save([account]), ImportSaveOutcome.blocked);
    expect(added, isEmpty);
  });
  test('without a local saver the import stays blocked offline', () async {
    final added = <int>[];
    final c = make(offline: true, added: added, withLocal: false);
    expect(await c.save([account]), ImportSaveOutcome.blocked);
  });
}
