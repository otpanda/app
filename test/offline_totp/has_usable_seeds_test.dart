import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_seed_custody.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/session_contract.dart';

import 'fake_seed_custody.dart';

import 'package:otpanda_client/offline_totp/secret_store.dart';

const owner = 'synthetic';
const install = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

// #580 readiness: every managed TOTP entry must have a usable on-device seed
// before Codes is called offline-ready.
void main() {
  Future<NativeOfflineWorkspaceRuntime> open({
    List<ManagedEntry> entries = const [ManagedEntry('a', 'S', '', true, true)],
  }) async {
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 1797400000000);
    await runtime.open(
      keys: FakeSecretStore(),
      custody: FakeSeedCustody(),
      namespace: 'fixture',
      path:
          '${Directory.systemTemp.path}/has-usable-${identityHashCode(entries)}.db',
      owner: owner,
      install: install,
      epoch: 0,
      admittedFreshWorkspace: true,
      stillLocallyUnlocked: () => true,
    );
    runtime.publishAuthenticated(
      NativeWorkspaceSnapshot(
        ownerId: owner,
        installId: install,
        epoch: 0,
        savedAtMs: 1797400000000,
        entries: entries,
        codes: const [],
        sources: const [],
        unassigned: const [],
      ),
    );
    return runtime;
  }

  test('trivially ready when no managed TOTP entries exist', () async {
    final runtime = await open(entries: const []);
    addTearDown(runtime.dispose);
    expect(await runtime.hasUsableSeeds(owner), true);
  });

  test(
    'not ready before seeds arrive, ready after, not ready when disabled',
    () async {
      final custody = FakeSeedCustody();
      final runtime = NativeOfflineWorkspaceRuntime(clock: () => 1797400000000);
      addTearDown(runtime.dispose);
      await runtime.open(
        keys: FakeSecretStore(),
        custody: custody,
        namespace: 'fixture',
        path:
            '${Directory.systemTemp.createTempSync('has-usable-two-').path}/db',
        owner: owner,
        install: install,
        epoch: 0,
        admittedFreshWorkspace: true,
        stillLocallyUnlocked: () => true,
      );
      runtime.publishAuthenticated(
        NativeWorkspaceSnapshot(
          ownerId: owner,
          installId: install,
          epoch: 0,
          savedAtMs: 1797400000000,
          entries: const [ManagedEntry('a', 'S', '', true, true)],
          codes: const [],
          sources: const [],
          unassigned: const [],
        ),
      );
      expect(await runtime.hasUsableSeeds(owner), false);
      expect(await runtime.catalogOfflineReadiness(owner), isFalse);
      expect(await runtime.catalogOfflineReadiness('other'), isNull);
      await custody.enableOwner(owner, epoch: 0);
      await custody.provision(
        ownerId: owner,
        entryId: 'a',
        seedVersion: 1,
        algorithm: OtpAlgorithm.sha1,
        digits: 6,
        period: 30,
        seed: Uint8List.fromList(List<int>.generate(20, (i) => i + 7)),
        epoch: 0,
      );
      expect(await runtime.hasUsableSeeds(owner), true);
      expect(await runtime.catalogOfflineReadiness(owner), isTrue);
      custody.afterReadCatalog = () =>
          throw const CustodyException(CustodyError.locked);
      expect(await runtime.catalogOfflineReadiness(owner), isNull);
      custody.afterReadCatalog = null;
      custody.metadataDown = true;
      expect(await runtime.catalogOfflineReadiness(owner), isNull);
      custody.metadataDown = false;
      runtime.suspendNativeAdmission(owner, 0, true);
      expect(await runtime.catalogOfflineReadiness(owner), isNull);
      runtime.suspendNativeAdmission(owner, 0, false);
      await custody.delete(owner, 'a', seedVersion: 1);
      expect(await runtime.hasUsableSeeds(owner), false);
      expect(await runtime.catalogOfflineReadiness(owner), isFalse);
      runtime.lock();
      expect(await runtime.catalogOfflineReadiness(owner), isNull);
    },
  );

  test(
    'digit policy and a replacement snapshot fence catalog readiness',
    () async {
      final custody = FakeSeedCustody();
      final runtime = NativeOfflineWorkspaceRuntime(clock: () => 1797400000000);
      addTearDown(runtime.dispose);
      final dir = Directory.systemTemp.createTempSync('has-usable-policy-');
      addTearDown(() => dir.deleteSync(recursive: true));
      await runtime.open(
        keys: FakeSecretStore(),
        custody: custody,
        namespace: 'fixture',
        path: '${dir.path}/db',
        owner: owner,
        install: install,
        epoch: 0,
        admittedFreshWorkspace: true,
        stillLocallyUnlocked: () => true,
      );
      await custody.enableOwner(owner, epoch: 0);
      await custody.provision(
        ownerId: owner,
        entryId: 'a',
        seedVersion: 1,
        algorithm: OtpAlgorithm.sha1,
        digits: 6,
        period: 30,
        seed: Uint8List.fromList(List<int>.generate(20, (i) => i + 7)),
        epoch: 0,
      );
      void publish(int digits) {
        runtime.publishAuthenticated(
          NativeWorkspaceSnapshot(
            ownerId: owner,
            installId: install,
            epoch: 0,
            savedAtMs: 1797400000000,
            entries: [
              ManagedEntry('a', 'S', '', true, true, null, null, digits),
            ],
            codes: const [],
            sources: const [],
            unassigned: const [],
          ),
        );
      }

      publish(8);
      expect(await runtime.hasUsableSeeds(owner), isFalse);
      publish(6);
      expect(await runtime.hasUsableSeeds(owner), isTrue);
      final started = Completer<void>(), release = Completer<void>();
      custody.afterReadCatalog = () {
        started.complete();
        return release.future;
      };
      final pending = runtime.catalogOfflineReadiness(owner);
      await started.future;
      publish(8);
      custody.afterReadCatalog = null;
      release.complete();
      expect(await pending, isNull);
      expect(await runtime.hasUsableSeeds(owner), isFalse);
      expect(
        custody.generatedRequests,
        isEmpty,
        reason: 'readiness never uses keys',
      );
    },
  );

  test(
    'a positively gone wrapping key is reported; transient states are not',
    () async {
      final custody = FakeSeedCustody();
      final runtime = NativeOfflineWorkspaceRuntime(clock: () => 1797400000000);
      addTearDown(runtime.dispose);
      final dir = Directory.systemTemp.createTempSync('key-loss-');
      addTearDown(() => dir.deleteSync(recursive: true));
      await runtime.open(
        keys: FakeSecretStore(),
        custody: custody,
        namespace: 'fixture',
        path: '${dir.path}/db',
        owner: owner,
        install: install,
        epoch: 0,
        admittedFreshWorkspace: true,
        stillLocallyUnlocked: () => true,
      );
      await custody.enableOwner(owner, epoch: 0);
      await custody.provision(
        ownerId: owner,
        entryId: 'a',
        seedVersion: 1,
        algorithm: OtpAlgorithm.sha1,
        digits: 6,
        period: 30,
        seed: Uint8List.fromList(List<int>.generate(20, (i) => i + 7)),
        epoch: 0,
      );
      runtime.publishAuthenticated(
        NativeWorkspaceSnapshot(
          ownerId: owner,
          installId: install,
          epoch: 0,
          savedAtMs: 1797400000000,
          entries: const [ManagedEntry('a', 'S', '', true, true)],
          codes: const [],
          sources: const [],
          unassigned: const [],
        ),
      );
      final lost = <String>[];
      runtime.onKeyLoss = lost.add;
      custody.locked = true;
      await runtime.refreshLocalCodes();
      expect(lost, isEmpty, reason: 'a locked store is recoverable');
      custody.locked = false;
      custody.loseKey();
      await runtime.refreshLocalCodes();
      expect(lost, [owner], reason: 'the wrapping key is gone for good');
      custody.unavailable = true;
      await runtime.refreshLocalCodes();
      expect(lost, [owner], reason: 'an unavailable store is recoverable');
    },
  );
}
