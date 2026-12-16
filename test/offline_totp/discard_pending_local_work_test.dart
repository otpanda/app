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

import 'fake_seed_custody.dart';

// The OFF queue choice "Discard": every offline change that never reached the
// server is forgotten in one transaction; confirmed state survives.
void main() {
  test('discard forgets queued edits and keys, keeps server state', () async {
    final dir = Directory.systemTemp.createTempSync('discard-pending-');
    addTearDown(() => dir.deleteSync(recursive: true));
    var unlocked = true;
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    final mount = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    addTearDown(() {
      mount.dispose();
      runtime.dispose();
    });
    await runtime.open(
      keys: FakeSecretStore(),
      custody: FakeSeedCustody(),
      namespace: 'workspace',
      path: '${dir.path}/db',
      owner: 'owner',
      install: 'A' * 43,
      epoch: 0,
      admittedFreshWorkspace: true,
      stillLocallyUnlocked: () => unlocked,
    );
    runtime.publishAuthenticated(
      NativeWorkspaceSnapshot(
        ownerId: 'owner',
        installId: 'A' * 43,
        epoch: 0,
        savedAtMs: 59000,
        entries: [const ManagedEntry('owned', 'Mail', 'fixture', true, true)],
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
              'entry': 'owned',
              'role': 'owner',
              'incarnation': 'inc1',
              'winners': [],
            },
          ],
        }),
        viewerId: 'owner',
      ),
    );
    expect(mount.queueTextEdit('owned', 'label', 'Work mail'), isTrue);
    expect(
      await mount.addKeysFromText(
        'otpauth://totp/Fixture:synthetic@example.test?'
        'secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Fixture',
      ),
      isNull,
    );
    expect(runtime.pendingChangeCount, 2);

    unlocked = false;
    expect(await runtime.discardPendingLocalWork('owner'), isFalse);
    unlocked = true;
    expect(runtime.pendingChangeCount, 2, reason: 'nothing drops while locked');

    expect(await runtime.discardPendingLocalWork('other'), isFalse);
    expect(runtime.pendingChangeCount, 2, reason: 'the owner must match');

    expect(await runtime.discardPendingLocalWork('owner'), isTrue);
    expect(runtime.pendingChangeCount, 0);
    expect(runtime.syncStore!.pending(), isEmpty);
    expect(runtime.pendingAddIds, isEmpty);
    expect(runtime.organizationOutbox!.database.organizationIntentCount(), 0);
    expect(
      runtime.snapshot?.entries.single.id,
      'owned',
      reason: 'the server-confirmed entry stays; the queued local key is gone',
    );
    // The next authenticated read replaces the projection atomically, which
    // also drops the optimistic label the discarded edit left behind.
    runtime.publishAuthenticated(
      NativeWorkspaceSnapshot(
        ownerId: 'owner',
        installId: 'A' * 43,
        epoch: 0,
        savedAtMs: 60000,
        entries: [const ManagedEntry('owned', 'Mail', 'fixture', true, true)],
        codes: [],
        sources: [],
        unassigned: [],
      ),
    );
    expect(runtime.snapshot?.entries.single.service, 'Mail');
    expect(runtime.pendingChangeCount, 0);
    expect(
      await runtime.discardPendingLocalWork('owner'),
      isTrue,
      reason: 'idempotent once empty',
    );
  });
}
