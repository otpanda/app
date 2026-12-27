import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_sync_mount.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
import 'package:otpanda_client/offline_totp/workspace_bootstrap.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';
import 'package:otpanda_client/session_contract.dart';

import '../offline_totp/fake_seed_custody.dart';

void main() {
  Future<(NativeOfflineWorkspaceRuntime, NativeWorkspaceSyncMount)> openMount({
    required WorkspaceMetadataRequest request,
  }) async {
    final dir = Directory.systemTemp.createTempSync('entry-delete-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    final mount = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: request,
      upload: (path, body) async => (status: 200, body: null),
    )..onOrganizationRollback = (_) {};
    addTearDown(mount.dispose);
    addTearDown(runtime.dispose);
    await runtime.open(
      keys: FakeSecretStore(),
      custody: FakeSeedCustody(),
      namespace: 'workspace',
      path: '${dir.path}/db',
      owner: 'owner',
      install: 'A' * 43,
      epoch: 0,
      admittedFreshWorkspace: true,
      stillLocallyUnlocked: () => true,
    );
    runtime.publishAuthenticated(
      NativeWorkspaceSnapshot(
        ownerId: 'owner',
        installId: 'A' * 43,
        epoch: 0,
        savedAtMs: 59000,
        entries: [ManagedEntry('own', 'Mail', 'me', true, true, null, null, null)],
        codes: [],
        sources: [],
        unassigned: [],
      ),
    );
    runtime.syncStore!.applyBootstrap(
      WorkspaceBootstrap.parse(
        jsonEncode({
          'revision': 'r1',
          'serverTime': 1,
          'complete': true,
          'tags': [],
          'entries': [
            {
              'entry': 'own',
              'role': 'owner',
              'incarnation': 'inc1',
              'winners': [],
            },
          ],
        }),
        viewerId: 'owner',
      ),
    );
    return (runtime, mount);
  }

  Future<void> settle() async {
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  // #473: a deletion made while the server is unreachable hides the entry at
  // once, is recorded against the incarnation it was queued for, and is
  // confirmed on reconnect without a second look at the entry.
  test('an offline delete hides the entry and drains on reconnect', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var confirmed = 0;
    mount.deleteRemote = (entryId) async {
      confirmed++;
      expect(entryId, 'own');
      return 200;
    };
    expect(mount.queueDelete('own'), isTrue);
    expect(runtime.snapshot!.entries, isEmpty);
    final queued = runtime.entryDeletes!.pending();
    expect(queued, hasLength(1));
    expect(queued.single.entryId, 'own');
    expect(queued.single.incarnation, 'inc1');
    await settle();
    mount.connectionRestored();
    await settle();
    expect(confirmed, 1);
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  test('a 404 also confirms, because the owner delete is not idempotent', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.deleteRemote = (_) async => 404;
    expect(mount.queueDelete('own'), isTrue);
    await settle();
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  test('a refused delete is dropped with a warning and the record cleared', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    final dropped = <String>[];
    mount.onDeleteDropped = dropped.add;
    mount.deleteRemote = (_) async => 400;
    expect(mount.queueDelete('own'), isTrue);
    await settle();
    mount.connectionRestored();
    await settle();
    expect(dropped, ['own']);
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  test('a retryable failure keeps the record for the next pass', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var status = 429;
    mount.deleteRemote = (_) async => status;
    expect(mount.queueDelete('own'), isTrue);
    await settle();
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending(), hasLength(1));

    status = 200;
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });
}
