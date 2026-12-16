import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_sync_mount.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
import 'package:otpanda_client/offline_totp/workspace_bootstrap.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';
import 'package:otpanda_client/session_contract.dart';

import '../offline_totp/fake_seed_custody.dart';

void main() {
  test(
    'server winners show in the offline view, newer local edits keep',
    () async {
      final dir = Directory.systemTemp.createTempSync('winners-');
      final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
      final mount = NativeWorkspaceSyncMount(
        runtime: runtime,
        request: (path, body) async => const WorkspaceMetadataReply(503, '{}'),
      );
      try {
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
            entries: [
              const ManagedEntry('own', 'Mail', 'me', true, true),
              const ManagedEntry('shared', 'Bank', 'me', false, true),
            ],
            codes: [],
            sources: [],
            unassigned: [],
          ),
        );
        mount.observeOrganization(
          jsonEncode({
            'revision': 1,
            'tags': [
              {'id': 't1', 'label': 'Work'},
            ],
            'entries': [
              {'entryId': 'own', 'pinned': false, 'tagIds': []},
            ],
          }),
        );
        Map<String, Object?> winner(String field, Object value, int at) => {
          'owner': 'owner',
          'incarnation': 'inc1',
          'field': field,
          'value': value,
          'editedAt': at,
          'device': 'other',
          'operation': 'op${at}x${field.length}',
        };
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
                  'winners': [
                    winner('label', 'Server name', 1000),
                    winner('pinned', true, 1000),
                    winner('tag/t1', true, 1000),
                  ],
                },
              ],
            }),
            viewerId: 'owner',
          ),
        );
        // The runtime hands out a fresh store wrapper per call, so the merge
        // hook is not on this one: ask the mount to rebuild the view.
        mount.reproject();
        final own = runtime.snapshot!.entries.firstWhere((e) => e.id == 'own');
        expect(own.service, 'Server name');
        expect(
          runtime.snapshot!.entries.firstWhere((e) => e.id == 'shared').service,
          'Bank',
        );
        final row =
            (runtime.syncStore!.organization()!['entries'] as List).single
                as Map;
        expect(row['pinned'], isTrue);
        expect(row['tagIds'], ['t1']);
        expect(runtime.syncStore!.pending(), isEmpty);
        // Server organization state reaches the offline view through the
        // observed organization document: the outbox baseline follows it.
        mount.observeOrganization(
          jsonEncode({
            'revision': 2,
            'tags': [
              {'id': 't1', 'label': 'Work'},
            ],
            'entries': [
              {
                'entryId': 'own',
                'pinned': true,
                'tagIds': ['t1'],
              },
            ],
          }),
        );
        final viewRow =
            (runtime.organizationOutbox!.projection({'own'})['entries'] as List)
                    .single
                as Map;
        expect(viewRow['pinned'], isTrue);
        expect(viewRow['tagIds'], ['t1']);
        // A newer local edit still wins over the older server state.
        expect(mount.queuePinned('own', false), isTrue);
        runtime.syncStore!.mergeRemote([
          WorkspaceEdit.fromJson({
            ...winner('pinned', true, 2000),
            'entry': 'own',
          }),
        ]);
        mount.reproject();
        final after =
            (runtime.organizationOutbox!.projection({'own'})['entries'] as List)
                    .single
                as Map;
        expect(after['pinned'], isFalse);
      } finally {
        mount.dispose();
        runtime.dispose();
        dir.deleteSync(recursive: true);
      }
    },
  );
}
