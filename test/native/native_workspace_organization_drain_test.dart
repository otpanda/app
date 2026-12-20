import 'dart:async';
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
    required void Function(int) onRollback,
    Future<WorkspaceMetadataReply> Function()? organizationRefresh,
    bool knownBinding = true,
    int? creationIdentity,
    Future<WorkspaceMetadataReply> Function(String)? bootstrap,
    bool Function() Function()? captureForegroundAuthority,
  }) async {
    final dir = Directory.systemTemp.createTempSync('drain-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    final mount = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: request,
      bootstrap: bootstrap,
      organizationRefresh: organizationRefresh,
      captureForegroundAuthority: captureForegroundAuthority,
      upload: (path, body) async => (status: 200, body: null),
    )..onOrganizationRollback = onRollback;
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
        entries: [
          ManagedEntry(
            'own',
            'Mail',
            'me',
            true,
            true,
            null,
            null,
            null,
            creationIdentity,
          ),
        ],
        codes: [],
        sources: [],
        unassigned: [],
      ),
    );
    if (knownBinding) {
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
    }
    if (knownBinding) {
      mount.observeOrganization(
        jsonEncode({
          'revision': 1,
          'tags': [
            {'id': 't1', 'label': 'Work'},
          ],
          'entries': [
            {'entryId': 'own', 'pinned': true, 'tagIds': <String>[]},
          ],
        }),
      );
    }
    return (runtime, mount);
  }

  Future<void> settle() async {
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  test(
    'a first offline pin on an admitted owned entry is not silently discarded',
    () async {
      var sends = 0;
      final (runtime, mount) = await openMount(
        request: (path, body) async {
          sends++;
          return const WorkspaceMetadataReply(503, '{}');
        },
        onRollback: (_) => fail('No rejection was confirmed'),
        knownBinding: false,
      );
      expect(
        mount.saveOrganizationOffline(
          jsonEncode({
            'revision': 0,
            'document': {
              'tags': [],
              'entries': [
                {'entryId': 'own', 'pinned': true, 'tagIds': []},
              ],
            },
          }),
        ),
        isTrue,
      );
      await settle();
      expect(sends, 0);
      final pinned =
          (jsonDecode(mount.savedOrganizationBody()!) as Map)['entries']
              as List;
      expect(pinned.single['pinned'], true);
      final queued = runtime.organizationOutbox!.pending();
      expect(queued, hasLength(1));
      expect(queued.single.entry, 'own');
      expect(queued.single.incarnation, isNull);
    },
  );

  test('a projected draft cannot overwrite a newer queued edit', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      onRollback: (_) => fail('No rejection was confirmed'),
    );
    String draft(String label, {bool pinned = true}) => jsonEncode({
      'revision': 1,
      'document': {
        'tags': [
          {'id': 't1', 'label': label},
        ],
        'entries': [
          {'entryId': 'own', 'pinned': pinned, 'tagIds': <String>[]},
        ],
      },
    });
    expect(mount.saveOrganizationOffline(draft('Queued')), isTrue);
    final stale = mount.captureOrganizationProjection()!;
    expect(mount.saveOrganizationOffline(draft('Newer queued')), isTrue);
    final outbox = runtime.organizationOutbox!;
    final before = outbox.pending().map((i) => i.toJson()).toList();
    expect(stale.enqueue!(draft('Queued', pinned: false)), isFalse);
    expect(outbox.pending().map((i) => i.toJson()), before);
    expect(mount.savedOrganizationBody(), contains('Newer queued'));
    final current = mount.captureOrganizationProjection()!;
    expect(current.enqueue!(draft('Newer queued', pinned: false)), isTrue);
    expect(outbox.pending().map((i) => i.toJson()), containsAll(before));
    expect(outbox.pending(), hasLength(3));
  });

  for (final identity in [101, 202, null]) {
    test(
      'existing offline intent needs the same creation identity, current=$identity',
      () async {
        var online = false, liveReads = 0;
        final sent = <Map<String, Object?>>[];
        final (runtime, mount) = await openMount(
          request: (path, body) async {
            sent.add(body);
            return const WorkspaceMetadataReply(503, '{}');
          },
          bootstrap: (path) async {
            if (!online) return const WorkspaceMetadataReply(503, '{}');
            liveReads++;
            return WorkspaceMetadataReply(
              200,
              jsonEncode({
                'revision': 'first',
                'complete': true,
                'entries': [
                  {
                    'entry': 'own',
                    'role': 'owner',
                    'incarnation': 'current',
                    'winners': [],
                    'createdAt': ?identity,
                  },
                ],
              }),
            );
          },
          onRollback: (_) => fail('No rejection was confirmed'),
          knownBinding: false,
          creationIdentity: 101,
        );
        expect(mount.queuePinned('own', true), true);
        await settle();
        final before = runtime.organizationOutbox!.pending().single;
        expect(before.targetCreatedAt, 101);
        expect(before.incarnation, isNull);
        expect(sent, isEmpty);
        online = true;
        mount.nudge();
        await settle();
        expect(liveReads, 1);
        final after = runtime.organizationOutbox!.pending().single;
        expect(after.stamp.operationId, before.stamp.operationId);
        if (identity == 101) {
          expect(after.incarnation, 'current');
          final edit = (sent.single['edits'] as List).single as Map;
          expect(edit['incarnation'], 'current');
          expect(edit['operation'], before.stamp.operationId);
        } else {
          expect(after.incarnation, isNull);
          expect(sent, isEmpty);
        }
      },
    );
  }

  test(
    'a foreground-revoked queue pass cannot acknowledge after refocus',
    () async {
      var generation = 0, foreground = true, calls = 0;
      final firstStarted = Completer<void>(), nextStarted = Completer<void>();
      final finishFirst = Completer<void>(), finishNext = Completer<void>();
      final (runtime, mount) = await openMount(
        captureForegroundAuthority: () {
          final stamp = generation;
          return () => foreground && generation == stamp;
        },
        request: (_, body) async {
          calls++;
          if (calls == 1) {
            firstStarted.complete();
            await finishFirst.future;
          } else {
            nextStarted.complete();
            await finishNext.future;
          }
          return WorkspaceMetadataReply(
            200,
            jsonEncode({'winners': body['edits']}),
          );
        },
        onRollback: (_) => fail('No confirmed rejection'),
      );
      final store = runtime.organizationOutbox!.database;
      expect(mount.queuePinned('own', false), isTrue);
      await firstStarted.future.timeout(const Duration(seconds: 3));
      foreground = false;
      generation++;
      mount.foregroundAway();
      foreground = true;
      mount.foregroundRestored();
      finishFirst.complete();
      await nextStarted.future.timeout(const Duration(seconds: 3));
      expect(runtime.organizationOutbox!.database, same(store));
      expect(
        runtime.organizationOutbox!.pending(),
        hasLength(1),
        reason: 'the old successful reply did not acknowledge the operation',
      );
      finishNext.complete();
      await settle();
      expect(calls, 2);
      expect(runtime.organizationOutbox!.pending(), isEmpty);
    },
  );

  for (final replyIncarnation in ['inc1', 'replacement']) {
    test('mounted drain checks the winner binding $replyIncarnation', () async {
      var rollbacks = 0;
      var calls = 0;
      final (runtime, mount) = await openMount(
        request: (path, body) async {
          calls++;
          final edit = (body['edits'] as List).single as Map;
          return WorkspaceMetadataReply(
            200,
            jsonEncode({
              'winners': [
                {...edit, 'incarnation': replyIncarnation},
              ],
            }),
          );
        },
        onRollback: (n) => rollbacks += n,
      );
      expect(mount.queuePinned('own', false), isTrue);
      mount.nudge();
      await settle();
      expect(calls, 1);
      expect(
        runtime.organizationOutbox!.pending(),
        hasLength(replyIncarnation == 'inc1' ? 0 : 1),
      );
      expect(rollbacks, 0);
    });
  }

  for (final fresh in [false, true]) {
    test(
      'a newer winner replaces the mounted projection only with a live document fresh=$fresh',
      () async {
        var reads = 0, rollbacks = 0;
        final notifications = <String>[];
        final (runtime, mount) = await openMount(
          request: (path, body) async {
            final edit = (body['edits'] as List).single as Map;
            return WorkspaceMetadataReply(
              200,
              jsonEncode({
                'winners': [
                  {
                    ...edit,
                    'value': true,
                    'operation': 'winning-remote-op',
                    'device': 'other-device',
                    'editedAt': (edit['editedAt'] as int) + 1,
                  },
                ],
              }),
            );
          },
          organizationRefresh: () async {
            reads++;
            if (!fresh) return const WorkspaceMetadataReply(503, '{}');
            return WorkspaceMetadataReply(
              200,
              jsonEncode({
                'revision': 2,
                'tags': [
                  {'id': 't1', 'label': 'Work'},
                ],
                'entries': [
                  {'entryId': 'own', 'pinned': true, 'tagIds': []},
                ],
              }),
            );
          },
          onRollback: (n) => rollbacks += n,
        );
        mount.onOrganizationReconciled = notifications.add;
        expect(mount.queuePinned('own', false), isTrue);
        final optimistic = jsonDecode(mount.savedOrganizationBody()!) as Map;
        expect(optimistic['entries'], isEmpty);
        await settle();
        expect(reads, 1);
        expect(rollbacks, 0);
        expect(notifications, hasLength(fresh ? 1 : 0));
        final current = jsonDecode(mount.savedOrganizationBody()!) as Map;
        expect(runtime.organizationOutbox!.pending(), hasLength(fresh ? 0 : 1));
        expect(current['revision'], fresh ? 2 : 1);
        if (fresh) {
          expect((current['entries'] as List).single['pinned'], isTrue);
        } else {
          expect(current['entries'], isEmpty);
        }
      },
    );
  }

  for (final error in ['tag_missing', 'tag_label_conflict']) {
    for (final state in ['missing', 'stale', 'resolved', 'irreconcilable']) {
      test('mounted drain $error with $state tag baseline', () async {
        var rollbacks = 0;
        var calls = 0, reads = 0;
        final (runtime, mount) = await openMount(
          request: (path, body) async {
            calls++;
            return WorkspaceMetadataReply(422, jsonEncode({'error': error}));
          },
          organizationRefresh: state == 'missing'
              ? null
              : () async {
                  reads++;
                  return WorkspaceMetadataReply(
                    200,
                    jsonEncode({
                      'revision': state == 'stale' ? 0 : 2,
                      'tags': [
                        if (state == 'resolved' ||
                            error == 'tag_label_conflict')
                          {'id': 't1', 'label': 'Work'},
                        if (error == 'tag_label_conflict' &&
                            state != 'resolved')
                          {'id': 't2', 'label': 'Updated'},
                      ],
                      'entries': [
                        {'entryId': 'own', 'pinned': true, 'tagIds': []},
                      ],
                    }),
                  );
                },
          onRollback: (n) => rollbacks += n,
        );
        if (error == 'tag_missing') {
          expect(mount.queueTag('own', 't1', true), isTrue);
        } else {
          expect(
            mount.saveOrganizationOffline(
              jsonEncode({
                'document': {
                  'tags': [
                    {'id': 't1', 'label': 'Updated'},
                  ],
                  'entries': [
                    {'entryId': 'own', 'pinned': true, 'tagIds': []},
                  ],
                },
              }),
            ),
            isTrue,
          );
        }
        await settle();
        expect(calls, 1);
        expect(reads, state == 'missing' ? 0 : 1);
        final dropped = state == 'irreconcilable';
        expect(
          runtime.organizationOutbox!.pending(),
          hasLength(dropped ? 0 : 1),
        );
        expect(rollbacks, dropped ? 1 : 0);
      });
    }
  }

  test(
    'verified reconnect cannot be lost behind an in-flight offline attempt',
    () async {
      final first = Completer<WorkspaceMetadataReply>();
      var calls = 0;
      final (runtime, mount) = await openMount(
        request: (path, body) async {
          if (++calls == 1) return first.future;
          return WorkspaceMetadataReply(
            200,
            jsonEncode({'winners': body['edits']}),
          );
        },
        onRollback: (_) => fail('No rejection was confirmed'),
      );
      expect(mount.queuePinned('own', false), true);
      await settle();
      expect(calls, 1);
      mount.connectionRestored();
      mount.connectionRestored();
      first.complete(const WorkspaceMetadataReply(503, '{}'));
      await settle();
      expect(calls, 2);
      expect(runtime.organizationOutbox!.pending(), isEmpty);
    },
  );

  test(
    'an edit queued during an active pass drains without reconnect',
    () async {
      final first = Completer<WorkspaceMetadataReply>();
      final requests = <Map<String, Object?>>[];
      final (runtime, mount) = await openMount(
        request: (_, body) async {
          requests.add(body);
          if (requests.length == 1) return first.future;
          return WorkspaceMetadataReply(
            200,
            jsonEncode({
              'tagWinners': [
                for (final tag in body['tagEdits'] as List)
                  {...tag as Map, 'deleted': false},
              ],
            }),
          );
        },
        onRollback: (_) => fail('No rejection was confirmed'),
      );
      expect(mount.queuePinned('own', false), isTrue);
      await settle();
      expect(requests, hasLength(1));
      final projection = mount.captureOrganizationProjection()!;
      expect(
        projection.enqueue!(
          jsonEncode({
            'revision': 1,
            'document': {
              'tags': [
                {'id': 't1', 'label': 'Renamed during replay'},
              ],
              'entries': [],
            },
          }),
        ),
        isTrue,
      );
      await settle();
      expect(
        requests,
        hasLength(1),
        reason: 'never overlap organization passes',
      );
      expect(runtime.organizationOutbox!.pending(), hasLength(2));
      first.complete(
        WorkspaceMetadataReply(
          200,
          jsonEncode({'winners': requests.first['edits']}),
        ),
      );
      await settle();
      expect(requests, hasLength(2));
      expect(
        (requests.last['tagEdits'] as List).single['value'],
        'Renamed during replay',
      );
      expect(runtime.organizationOutbox!.pending(), isEmpty);
    },
  );

  test('a typed permanent rejection rolls back with a warning', () async {
    var rollbacks = 0;
    final (runtime, mount) = await openMount(
      request: (path, body) async =>
          const WorkspaceMetadataReply(404, '{"error":"incarnation_changed"}'),
      onRollback: (n) => rollbacks += n,
    );
    expect(mount.queuePinned('own', false), isTrue);
    mount.nudge();
    await settle();
    expect(runtime.organizationOutbox!.pending(), isEmpty);
    expect(rollbacks, 1);
    // The optimistic pin is rolled back to the confirmed baseline.
    final row =
        (runtime.organizationOutbox!.projection({'own'})['entries'] as List)
                .single
            as Map;
    expect(row['pinned'], isTrue);
  });

  test('a transient failure keeps the edit queued with no rollback', () async {
    var rollbacks = 0;
    final (runtime, mount) = await openMount(
      request: (path, body) async => const WorkspaceMetadataReply(503, '{}'),
      onRollback: (n) => rollbacks += n,
    );
    expect(mount.queuePinned('own', false), isTrue);
    mount.nudge();
    await settle();
    expect(runtime.organizationOutbox!.pending(), hasLength(1));
    expect(rollbacks, 0);
    // An unpinned, untagged entry has no row in the optimistic view.
    expect(runtime.organizationOutbox!.projection({'own'})['entries'], isEmpty);
  });

  test('an unconfirmed tag create stops the pass before its membership, discarding nothing', () async {
    var rollbacks = 0;
    final bodies = <Map<String, Object?>>[];
    final (runtime, mount) = await openMount(
      request: (path, body) async {
        bodies.add(body);
        // A 200 without a winner is no confirmation: defer.
        return const WorkspaceMetadataReply(200, '{"tagWinners":[]}');
      },
      onRollback: (n) => rollbacks += n,
    );
    expect(
      mount.saveOrganizationOffline(
        jsonEncode({
          'document': {
            'tags': [
              {'id': 't1', 'label': 'Work'},
              {'id': 't9', 'label': 'Trips'},
            ],
            'entries': [
              {
                'entryId': 'own',
                'pinned': true,
                'tagIds': ['t9'],
              },
            ],
          },
        }),
      ),
      isTrue,
    );
    expect(runtime.organizationOutbox!.pending(), hasLength(2));
    mount.nudge();
    await settle();
    // The membership replay is never attempted while its create is
    // unconfirmed, and nothing is discarded.
    expect(bodies, isNotEmpty);
    expect(bodies.every((b) => b.containsKey('tagEdits')), isTrue);
    expect(runtime.organizationOutbox!.pending(), hasLength(2));
    expect(rollbacks, 0);
  });
}
