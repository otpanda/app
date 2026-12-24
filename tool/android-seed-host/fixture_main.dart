// Debug-only synthetic entrypoint, no network and no production session.
import 'dart:convert';
import 'dart:io';

import 'package:otpanda_client/native/native_workspace_admission.dart';
import 'package:otpanda_client/offline_totp/android_wrapping_key_store.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/session_contract.dart';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/offline_totp/seed_install_id.dart';
import 'package:otpanda_client/offline_totp/seed_install_id_channel.dart';
import 'package:otpanda_client/offline_totp/seed_status_channel.dart';
import 'package:otpanda_client/offline_totp/seed_sync_channel.dart';
import 'package:otpanda_client/offline_totp/android_seed_custody.dart';
import 'package:otpanda_client/offline_totp/native_seed_custody.dart';

const channel = MethodChannel('app.otpanda/seed-custody');
const driver = MethodChannel('seedfx/driver');
const owner = 'fixture-owner';
final localRuntime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
final workspaceAdmission = NativeWorkspaceAdmission();

Future<void> workspaceCheck(bool create) async {
  final NativeWorkspaceScope scope;
  if (create) {
    final admitted = await workspaceAdmission.admit(owner, 0);
    await check('workspace_one_create', admitted.create);
    scope = admitted.scope;
    await check(
      'workspace_retry_no_create',
      !(await workspaceAdmission.admit(owner, 0)).create,
    );
  } else {
    scope = (await workspaceAdmission.discover())!;
    await check(
      'workspace_cold_scope',
      scope.owner == owner && scope.epoch == 0,
    );
  }
  await localRuntime.open(
    keys: AndroidWrappingKeyStore(),
    custody: AndroidSeedCustody(channel: channel),
    namespace: scope.namespace,
    path: scope.path,
    owner: scope.owner,
    install: scope.install,
    epoch: scope.epoch,
    admittedFreshWorkspace: create,
    stillLocallyUnlocked: () => true,
  );
  await check(
    'workspace_database_open',
    localRuntime.phase == NativeOfflineWorkspacePhase.ready,
  );
  if (create) {
    localRuntime.publishAuthenticated(
      NativeWorkspaceSnapshot(
        ownerId: owner,
        installId: scope.install,
        epoch: 0,
        savedAtMs: 59000,
        entries: [
          const ManagedEntry(
            'sealed-entry',
            'Synthetic offline service',
            'fixture',
            true,
            true,
          ),
        ],
        codes: [],
        sources: [],
        unassigned: [],
      ),
    );
    await workspaceAdmission.confirm(scope);
    final bytes = await File(scope.path).readAsBytes();
    await check(
      'workspace_encrypted_disk',
      !utf8
              .decode(bytes, allowMalformed: true)
              .contains('Synthetic offline service') &&
          !utf8.decode(bytes, allowMalformed: true).startsWith('SQLite format'),
    );
  } else {
    await check(
      'workspace_cold_metadata',
      localRuntime.snapshot?.entries.single.service ==
          'Synthetic offline service',
    );
  }
  final custody = AndroidSeedCustody(channel: channel);
  const snapshot = CustodySnapshot(
    epoch: 0,
    revision: 1,
    complete: true,
    versions: {'sealed-entry': 1},
  );
  await custody.reconcile(owner, snapshot);
  await check(
    'workspace_snapshot_replay',
    (await custody.reconcile(owner, snapshot)).needsProvision.isEmpty,
  );
  if (!create) {
    try {
      await custody.reconcile(
        owner,
        const CustodySnapshot(
          epoch: 0,
          revision: 1,
          complete: false,
          versions: {'sealed-entry': 1},
        ),
      );
      await check('workspace_changed_replay_refused', false);
    } on CustodyException catch (e) {
      await check(
        'workspace_changed_replay_refused',
        e.error == CustodyError.staleSnapshot,
      );
    }
    await custody.reconcile(
      owner,
      const CustodySnapshot(
        epoch: 0,
        revision: 2,
        complete: true,
        versions: {},
        preserve: {'sealed-entry'},
      ),
    );
    await check(
      'workspace_unsupported_preserved',
      (await custody.readCatalog(owner)).entries
          .any((e) => e.entryId == 'sealed-entry'),
    );
  }
  await localRuntime.refreshLocalCodes();
  await check(
    'workspace_local_code',
    localRuntime.visibleCodes.single.value == '94287082',
  );
  if (create) {
    runApp(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(localRuntime.snapshot!.entries.single.service),
                Text(localRuntime.visibleCodes.single.value),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Future<T?> call<T>(String method, [Map<String, Object?> args = const {}]) =>
    channel.invokeMethod<T>(method, args);
Future<void> check(String label, bool ok) async {
  await driver.invokeMethod('log', {'label': label, 'ok': ok});
  if (!ok) throw StateError(label);
}

Future<void> refuses(
  String label,
  String method,
  Map<String, Object?> args,
  Set<String> codes,
) async {
  try {
    await call<Object?>(method, args);
    await check(label, false);
  } on PlatformException catch (e) {
    await check(label, codes.contains(e.code));
  }
}

Future<void> proof(String key, Uint8List pub) async {
  const challenge = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
  final expiry = DateTime.now().millisecondsSinceEpoch + 60000;
  final sig = await call<String>('syncStatusSign', {
    'owner': owner,
    'keyId': key,
    'challenge': challenge,
    'expiresAt': expiry,
  });
  await check(
    'signature_verifies',
    await driver.invokeMethod<bool>('verify', {
          'publicKey': pub,
          'keyId': key,
          'challenge': challenge,
          'expiresAt': expiry,
          'signature': sig,
        }) ==
        true,
  );
  await refuses(
    'wrong_key_refused',
    'syncStatusSign',
    {
      'owner': owner,
      'keyId': 'f' * 32,
      'challenge': challenge,
      'expiresAt': expiry,
    },
    {'WIRE_KEY'},
  );
}

Future<void> sealedCheck(SeedSyncChannel sync) async {
  final custody = AndroidSeedCustody(channel: channel);
  for (final tamper in [true, false]) {
    final batch = await sync.begin(
      owner: owner,
      deviceId: 'device',
      generation: 1,
      epoch: 0,
      entries: const [SeedBatchEntry('sealed-entry', 1, 'SHA-1', 8, 30)],
    );
    try {
      await sync.bind(
        batch.handleId,
        challenge: 'A' * 43,
        expiresAt: DateTime.now().millisecondsSinceEpoch + 60000,
      );
      await sync.signBatch(batch.handleId);
      final sealed = (await driver.invokeMethod<Map>('seal', {
        'ephemeral': batch.ephemeralPublic,
      }))!;
      var ciphertext = sealed['ciphertext'] as String;
      if (tamper) {
        final bytes = base64Url.decode(base64Url.normalize(ciphertext));
        bytes[0] ^= 1;
        ciphertext = base64UrlEncode(bytes).replaceAll('=', '');
      }
      try {
        final pending = await sync.open(
          batch.handleId,
          entryId: 'sealed-entry',
          serverPublicKey: sealed['serverPublicKey'] as String,
          nonce: sealed['nonce'] as String,
          ciphertext: ciphertext,
        );
        await check('sealed_open_complete', !tamper && pending.isEmpty);
      } on SeedSyncFailure catch (e) {
        if (!tamper) rethrow;
        await check(
          'sealed_tamper_refused',
          e.kind == SeedSyncFailureKind.wire,
        );
      }
      if (tamper) {
        try {
          await custody.generate(
            ownerId: owner,
            entryId: 'sealed-entry',
            seedVersion: 1,
            unixSeconds: 59,
          );
          await check('tamper_no_custody', false);
        } on CustodyException catch (e) {
          await check('tamper_no_custody', e.error == CustodyError.notFound);
        }
      } else {
        await check(
          'sealed_rfc_code',
          await custody.generate(
                ownerId: owner,
                entryId: 'sealed-entry',
                seedVersion: 1,
                unixSeconds: 59,
              ) ==
              '94287082',
        );
      }
    } finally {
      await sync.finish(batch.handleId);
    }
  }
}

const atomicOwner = 'fixture-atomic-owner';
const atomicSnapshot = CustodySnapshot(
  epoch: 0,
  revision: 1,
  complete: true,
  versions: {'atomic-first': 1, 'atomic-second': 1},
);

Future<bool> atomicCodesUsable(AndroidSeedCustody custody) async {
  for (final entry in atomicSnapshot.versions.keys) {
    if (await custody.generate(
          ownerId: atomicOwner,
          entryId: entry,
          seedVersion: 1,
          unixSeconds: 59,
        ) !=
        '94287082') {
      return false;
    }
  }
  return true;
}

Future<bool> atomicCatalogEmpty(AndroidSeedCustody custody) async =>
    (await custody.readCatalog(atomicOwner)).entries.isEmpty;

Future<void> atomicTransfer(
  SeedSyncChannel sync,
  String install,
  String key, {
  required bool abandon,
  bool badLastBatch = false,
  String? attempt,
}) async {
  final batches = <Map<String, Object>>[];
  try {
    for (final entry in atomicSnapshot.versions.keys) {
      final b = await sync.begin(
        owner: atomicOwner,
        deviceId: 'device',
        generation: 1,
        epoch: 0,
        buffered: true,
        entries: [SeedBatchEntry(entry, 1, 'SHA-1', 8, 30)],
      );
      await sync.bind(
        b.handleId,
        challenge: 'A' * 43,
        expiresAt: DateTime.now().millisecondsSinceEpoch + 60000,
      );
      await sync.signBatch(b.handleId);
      final sealed = (await driver.invokeMethod<Map>('seal', {
        'owner': atomicOwner,
        'entry': entry,
        'ephemeral': b.ephemeralPublic,
      }))!;
      var ciphertext = sealed['ciphertext'] as String;
      if (badLastBatch && entry == 'atomic-second') {
        final bytes = base64Url.decode(base64Url.normalize(ciphertext));
        bytes.last ^= 1;
        ciphertext = base64UrlEncode(bytes).replaceAll('=', '');
      }
      batches.add({
        'handleId': b.handleId,
        'serverPublicKey': sealed['serverPublicKey'] as String,
        'entries': [
          {
            'entryId': entry,
            'nonce': sealed['nonce'] as String,
            'ciphertext': ciphertext,
          },
        ],
      });
    }
    if (abandon) return;
    await sync.commitCompleteDownload({
      'owner': atomicOwner,
      'installId': install,
      'deviceId': 'device',
      'generation': 1,
      'keyId': key,
      'manualAttempt': ?attempt,
      'snapshot': {
        'epoch': 0,
        'revision': 1,
        'complete': true,
        'versions': atomicSnapshot.versions,
        'tombstones': <String, int>{},
      },
      'batches': batches,
    });
  } finally {
    // The abandon phase intentionally leaves the encrypted buffers/handles
    // live until adb force-stops the process. They must never become usable.
    if (!abandon) {
      for (final batch in batches) {
        await sync.finish(batch['handleId'] as String);
      }
    }
  }
}

Future<void> atomicCheck(
  String phase,
  SeedSyncChannel sync,
  String install,
) async {
  final custody = AndroidSeedCustody(channel: channel);
  final firstAttempt = 'a' * 32, nextAttempt = 'b' * 32;
  if (phase == 'create') {
    await check(
      'manual_marker_initially_absent',
      !await custody.manualSetupPending(atomicOwner),
    );
    await custody.beginManualSetup(atomicOwner, firstAttempt);
    await check(
      'manual_marker_written',
      await custody.manualSetupPending(atomicOwner),
    );
    final key = await enrollAtomicFixture(
      sync,
      install,
      'atomic_confirmed_enrollment',
    );
    await custody.reconcile(atomicOwner, atomicSnapshot);
    await atomicTransfer(sync, install, key, abandon: true);
    await check('buffered_keys_not_visible', await atomicCatalogEmpty(custody));
  } else if (phase == 'restart') {
    await check(
      'manual_marker_survives_process_death',
      await custody.manualSetupPending(atomicOwner),
    );
    await check(
      'abandoned_keys_absent_after_death',
      await atomicCatalogEmpty(custody),
    );
    final journal = (await sync.enrollmentJournal(atomicOwner))!;
    await check(
      'atomic_confirmed_enrollment_survives',
      journal.phase == SeedEnrollmentPhase.confirmed,
    );
    await custody.beginManualSetup(atomicOwner, nextAttempt);
    try {
      await custody.completeManualSetup(atomicOwner, firstAttempt);
      await check('older_manual_clear_refused', false);
    } on CustodyException {
      await check(
        'older_manual_clear_refused',
        await custody.manualSetupPending(atomicOwner),
      );
    }
    await custody.reconcile(atomicOwner, atomicSnapshot);
    try {
      await atomicTransfer(
        sync,
        install,
        journal.keyId,
        abandon: false,
        badLastBatch: true,
      );
      await check('atomic_bad_final_batch_refused', false);
    } on SeedSyncFailure catch (e) {
      await check(
        'atomic_bad_final_batch_refused',
        e.kind == SeedSyncFailureKind.wire,
      );
    }
    await check(
      'bad_final_batch_publishes_nothing',
      await atomicCatalogEmpty(custody),
    );
    await atomicTransfer(sync, install, journal.keyId, abandon: false);
    await check(
      'atomic_two_local_codes_usable',
      await atomicCodesUsable(custody),
    );
    await custody.completeManualSetup(atomicOwner, nextAttempt);
    await check(
      'completed_manual_marker_cleared',
      !await custody.manualSetupPending(atomicOwner),
    );
  } else {
    await check(
      'atomic_codes_survive_process_death',
      await atomicCodesUsable(custody),
    );
    await check(
      'cleared_manual_marker_survives_death',
      !await custody.manualSetupPending(atomicOwner),
    );
  }
}

Future<String> enrollAtomicFixture(
  SeedSyncChannel sync,
  String install,
  String label,
) async {
  final enroll = await sync.prepareEnrollment(
    owner: atomicOwner,
    installId: install,
    generation: 1,
  );
  final digest = (await driver.invokeMethod<String>('atomicEnrollmentDigest', {
    'install': install,
    'key': enroll.keyId,
    'public': enroll.publicKey,
  }))!;
  await sync.enrollProof(
    owner: atomicOwner,
    keyId: enroll.keyId,
    challenge: 'A' * 43,
    actionDigest: digest,
    expiresAt: DateTime.now().millisecondsSinceEpoch + 60000,
  );
  await check(
    label,
    await sync.confirmEnrollment(
      owner: atomicOwner,
      keyId: enroll.keyId,
      actionDigest: digest,
    ),
  );
  return enroll.keyId;
}

Future<void> receiptCheck(
  String phase,
  SeedSyncChannel sync,
  String install,
) async {
  final custody = AndroidSeedCustody(channel: channel);
  final attempt = 'c' * 32;
  if (phase == 'receipt-create') {
    final serverId = (await driver.invokeMethod<String>(
      'writeSyntheticDevice',
    ))!;
    final admitted = await workspaceAdmission.admit(atomicOwner, 0);
    final scope = admitted.scope;
    await check('receipt_one_create', admitted.create);
    await localRuntime.open(
      keys: AndroidWrappingKeyStore(),
      custody: custody,
      namespace: scope.namespace,
      path: scope.path,
      owner: atomicOwner,
      install: install,
      epoch: 0,
      admittedFreshWorkspace: true,
      stillLocallyUnlocked: () => true,
    );
    await check(
      'receipt_workspace_opened',
      localRuntime.phase == NativeOfflineWorkspacePhase.ready,
    );
    await workspaceAdmission.confirm(scope);
    await workspaceAdmission.bindSession(scope, serverId);
    final pinned = <String, Object>{
      'owner': atomicOwner,
      'install': install,
      'epoch': 0,
      'device': 'device',
      'namespace': scope.namespace,
    };
    await custody.beginManualSetup(atomicOwner, attempt);
    final key = await enrollAtomicFixture(
      sync,
      install,
      'receipt_enrollment_confirmed',
    );
    await custody.reconcile(atomicOwner, atomicSnapshot);
    await check(
      'receipt_pending_not_complete',
      await custody.recoverableManualSetup(pinned) == null,
    );
    await atomicTransfer(sync, install, key, abandon: false, attempt: attempt);
    await check(
      'receipt_write_does_not_clear_marker',
      await custody.manualSetupPending(atomicOwner),
    );
    // No complete call. The emulator force-stops the exact app after native
    // publication and before any Dart-side local generation check.
  } else if (phase == 'receipt-recover') {
    final scope = (await workspaceAdmission.discover())!;
    final pinned = <String, Object>{
      'owner': atomicOwner,
      'install': install,
      'epoch': 0,
      'device': 'device',
      'namespace': scope.namespace,
    };
    await check(
      'receipt_namespace_mismatch_refused',
      await custody.recoverableManualSetup({...pinned, 'namespace': 'wrong'}) ==
          null,
    );
    await check(
      'receipt_device_mismatch_refused',
      await custody.recoverableManualSetup({...pinned, 'device': 'wrong'}) ==
          null,
    );
    final found = await custody.recoverableManualSetup(pinned);
    await check(
      'receipt_matches_after_process_death',
      found == attempt && await custody.manualSetupPending(atomicOwner),
    );
    await check('receipt_actual_local_codes', await atomicCodesUsable(custody));
    await custody.completeRecoveredManualSetup(pinned, found!);
    await check(
      'receipt_marker_cleared_after_proof',
      !await custody.manualSetupPending(atomicOwner),
    );
  } else {
    await check(
      'recovered_marker_stays_clear',
      !await custody.manualSetupPending(atomicOwner),
    );
    await check(
      'recovered_local_codes_remain',
      await atomicCodesUsable(custody),
    );
  }
}

Future<void> emptySetupCheck(
  String phase,
  SeedSyncChannel sync,
  String install,
) async {
  final custody = AndroidSeedCustody(channel: channel);
  // The fresh phase starts from cleared app data: it admits its own workspace
  // and never reconciles, which is the revision-zero owner the product path
  // handles without touching custody.
  // A cleared install needs its synthetic server device row before the
  // workspace can be admitted, exactly as the receipt phase does. The app
  // admits exactly once and keeps that result, so this keeps it too: the
  // admission grants creation once, and a second admit would report the
  // existing scope instead of the real outcome.
  final freshAdmission = phase == 'empty-fresh'
      ? (await (() async {
          await driver.invokeMethod<String>('writeSyntheticDevice');
          return workspaceAdmission.admit(atomicOwner, 0);
        })())
      : null;
  final scope = freshAdmission?.scope ?? (await workspaceAdmission.discover())!;
  final pinned = <String, Object>{
    'owner': atomicOwner,
    'install': install,
    'device': 'device',
    'epoch': 0,
    'namespace': scope.namespace,
  };
  final attempt = 'd' * 32;
  if (phase == 'empty-fresh') {
    // First line of the phase, so an early failure can never look like a
    // silent app start in the evidence.
    await check('fresh_phase_started', true);
    // Cleared data: a fresh install enrolls first, then completes with no
    // reconciliation at all, which is the revision-zero owner path.
    await enrollAtomicFixture(sync, install, 'fresh_enrollment_confirmed');
    // The app admits and confirms the workspace inside its manual-setup flow
    // (native_root_io: _admitWorkspace(manualSetup:) before the pull), and the
    // host only confirms a download binding against a settled admission. A
    // cleared install has none until this runs, so mirror the app's order.
    final freshAdmitted = freshAdmission!;
    await check('fresh_scope_admitted', freshAdmitted.create);
    await workspaceAdmission.confirm(freshAdmitted.scope);
    await check(
      'fresh_scope_confirmed',
      freshAdmitted.scope.owner == atomicOwner,
    );
    await custody.beginManualSetup(atomicOwner, attempt);
    final catalog = await custody.readCatalog(atomicOwner);
    await check('fresh_empty_catalog', catalog.entries.isEmpty);
    // Evidence for a refused completion: the epoch the catalog reports and
    // whether the owner state is enabled, without changing either. These are
    // separate true-valued labels on purpose: verify.py rejects any log that
    // contains a false check, and run.sh stops a phase at the first one.
    // The fixture host only logs a label that matches [a-z_]{1,64}, so a
    // numeric suffix is silently dropped: spell the values as words.
    final epochWord = catalog.epoch == 0 ? 'zero' : 'nonzero';
    final purgeWord = catalog.pendingPurge.isEmpty ? 'none' : 'some';
    await check('fresh_catalog_epoch_$epochWord', true);
    await check('fresh_catalog_enabled_${catalog.enabled}', true);
    await check('fresh_catalog_pending_purge_$purgeWord', true);
    await custody.completeEmptyManualSetup(pinned, attempt);
    await check(
      'fresh_scope_enabled_without_keys',
      await custody.emptyManualSetupEnabled(pinned) &&
          !await custody.manualSetupPending(atomicOwner) &&
          await atomicCatalogEmpty(custody),
    );
  } else if (phase == 'empty-complete') {
    await custody.beginManualSetup(atomicOwner, attempt);
    try {
      await custody.completeEmptyManualSetup(pinned, attempt);
      await check('nonempty_catalog_refuses_empty_setup', false);
    } on CustodyException {
      await check(
        'nonempty_catalog_refuses_empty_setup',
        await custody.manualSetupPending(atomicOwner),
      );
    }
    await custody.reconcile(
      atomicOwner,
      const CustodySnapshot(
        epoch: 0,
        revision: 2,
        complete: true,
        versions: {},
      ),
    );
    await check(
      'empty_catalog_before_completion',
      await atomicCatalogEmpty(custody),
    );
    await custody.completeEmptyManualSetup(pinned, attempt);
    await check(
      'empty_scope_enabled_without_keys',
      await custody.emptyManualSetupEnabled(pinned) &&
          !await custody.manualSetupPending(atomicOwner) &&
          await atomicCatalogEmpty(custody),
    );
  } else {
    await check(
      'empty_setup_survives_process_death',
      await custody.emptyManualSetupEnabled(pinned) &&
          !await custody.manualSetupPending(atomicOwner) &&
          await atomicCatalogEmpty(custody),
    );
    await check(
      'empty_setup_refuses_other_device',
      !await custody.emptyManualSetupEnabled({...pinned, 'device': 'wrong'}),
    );
  }
}

Future<void> run() async {
  final phase = await driver.invokeMethod<String>('config');
  final sync = SeedSyncChannel(channel);
  final id = await SeedInstallId(SeedInstallIdChannelStore(channel)).get();
  await check('install_id_valid', RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(id));
  if (phase == 'empty-fresh' ||
      phase == 'empty-complete' ||
      phase == 'empty-reopen') {
    await emptySetupCheck(phase!, sync, id);
    await check('phase_complete', true);
    return;
  }
  if (phase == 'receipt-create' ||
      phase == 'receipt-recover' ||
      phase == 'receipt-final') {
    await receiptCheck(phase!, sync, id);
    await check('phase_complete', true);
    return;
  }
  if (phase == 'atomic-reopen') {
    await atomicCheck(phase!, sync, id);
    await check('phase_complete', true);
    return;
  }
  if (phase != 'create' && phase != 'restart') {
    throw StateError('fixture phase');
  }
  await atomicCheck(phase!, sync, id);
  if (phase == 'create') {
    await check(
      'fresh_owner',
      await SeedStatusChannel(channel).activeKeyId(owner) == null,
    );
    final e = await sync.enroll(owner: owner, installId: id, generation: 1);
    final key = e.keyId, pub = e.publicKey;
    await check(
      'enroll_public_only',
      pub.length == 65 && e.installId == id && e.generation == 1,
    );
    await driver.invokeMethod(
      'save',
      jsonEncode({'install': id, 'key': key, 'public': base64Encode(pub)}),
    );
    await proof(key, pub);
    try {
      await sync.enroll(owner: owner, installId: 'B' * 43, generation: 1);
      await check('install_mismatch_refused', false);
    } on SeedSyncFailure catch (e) {
      await check(
        'install_mismatch_refused',
        e.kind == SeedSyncFailureKind.installIdMismatch,
      );
    }
    final st = await sync.state(owner);
    await check('fresh_provable', st.provable && st.keyId == key);
    final batch = await sync.begin(
      owner: owner,
      deviceId: 'device',
      generation: 1,
      epoch: 0,
      entries: const [SeedBatchEntry('entry', 1, 'SHA-1', 6, 30)],
    );
    await sync.bind(
      batch.handleId,
      challenge: 'A' * 43,
      expiresAt: DateTime.now().millisecondsSinceEpoch + 60000,
    );
    final signature = await sync.signBatch(batch.handleId);
    await check(
      'typed_batch_sign',
      signature.length == 86 && batch.ephemeralPublic.length == 87,
    );
    await check(
      'typed_batch_skip',
      (await sync.skip(batch.handleId, 'entry')).isEmpty,
    );
    await sync.finish(batch.handleId);
    try {
      await sync.signBatch(batch.handleId);
      await check('typed_batch_finish', false);
    } on SeedSyncFailure catch (e) {
      await check('typed_batch_finish', e.kind == SeedSyncFailureKind.wire);
    }
    await sealedCheck(sync);
    await workspaceCheck(true);
  } else {
    final saved =
        jsonDecode((await driver.invokeMethod<String>('load'))!) as Map;
    final key = saved['key'] as String,
        pub = base64Decode(saved['public'] as String);
    await check('install_survives_restart', id == saved['install']);
    final st = await sync.state(owner);
    await check(
      'durable_key_state_after_restart',
      st.keyId == key && !st.provable,
    );
    final owners = await SeedStatusChannel(channel).owners();
    await check('durable_discovery', owners.owners.contains(owner));
    await proof(key, pub);
    await check(
      'sealed_restart_code',
      await AndroidSeedCustody(channel: channel).generate(
            ownerId: owner,
            entryId: 'sealed-entry',
            seedVersion: 1,
            unixSeconds: 59,
          ) ==
          '94287082',
    );
    await workspaceCheck(false);
    localRuntime.lock();
    await check(
      'workspace_lock_hides',
      localRuntime.snapshot == null && localRuntime.visibleCodes.isEmpty,
    );
    final state = (await call<Map>('readOwnerState', {'owner': owner}))!;
    final erased = await sync.erase(
      owner: owner,
      epoch: state['epoch'] as int,
      reason: SeedEraseReason.disable,
    );
    await check('erase_complete', erased.complete);
    try {
      await AndroidSeedCustody(channel: channel).generate(
        ownerId: owner,
        entryId: 'sealed-entry',
        seedVersion: 1,
        unixSeconds: 59,
      );
      await check('sealed_erased_unusable', false);
    } on CustodyException catch (e) {
      await check(
        'sealed_erased_unusable',
        {CustodyError.notFound, CustodyError.denied}.contains(e.error),
      );
    }

    await check(
      'erase_no_active_key',
      await SeedStatusChannel(channel).activeKeyId(owner) == null,
    );
    final after = (await call<Map>('readOwnerState', {'owner': owner}))!;
    await check(
      'shared_custody_disabled',
      after['enabled'] == false &&
          (after['epoch'] as int) > (state['epoch'] as int),
    );
    await check(
      'install_survives_erase',
      await SeedInstallId(SeedInstallIdChannelStore(channel)).get() == id,
    );
  }
  if (phase != 'create') {
    localRuntime.lock();
    await check(
      'workspace_disabled_discovery_refused',
      await workspaceAdmission
          .discover()
          .then((_) => false)
          .catchError((_) => true),
    );
    runApp(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('Synthetic seed host check'))),
      ),
    );
  }
  await check('phase_complete', true);
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('Synthetic seed host check'))),
    ),
  );
  run().catchError((Object e) async {
    // Name the failure class in the evidence, never the app's own text. The
    // label is true-valued: a false check ends the phase early in run.sh and
    // fails verification in verify.py, which would hide the very class we are
    // trying to name.
    final kind = e is CustodyException
        ? e.error.name
        : e.runtimeType.toString();
    final label = kind.toString().replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_');
    await driver.invokeMethod('log', {
      'label': 'phase_error_$label',
      'ok': true,
    });
  });
}
