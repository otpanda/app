import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_sync_mount.dart';
import 'package:otpanda_client/offline_totp/durable_organization_outbox.dart';
import 'package:otpanda_client/offline_totp/offline_organization_intents.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/otpauth_uri.dart';
import 'package:otpanda_client/transfer/import_review.dart';
import 'package:otpanda_client/transfer/offline_import_saver.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';
import 'package:otpanda_client/session_contract.dart';

import '../offline_totp/fake_seed_custody.dart';

const _uri =
    'otpauth://totp/Mail:me@example.com?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Mail';

NativeWorkspaceSnapshot _snap() => NativeWorkspaceSnapshot(
  ownerId: 'owner',
  installId: 'A' * 43,
  epoch: 0,
  savedAtMs: 59000,
  entries: [const ManagedEntry('own', 'Bank', 'me', true, true)],
  codes: [],
  sources: [],
  unassigned: [],
);

void main() {
  late Directory dir;
  late FakeSecretStore keys;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('add-key-');
    keys = FakeSecretStore();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<NativeOfflineWorkspaceRuntime> open(
    FakeSeedCustody custody, {
    bool fresh = true,
  }) async {
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    await runtime.open(
      keys: keys,
      custody: custody,
      namespace: 'workspace',
      path: '${dir.path}/db',
      owner: 'owner',
      install: 'A' * 43,
      epoch: 0,
      admittedFreshWorkspace: fresh,
      stillLocallyUnlocked: () => true,
    );
    return runtime;
  }

  test(
    'an offline add shows at once, works, and waits for the server',
    () async {
      final custody = FakeSeedCustody();
      final runtime = await open(custody);
      final mount = NativeWorkspaceSyncMount(
        runtime: runtime,
        request: (path, body) async => const WorkspaceMetadataReply(503, '{}'),
      );
      try {
        runtime.publishAuthenticated(_snap());
        expect(await mount.addKeysFromText('nonsense'), isNotNull);
        expect(runtime.pendingChangeCount, 0);
        expect(runtime.pendingChangeCountForScope('owner', 'A' * 43, 0), 0);
        expect(await mount.addKeysFromText(_uri), isNull);
        expect(runtime.pendingChangeCount, 1);
        expect(runtime.pendingChangeCountForScope('owner', 'A' * 43, 0), 1);
        final local = runtime.snapshot!.entries.firstWhere(
          (e) => e.id.startsWith('local-'),
        );
        expect(local.service, 'Mail');
        expect(local.account, 'me@example.com');
        expect(runtime.pendingAddIds, {local.id});
        expect(
          runtime.visibleCodes.where((c) => c.entryId == local.id),
          hasLength(1),
        );
        // A fresh server snapshot without the new key must not drop it.
        runtime.publishAuthenticated(_snap());
        expect(runtime.snapshot!.entries.any((e) => e.id == local.id), isTrue);
        expect(mount.pendingCount(), 1);
      } finally {
        mount.dispose();
        runtime.dispose();
      }
    },
  );

  test('a custody failure keeps nothing', () async {
    final custody = FakeSeedCustody();
    final runtime = await open(custody);
    try {
      runtime.publishAuthenticated(_snap());
      custody.unavailable = true;
      final mount = NativeWorkspaceSyncMount(
        runtime: runtime,
        request: (path, body) async => const WorkspaceMetadataReply(503, '{}'),
      );
      expect(await mount.addKeysFromText(_uri), isNotNull);
      mount.dispose();
      expect(runtime.pendingChangeCount, 0);
      expect(runtime.snapshot!.entries.map((e) => e.id), ['own']);
    } finally {
      runtime.dispose();
    }
  });

  test('a key saved but not yet in custody is restored on open', () async {
    final first = await open(FakeSeedCustody());
    final mount = NativeWorkspaceSyncMount(
      runtime: first,
      request: (path, body) async => const WorkspaceMetadataReply(503, '{}'),
    );
    first.publishAuthenticated(_snap());
    expect(await mount.addKeysFromText(_uri), isNull);
    final id = first.pendingAddIds.single;
    mount.dispose();
    first.dispose();
    // Simulates a crash after the pending record but before custody: the
    // custody here starts empty.
    final second = await open(FakeSeedCustody(), fresh: false);
    try {
      expect(second.pendingAddIds, {id});
      expect(second.visibleCodes.where((c) => c.entryId == id), hasLength(1));
    } finally {
      second.dispose();
    }
  });

  Future<(NativeOfflineWorkspaceRuntime, NativeWorkspaceSyncMount, String)>
  withPending(FakeSeedCustody custody) async {
    final runtime = await open(custody);
    final mount = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: (path, body) async => const WorkspaceMetadataReply(503, '{}'),
    );
    runtime.publishAuthenticated(_snap());
    expect(await mount.addKeysFromText(_uri), isNull);
    return (runtime, mount, runtime.pendingAddIds.single);
  }

  Future<Set<String>> custodyIds(FakeSeedCustody custody) async => {
    for (final e in (await custody.readCatalog('owner')).entries) e.entryId,
  };

  test('upload sends one protocol 3 batch and cleans up on success', () async {
    final custody = FakeSeedCustody();
    final (runtime, mount, id) = await withPending(custody);
    try {
      final sent = <Map<String, dynamic>>[];
      final n = await runtime.uploadPendingAdds((path, body) async {
        expect(path, '/v1/manage/totp/batch-begin');
        sent.add(body);
        return (
          status: 201,
          body: <String, dynamic>{
            'status': 'saved',
            'protocol': 3,
            'admissionId': body['admissionId'],
            'entryIds': ['server-1'],
          },
        );
      });
      expect(n, 1);
      expect(sent, hasLength(1));
      expect(sent.single['protocol'], 3);
      expect(sent.single.keys.toSet(), {
        'protocol',
        'admissionId',
        'batchNonce',
        'items',
      });
      final item = (sent.single['items'] as List).single as Map;
      expect(item['label'], 'Mail');
      expect(item['account'], 'me@example.com');
      expect(item['secret'], startsWith('otpauth://totp/'));
      expect(runtime.pendingChangeCount, 0);
      expect(runtime.snapshot!.entries.map((e) => e.id), ['own']);
      expect(await custodyIds(custody), isNot(contains(id)));
    } finally {
      mount.dispose();
      runtime.dispose();
    }
  });

  test(
    'a confirmed upload rebinds queued organization edits to the server id',
    () async {
      final custody = FakeSeedCustody();
      final (runtime, mount, id) = await withPending(custody);
      try {
        final outbox = DurableOrganizationOutbox(runtime.pendingAdds!.database);
        outbox.applyDraft(
          expected: OfflineOrganizationDraft.empty,
          draft: {
            'tags': <Object?>[],
            'entries': [
              {'entryId': id, 'pinned': true, 'tagIds': <Object?>[]},
            ],
          },
          owned: {id},
          incarnations: const {},
          draftIncarnations: const {},
          stamp: () => EditStamp(1, 'A' * 43, 'op-1'),
        );
        expect(outbox.pending().single.entry, id);
        final upload = runtime.pendingAdds!.list().single;
        expect(
          await runtime.uploadPendingAdds(
            (path, body) async => (
              status: 201,
              body: <String, dynamic>{
                'status': 'saved',
                'protocol': 3,
                'admissionId': 'wrong-admission',
                'entryIds': ['server-1'],
              },
            ),
          ),
          0,
        );
        expect(outbox.pending().single.entry, id);
        expect(runtime.pendingAddIds, {id});
        final n = await runtime.uploadPendingAdds(
          (path, body) async => (
            status: 201,
            body: <String, dynamic>{
              'status': 'saved',
              'protocol': 3,
              'admissionId': body['admissionId'],
              'entryIds': ['server-1'],
            },
          ),
        );
        expect(n, 1);
        final pending = outbox.pending();
        expect(pending.single.entry, 'server-1');
        expect(pending.single.incarnation, isNull);
        expect(pending.single.stamp.operationId, 'op-1');
        expect(pending.single.uploadReceipt, (
          admission: upload.admissionId,
          nonce: upload.batchNonce,
        ));
        expect(runtime.pendingAddIds, isEmpty);
        expect(runtime.snapshot!.entries.map((e) => e.id), ['own']);
      } finally {
        mount.dispose();
        runtime.dispose();
      }
    },
  );

  test('only the receipt-owned operation binds across reopen and complete bootstrap', () async {
    final custody = FakeSeedCustody();
    final (runtime, mount, id) = await withPending(custody);
    try {
      expect(mount.queuePinned(id, true), isTrue);
      expect(
        await runtime.uploadPendingAdds(
          (path, body) async => (
            status: 201,
            body: <String, dynamic>{
              'status': 'saved',
              'protocol': 3,
              'admissionId': body['admissionId'],
              'entryIds': ['server-1'],
            },
          ),
        ),
        1,
      );
    } finally {
      mount.dispose();
      runtime.dispose();
    }
    final reopened = await open(custody, fresh: false);
    NativeWorkspaceSyncMount? mounted;
    try {
      final outbox = reopened.organizationOutbox!;
      final proof = outbox.pending().single;
      expect(proof.uploadReceipt, isNotNull);
      expect(proof.incarnation, isNull);
      final unrelated = OfflineOrganizationIntent(
        action: OfflineOrganizationAction.pin,
        stamp: EditStamp(proof.stamp.editedAtMs + 1, 'A' * 43, 'unrelated'),
        entry: 'server-1',
        value: false,
      );
      outbox.database.transaction(
        () => outbox.database.put(
          'organizationIntent',
          'unrelated',
          unrelated.toJson(),
        ),
      );
      final sent = <Map<String, Object?>>[];
      mounted = NativeWorkspaceSyncMount(
        runtime: reopened,
        request: (path, body) async {
          sent.add(body);
          return const WorkspaceMetadataReply(503, '{}');
        },
        bootstrap: (path) async => WorkspaceMetadataReply(
          200,
          jsonEncode({
            'revision': 'r1',
            'complete': true,
            'entries': [
              {
                'entry': 'server-1',
                'role': 'owner',
                'incarnation': 'inc-recovered',
                'winners': [],
              },
            ],
          }),
        ),
      );
      for (var i = 0; i < 50 && sent.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      final edit = (sent.single['edits'] as List).single as Map;
      expect(edit['operation'], proof.stamp.operationId);
      expect(edit['incarnation'], 'inc-recovered');
      expect(outbox.pending().last.incarnation, isNull);
      expect(outbox.pending().last.stamp.operationId, 'unrelated');
    } finally {
      mounted?.dispose();
      reopened.dispose();
    }
  });

  test('an unknown outcome is retried with the same nonce and items', () async {
    final custody = FakeSeedCustody();
    final (runtime, mount, id) = await withPending(custody);
    try {
      final bodies = <String>[];
      var first = true;
      Future<({int status, Map<String, dynamic>? body})> post(
        String path,
        Map<String, dynamic> body,
      ) async {
        bodies.add(jsonEncode(body));
        if (first) {
          first = false;
          throw StateError('connection lost');
        }
        return (
          status: 201,
          body: <String, dynamic>{
            'status': 'saved',
            'protocol': 3,
            'admissionId': body['admissionId'],
            'entryIds': ['server-1'],
          },
        );
      }

      expect(await runtime.uploadPendingAdds(post), 0);
      // Still on this device, still working, and marked as sent.
      expect(runtime.pendingAddIds, {id});
      expect(runtime.pendingAdds!.list().single.sent, isTrue);
      expect(await custodyIds(custody), contains(id));
      expect(await runtime.uploadPendingAdds(post), 1);
      expect(bodies, hasLength(2));
      expect(bodies[0], bodies[1]);
      expect(runtime.pendingChangeCount, 0);
    } finally {
      mount.dispose();
      runtime.dispose();
    }
  });

  test('a refused or odd reply keeps the key and never cleans up', () async {
    final custody = FakeSeedCustody();
    final (runtime, mount, id) = await withPending(custody);
    try {
      for (final reply in <({int status, Map<String, dynamic>? body})>[
        (status: 503, body: <String, dynamic>{'error': 'down'}),
        (status: 400, body: <String, dynamic>{'error': 'invalid_request'}),
        (status: 0, body: null),
        (
          status: 201,
          body: <String, dynamic>{
            'status': 'saved',
            'entryIds': ['a', 'b'],
          },
        ),
      ]) {
        expect(await runtime.uploadPendingAdds((p, b) async => reply), 0);
        expect(runtime.pendingAddIds, {id});
        expect(await custodyIds(custody), contains(id));
      }
    } finally {
      mount.dispose();
      runtime.dispose();
    }
  });

  test(
    'a custody key left behind after the server confirmed is removed',
    () async {
      final custody = FakeSeedCustody();
      final (first, mount, id) = await withPending(custody);
      // Simulates a crash after the queue copy was removed but before the local
      // custody entry was.
      first.pendingAdds!.remove([id]);
      mount.dispose();
      first.dispose();
      expect(await custodyIds(custody), contains(id));
      final second = await open(custody, fresh: false);
      try {
        expect(await custodyIds(custody), isNot(contains(id)));
      } finally {
        second.dispose();
      }
    },
  );

  test('a bulk import is kept whole or not at all', () async {
    final custody = FakeSeedCustody();
    final runtime = await open(custody);
    try {
      runtime.publishAuthenticated(_snap());
      final saver = OfflineImportSaver(add: runtime.addKeysOffline);
      final many = [
        for (var i = 0; i < 150; i++)
          parseOtpauthUri(
            'otpauth://totp/Svc$i:me$i@example.com?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Svc$i',
          ),
      ];
      expect(saver.atomic, isTrue);
      expect(await saver.save(many), ImportSaveOutcome.saved);
      expect(runtime.pendingChangeCount, 150);
      expect(runtime.pendingAddIds, hasLength(150));
      // The batch shares one nonce, so it uploads as one batch.
      expect(
        runtime.pendingAdds!.list().map((p) => p.batchNonce).toSet(),
        hasLength(1),
      );
      final tooMany = [for (var i = 0; i < 201; i++) many[i % 150]];
      expect(await saver.save(tooMany), ImportSaveOutcome.notSaved);
      expect(await saver.save(const []), ImportSaveOutcome.notSaved);
      expect(runtime.pendingChangeCount, 150);
      custody.unavailable = true;
      expect(
        await saver.save(many.take(2).toList()),
        ImportSaveOutcome.notSaved,
      );
      expect(runtime.pendingChangeCount, 150);
    } finally {
      runtime.dispose();
    }
  });
}
