import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_sync_mount.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/offline_organization_intents.dart';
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
    final keys = FakeSecretStore();
    var failUnlockRead = false;
    final mount = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: (path, body) async => const WorkspaceMetadataReply(503, '{}'),
    );
    try {
      int? scopedCount() =>
          runtime.pendingChangeCountForScope('owner', 'A' * 43, 0);
      expect(scopedCount(), isNull);
      expect(mount.queueTextEdit('own', 'label', 'New'), isFalse);
      await runtime.open(
        keys: keys,
        custody: FakeSeedCustody(),
        namespace: 'workspace',
        path: '${dir.path}/db',
        owner: 'owner',
        install: 'A' * 43,
        epoch: 0,
        admittedFreshWorkspace: true,
        stillLocallyUnlocked: () {
          if (failUnlockRead) throw StateError('Unverified unlock');
          return unlocked;
        },
      );
      expect(runtime.phase, NativeOfflineWorkspacePhase.ready);
      expect(runtime.snapshot, isNull);
      expect(scopedCount(), 0);
      runtime.suspendNativeAdmission('owner', 0, true);
      expect(scopedCount(), isNull);
      expect(mount.pendingCount(), 0); // Legacy non-authoritative count.
      runtime.suspendNativeAdmission('owner', 0, false);
      expect(scopedCount(), 0);
      runtime.publishAuthenticated(
        NativeWorkspaceSnapshot(
          ownerId: 'owner',
          installId: 'A' * 43,
          epoch: 0,
          savedAtMs: 59000,
          entries: [
            const ManagedEntry('own', 'Mail', 'me', true, true),
            const ManagedEntry('shared', 'Bank', 'me', false, true),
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
      expect(scopedCount(), 0);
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
      // The outbox projection is the offline organization view: confirmed
      // baseline plus queued local edits.
      final outbox = runtime.organizationOutbox!;
      expect(outbox.projectionRevision(), 3);
      final org = outbox.projection({'own'});
      expect((org['entries'] as List).map((e) => (e as Map)['entryId']), [
        'own',
      ]);
      expect(org.containsKey('ranking'), isFalse);
      expect(mount.pendingCount(), 1);
      expect(mount.queuePinned('shared', true), isFalse);
      expect(mount.queuePinned('own', false), isTrue);
      expect(mount.pendingCount(), 2);
      expect(scopedCount(), 2);
      expect(runtime.pendingChangeCountForScope('other', 'A' * 43, 0), isNull);
      expect(runtime.pendingChangeCountForScope('owner', 'B' * 43, 0), isNull);
      expect(runtime.pendingChangeCountForScope('owner', 'A' * 43, 1), isNull);
      failUnlockRead = true;
      expect(scopedCount(), isNull);
      failUnlockRead = false;
      runtime.suspendNativeAdmission('owner', 0, true);
      expect(scopedCount(), isNull);
      runtime.suspendNativeAdmission('owner', 0, false);
      expect(scopedCount(), 2);
      final pinRow =
          (outbox.projection({'own'})['entries'] as List).single as Map;
      expect(pinRow['pinned'], isFalse);
      expect(pinRow['tagIds'], ['t1']);
      // Text edits stay in the sync journal; pins and tags queue as stamped
      // intents in the outbox.
      expect(runtime.syncStore!.pending().map((e) => e.field).toSet(), {
        'label',
      });
      expect(outbox.pending().map((i) => i.action), [
        OfflineOrganizationAction.pin,
      ]);
      expect(mount.queueTag('own', 'nope', true), isFalse);
      expect(mount.queueTag('shared', 't1', false), isFalse);
      expect(mount.queueTag('own', 't1', false), isTrue);
      // Nothing pinned and no tags left: the entry has no organization row.
      expect(outbox.projection({'own'})['entries'], isEmpty);
      expect(outbox.pending().map((i) => i.action).toSet(), {
        OfflineOrganizationAction.pin,
        OfflineOrganizationAction.membership,
      });
      unlocked = false;
      expect(scopedCount(), isNull);
      runtime.lock();
      expect(scopedCount(), isNull);
      expect(mount.queueTextEdit('own', 'label', 'Again'), isFalse);
      unlocked = true;
      await runtime.open(
        keys: keys,
        custody: FakeSeedCustody(),
        namespace: 'workspace',
        path: '${dir.path}/db',
        owner: 'owner',
        install: 'A' * 43,
        epoch: 0,
        admittedFreshWorkspace: false,
        uploadOnly: true,
        stillLocallyUnlocked: () => unlocked,
      );
      expect(runtime.phase, NativeOfflineWorkspacePhase.ready);
      expect(runtime.uploadOnly, isTrue);
      expect(mount.pendingCount(), 3); // Replay still sees the old work.
      expect(scopedCount(), isNull);
      runtime.suspendNativeAdmission('owner', 0, true);
      expect(mount.pendingCount(), 3);
      expect(scopedCount(), isNull);
    } finally {
      mount.dispose();
      runtime.dispose();
      dir.deleteSync(recursive: true);
    }
  });
}
