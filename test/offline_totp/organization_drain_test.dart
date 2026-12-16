import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/durable_organization_outbox.dart';
import 'package:otpanda_client/offline_totp/offline_organization_intents.dart';
import 'package:otpanda_client/offline_totp/organization_drain.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';

import 'support/outbox_support.dart';

void main() {
  const empty = OfflineOrganizationDraft.empty;
  late Directory dir;
  late String path;
  var seq = 0;
  EditStamp stamp() => EditStamp(42, 'install', 'op-${++seq}');
  var bindings = <String, String>{'entry': 'inc-1'};

  setUp(() {
    dir = Directory.systemTemp.createTempSync('otpanda-organization-drain-');
    path = '${dir.path}/db';
    bindings = {'entry': 'inc-1'};
  });
  tearDown(() => dir.deleteSync(recursive: true));

  DurableOrganizationOutbox queuePin({
    String entry = 'entry',
    bool pin = true,
  }) {
    final db = openDb(path);
    final outbox = DurableOrganizationOutbox(db);
    outbox.applyDraft(
      expected: empty,
      draft: {
        'tags': <Object?>[],
        'entries': [
          {'entryId': entry, 'pinned': pin, 'tagIds': <Object?>[]},
        ],
      },
      owned: {entry},
      incarnations: bindings,
      draftIncarnations: bindings,
      stamp: stamp,
    );
    return outbox;
  }

  OrganizationDrain drainFor(
    DurableOrganizationOutbox outbox,
    void Function(Map<String, Object?> body)? onSend,
    Future<WorkspaceMetadataReply> Function(Map<String, Object?> body) reply, {
    Future<bool> Function()? refresh,
  }) => OrganizationDrain(
    outbox: outbox,
    request: (path, body) async {
      expect(path, '/v1/manage/workspace/metadata');
      onSend?.call(body);
      return reply(body);
    },
    scope: () => 'owner/install/2',
    owner: () => 'owner',
    owned: () => {'entry', 'other'},
    incarnations: () => bindings,
    refresh: refresh,
    reconcile: (operationId) async => outbox.refreshBaseline(
      revision: 1,
      document: empty,
      owned: {'entry', 'other'},
      incarnations: bindings,
      reconciledOperationId: operationId,
    ),
  );

  WorkspaceMetadataReply winners(Map<String, Object?> winner) =>
      WorkspaceMetadataReply(
        200,
        jsonEncode({
          'winners': [winner],
        }),
      );

  test(
    'a bound pin is submitted with its original stamp and acknowledged',
    () async {
      final outbox = queuePin();
      final db = outbox.database;
      try {
        final sent = <Map<String, Object?>>[];
        final drain = drainFor(outbox, sent.add, (body) async {
          final edit = (body['edits'] as List).single as Map<String, Object?>;
          return winners(edit);
        });
        final report = await drain.drain();
        expect(report.acknowledged, 1);
        expect(report.stopped, isFalse);
        expect(outbox.pending(), isEmpty);
        final edit = (sent.single['edits'] as List).single as Map;
        expect(edit['entry'], 'entry');
        expect(edit['incarnation'], 'inc-1');
        expect(edit['field'], 'pinned');
        expect(edit['value'], true);
        expect(edit['operation'], 'op-1');
      } finally {
        db.close();
      }
    },
  );

  test(
    'a newer winner from elsewhere reconciles the queued edit away',
    () async {
      final outbox = queuePin();
      final db = outbox.database;
      try {
        final drain = drainFor(outbox, null, (body) async {
          final edit = (body['edits'] as List).single as Map<String, Object?>;
          return winners({
            ...edit,
            'operation': 'elsewhere',
            'device': 'other-device',
            'editedAt': 99,
          });
        });
        final report = await drain.drain();
        expect(report.reconciled, 1);
        expect(report.rejected, isEmpty);
        expect(outbox.pending(), isEmpty);
      } finally {
        db.close();
      }
    },
  );

  test('an unbound edit holds its own entry, not independent edits', () async {
    final db = openDb(path);
    final outbox = DurableOrganizationOutbox(db);
    try {
      final intents = [
        for (final (index, target, incarnation) in [
          (1, 'ghost', null),
          (2, 'ghost', 'not-authority-for-the-original'),
          (3, 'entry', 'inc-1'),
        ])
          OfflineOrganizationIntent(
            action: OfflineOrganizationAction.pin,
            stamp: EditStamp(index, 'install', 'op-$index'),
            entry: target,
            incarnation: incarnation,
            value: true,
          ),
      ];
      db.transaction(() {
        for (final intent in intents) {
          db.put(
            'organizationIntent',
            intent.stamp.operationId,
            intent.toJson(),
          );
        }
      });
      final sent = <String>[];
      final drain = drainFor(outbox, null, (body) async {
        final edit = (body['edits'] as List).single as Map<String, Object?>;
        sent.add(edit['operation'] as String);
        return winners(edit);
      });
      final report = await drain.drain();
      expect(sent, ['op-3']);
      expect(report.deferred, 2);
      expect(report.acknowledged, 1);
      expect(report.stopped, false);
      expect(outbox.pending().map((i) => i.stamp.operationId), [
        'op-1',
        'op-2',
      ]);
    } finally {
      db.close();
    }
  });

  test('tag definitions travel as tagEdits; a tombstone answer reconciles a create', () async {
    final db = openDb(path);
    final outbox = DurableOrganizationOutbox(db);
    try {
      outbox.applyDraft(
        expected: empty,
        draft: {
          'tags': [
            {'id': 'work', 'label': 'Work'},
          ],
          'entries': <Object?>[],
        },
        owned: const {},
        incarnations: const {},
        draftIncarnations: const {},
        stamp: stamp,
      );
      final queuedOperation = outbox.pending().single.stamp.operationId;
      final sent = <Map<String, Object?>>[];
      final drain = drainFor(outbox, sent.add, (body) async {
        return WorkspaceMetadataReply(
          200,
          jsonEncode({
            'tagWinners': [
              {
                'owner': 'owner',
                'tag': 'work',
                'value': null,
                'editedAt': 90,
                'device': 'other',
                'operation': 'del-1',
                'deleted': true,
              },
            ],
          }),
        );
      });
      final report = await drain.drain();
      expect(report.reconciled, 1);
      expect(report.acknowledged, 0);
      expect(outbox.pending(), isEmpty);
      expect(sent, hasLength(1));
      expect(sent.single.keys, {'tagEdits'});
      final edit = (sent.single['tagEdits'] as List).single as Map;
      expect(edit['action'], 'createTag');
      expect(edit['operation'], queuedOperation);
    } finally {
      db.close();
    }
  });

  for (final (device, operation, isNewer) in [
    ('z-device', 'a-op', true),
    ('install', 'z-op', true),
    ('a-device', 'z-op', false),
    ('install', 'a-op', false),
  ]) {
    test(
      'tag winners at equal time compare device then operation: $device/$operation',
      () async {
        final db = openDb(path);
        final outbox = DurableOrganizationOutbox(db);
        try {
          outbox.applyDraft(
            expected: empty,
            draft: {
              'tags': [
                {'id': 'work', 'label': 'Local label'},
              ],
              'entries': [
                {'entryId': 'entry', 'pinned': true, 'tagIds': []},
              ],
            },
            owned: {'entry'},
            incarnations: bindings,
            draftIncarnations: bindings,
            stamp: stamp,
          );
          final sent = <String>[];
          final report = await drainFor(outbox, null, (body) async {
            final isTag = body.containsKey('tagEdits');
            sent.add(isTag ? 'tag' : 'entry');
            if (!isTag) {
              return winners(
                (body['edits'] as List).single as Map<String, Object?>,
              );
            }
            final edit = (body['tagEdits'] as List).single as Map;
            return WorkspaceMetadataReply(
              200,
              jsonEncode({
                'tagWinners': [
                  {
                    'owner': 'owner',
                    'tag': 'work',
                    'value': 'Remote label',
                    'editedAt': edit['editedAt'],
                    'device': device,
                    'operation': operation,
                    'deleted': false,
                  },
                ],
              }),
            );
          }).drain();
          expect(sent, isNewer ? ['tag', 'entry'] : ['tag']);
          expect(report.reconciled, isNewer ? 1 : 0);
          expect(report.acknowledged, isNewer ? 1 : 0);
          expect(outbox.pending(), hasLength(isNewer ? 0 : 2));
        } finally {
          db.close();
        }
      },
    );
  }

  test('a verified permanent rejection drops the edit and rolls back the projection', () async {
    final outbox = queuePin();
    final db = outbox.database;
    try {
      expect((outbox.projection({'entry'})['entries'] as List).single, {
        'entryId': 'entry',
        'pinned': true,
        'tagIds': <Object?>[],
      });
      // Confirmed baseline without the pin; the optimistic overlay still shows it.
      outbox.refreshBaseline(
        revision: 1,
        document: empty,
        owned: {'entry'},
        incarnations: const {'entry': 'inc-1'},
      );
      final drain = drainFor(
        outbox,
        null,
        (body) async => const WorkspaceMetadataReply(
          404,
          '{"error":"incarnation_changed"}',
        ),
      );
      final report = await drain.drain();
      expect(report.rejected.single.cause, 'incarnation_changed');
      expect(outbox.pending(), isEmpty);
      expect(outbox.projection({'entry'}), empty);
    } finally {
      db.close();
    }
  });

  test(
    'projection-dependent and transient refusals keep the queue intact',
    () async {
      var i = 0;
      for (final reply in [
        const WorkspaceMetadataReply(422, '{"error":"organization_too_large"}'),
        const WorkspaceMetadataReply(422, '{"error":"entry_limit"}'),
        const WorkspaceMetadataReply(409, '{"error":"organization_changed"}'),
        const WorkspaceMetadataReply(400, '{"error":"clock_skew"}'),
        const WorkspaceMetadataReply(503, '{}'),
        const WorkspaceMetadataReply(400, '{"error":"something_new"}'),
        const WorkspaceMetadataReply(401, '{"error":"unauthorized"}'),
      ]) {
        path = '${dir.path}/db-${++i}';
        final outbox = queuePin();
        final db = outbox.database;
        try {
          final drain = drainFor(outbox, null, (body) async => reply);
          final report = await drain.drain();
          expect(report.deferred, 1, reason: '${reply.status} ${reply.body}');
          expect(report.acknowledged, 0);
          expect(report.rejected, isEmpty);
          expect(outbox.pending(), hasLength(1));
        } finally {
          db.close();
        }
      }
    },
  );

  test('a malformed success reply confirms nothing', () async {
    final outbox = queuePin();
    final db = outbox.database;
    try {
      for (final body in ['{}', '{"winners":[]}', 'not json']) {
        final drain = drainFor(
          outbox,
          null,
          (b) async => WorkspaceMetadataReply(200, body),
        );
        final report = await drain.drain();
        expect(report.acknowledged, 0, reason: body);
      }
      expect(outbox.pending(), hasLength(1));
    } finally {
      db.close();
    }
  });

  OfflineOrganizationIntent intentRecord(
    DurableOrganizationOutbox outbox,
    OfflineOrganizationAction action, {
    String? entry,
    String? tag,
    Object? value,
  }) {
    final intent = OfflineOrganizationIntent(
      action: action,
      stamp: stamp(),
      entry: entry,
      incarnation: bindings[entry],
      tag: tag,
      value: value,
    );
    outbox.database.transaction(
      () => outbox.database.put(
        'organizationIntent',
        intent.stamp.operationId,
        intent.toJson(),
      ),
    );
    return intent;
  }

  for (final currentBinding in [
    <String, String>{},
    {'added': 'inc-added'},
  ]) {
    test(
      'unbound intent stays queued regardless of current binding $currentBinding',
      () async {
        final outbox = queuePin(entry: 'added');
        final db = outbox.database;
        try {
          bindings = currentBinding;
          var calls = 0;
          final drain = drainFor(
            outbox,
            (_) => calls++,
            (_) async => const WorkspaceMetadataReply(503, '{}'),
            refresh: () async => true,
          );
          final report = await drain.drain();
          expect(calls, 0);
          expect(report.deferred, 1);
          expect(report.rejected, isEmpty);
          expect(outbox.pending(), hasLength(1));
        } finally {
          db.close();
        }
      },
    );
  }

  test('a failed refresh discards nothing on a missing binding', () async {
    final outbox = queuePin(entry: 'ghost');
    final db = outbox.database;
    try {
      bindings = {};
      final drain = drainFor(
        outbox,
        null,
        (body) async => throw StateError('must not be sent'),
        refresh: () async => false,
      );
      final report = await drain.drain();
      expect(report.deferred, 1);
      expect(report.rejected, isEmpty);
      expect(outbox.pending(), hasLength(1));
    } finally {
      db.close();
    }
  });

  test(
    'a same-millisecond membership cannot outrun its queued create',
    () async {
      seq = 0;
      final db = openDb(path);
      final outbox = DurableOrganizationOutbox(db);
      try {
        final membership = intentRecord(
          outbox,
          OfflineOrganizationAction.membership,
          entry: 'entry',
          tag: 'work',
          value: true,
        );
        final create = intentRecord(
          outbox,
          OfflineOrganizationAction.createTag,
          tag: 'work',
          value: 'Work',
        );
        expect(
          outbox.pending().first.stamp.operationId,
          membership.stamp.operationId,
        );
        final sent = <Map<String, Object?>>[];
        await drainFor(
          outbox,
          sent.add,
          (_) async => const WorkspaceMetadataReply(503, '{}'),
        ).drain();
        expect(
          (sent.single['tagEdits'] as List).single['operation'],
          create.stamp.operationId,
        );
        expect(outbox.pending(), hasLength(2));
      } finally {
        db.close();
      }
    },
  );

  test('tag_missing defers when a fresh baseline has the prerequisite, rejects when it does not', () async {
    for (final tagAppears in [true, false]) {
      path = '${dir.path}/db-$tagAppears';
      final db = openDb(path);
      final outbox = DurableOrganizationOutbox(db);
      try {
        outbox.refreshBaseline(
          revision: 1,
          document: OfflineOrganizationDraft.empty,
          owned: {'entry'},
          incarnations: {'entry': 'inc-1'},
        );
        final intent = intentRecord(
          outbox,
          OfflineOrganizationAction.membership,
          entry: 'entry',
          tag: 'work',
          value: true,
        );
        var refreshed = false;
        final drain = drainFor(
          outbox,
          null,
          (body) async =>
              const WorkspaceMetadataReply(422, '{"error":"tag_missing"}'),
          refresh: () async {
            refreshed = true;
            if (tagAppears) {
              outbox.refreshBaseline(
                revision: 2,
                document: {
                  'tags': [
                    {'id': 'work', 'label': 'Work'},
                  ],
                  'entries': <Object?>[],
                },
                owned: {'entry'},
                incarnations: {'entry': 'inc-1'},
              );
            }
            return true;
          },
        );
        final report = await drain.drain();
        expect(refreshed, isTrue);
        if (tagAppears) {
          expect(report.deferred, 1);
          expect(report.rejected, isEmpty);
          expect(
            outbox.pending().single.stamp.operationId,
            intent.stamp.operationId,
          );
        } else {
          expect(report.rejected.single.cause, 'tag_missing');
          expect(outbox.pending(), isEmpty);
        }
      } finally {
        db.close();
      }
    }
  });

  test(
    'a delete whose tag is already gone is reconciled, never a warning',
    () async {
      final db = openDb(path);
      final outbox = DurableOrganizationOutbox(db);
      try {
        intentRecord(outbox, OfflineOrganizationAction.deleteTag, tag: 'gone');
        final drain = drainFor(
          outbox,
          null,
          (body) async =>
              const WorkspaceMetadataReply(404, '{"error":"tag_missing"}'),
        );
        final report = await drain.drain();
        expect(report.reconciled, 1);
        expect(report.rejected, isEmpty);
        expect(outbox.pending(), isEmpty);
      } finally {
        db.close();
      }
    },
  );

  test(
    'tag_label_conflict rejects only when a fresh baseline still clashes',
    () async {
      for (final stillClashes in [true, false]) {
        path = '${dir.path}/db-label-$stillClashes';
        final db = openDb(path);
        final outbox = DurableOrganizationOutbox(db);
        try {
          final intent = intentRecord(
            outbox,
            OfflineOrganizationAction.createTag,
            tag: 'work',
            value: 'Work',
          );
          final drain = drainFor(
            outbox,
            null,
            (body) async => const WorkspaceMetadataReply(
              422,
              '{"error":"tag_label_conflict"}',
            ),
            refresh: () async {
              outbox.refreshBaseline(
                revision: 1,
                document: {
                  'tags': [
                    if (stillClashes) {'id': 'other-tag', 'label': 'WORK'},
                  ],
                  'entries': <Object?>[],
                },
                owned: {'entry'},
                incarnations: {'entry': 'inc-1'},
              );
              return true;
            },
          );
          final report = await drain.drain();
          if (stillClashes) {
            expect(report.rejected.single.cause, 'tag_label_conflict');
            expect(outbox.pending(), isEmpty);
          } else {
            expect(report.deferred, 1);
            expect(report.rejected, isEmpty);
            expect(
              outbox.pending().single.stamp.operationId,
              intent.stamp.operationId,
            );
          }
        } finally {
          db.close();
        }
      }
    },
  );
}
