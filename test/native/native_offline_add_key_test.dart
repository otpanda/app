import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_sync_mount.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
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
        expect(await mount.addKeysFromText(_uri), isNull);
        expect(runtime.pendingChangeCount, 1);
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
}
