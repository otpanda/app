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
  test('queues only owned entries that have a known incarnation', () async {
    final dir = Directory.systemTemp.createTempSync('queue-edit-');
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    var unlocked = true;
    final mount = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: (path, body) async => const WorkspaceMetadataReply(503, '{}'),
    );
    try {
      expect(mount.queueTextEdit('own', 'label', 'New'), isFalse);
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
      expect(runtime.phase, NativeOfflineWorkspacePhase.ready);
      runtime.publishAuthenticated(
        NativeWorkspaceSnapshot(
          ownerId: 'owner',
          installId: 'A' * 43,
          epoch: 0,
          savedAtMs: 59000,
          entries: [
            const ManagedEntry('own', 'Mail', 'me', true, true),
            const ManagedEntry('shared', 'Bank', 'me', true, true),
          ],
          codes: [],
          sources: [],
          unassigned: [],
        ),
      );
      // Only the owned entry has an incarnation: the bootstrap drops shared.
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
              {
                'entry': 'shared',
                'role': 'reader',
                'incarnation': 'inc2',
                'winners': [],
              },
            ],
          }),
          viewerId: 'owner',
        ),
      );
      expect(mount.queueTextEdit('shared', 'label', 'X'), isFalse);
      expect(mount.queueTextEdit('missing', 'label', 'X'), isFalse);
      expect(mount.queueTextEdit('own', 'pinned', 'X'), isFalse);
      expect(mount.queueTextEdit('own', 'label', 'Work mail'), isTrue);
      final shown = runtime.snapshot!.entries.firstWhere((e) => e.id == 'own');
      expect(shown.service, 'Work mail');
      expect(
        runtime.snapshot!.entries.firstWhere((e) => e.id == 'shared').service,
        'Bank',
      );
      final pending = runtime.syncStore!.pending();
      expect(pending, hasLength(1));
      expect(pending.single.entryId, 'own');
      expect(pending.single.field, 'label');
      expect(pending.single.incarnation, 'inc1');
      mount.observeOrganization(
        jsonEncode({
          'revision': 3,
          'tags': [
            {'id': 't1', 'label': 'Work'},
          ],
          'entries': [
            {
              'entryId': 'own',
              'pinned': true,
              'tagIds': ['t1'],
            },
            {'entryId': 'gone', 'pinned': true, 'tagIds': []},
          ],
          'ranking': [
            {'entryId': 'own', 'score': 1},
          ],
        }),
      );
      final org = runtime.syncStore!.organization()!;
      expect(org['revision'], 3);
      expect((org['entries'] as List).map((e) => (e as Map)['entryId']), [
        'own',
      ]);
      expect(org.containsKey('ranking'), isFalse);
      expect(mount.pendingCount(), 1);
      expect(mount.queuePinned('shared', true), isFalse);
      expect(mount.queuePinned('own', false), isTrue);
      final afterPin = runtime.syncStore!.organization()!;
      final pinRow = (afterPin['entries'] as List).single as Map;
      expect(pinRow['pinned'], isFalse);
      expect(pinRow['tagIds'], ['t1']);
      final fields = runtime.syncStore!.pending().map((e) => e.field).toSet();
      expect(fields, {'label', 'pinned'});
      expect(mount.queueTag('own', 'nope', true), isFalse);
      expect(mount.queueTag('shared', 't1', false), isFalse);
      expect(mount.queueTag('own', 't1', false), isTrue);
      final afterTag = runtime.syncStore!.organization()!;
      final tagRow = (afterTag['entries'] as List).single as Map;
      expect(tagRow['tagIds'], isEmpty);
      expect(tagRow['pinned'], isFalse);
      expect(runtime.syncStore!.pending().map((e) => e.field).toSet(), {
        'label',
        'pinned',
        'tag/t1',
      });
      unlocked = false;
      runtime.lock();
      expect(mount.queueTextEdit('own', 'label', 'Again'), isFalse);
    } finally {
      mount.dispose();
      runtime.dispose();
      dir.deleteSync(recursive: true);
    }
  });
}
