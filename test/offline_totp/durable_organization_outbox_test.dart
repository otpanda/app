import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/durable_organization_outbox.dart';
import 'package:otpanda_client/offline_totp/offline_organization_intents.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';

import 'support/outbox_support.dart';

void main() {
  const owned = {'entry', 'other'};
  const empty = OfflineOrganizationDraft.empty;
  final first = <String, Object?>{
    'tags': [
      {'id': 'work', 'label': 'Work'},
    ],
    'entries': [
      {
        'entryId': 'entry',
        'pinned': true,
        'tagIds': ['work'],
      },
    ],
  };
  late Directory dir;
  late String path;
  var seq = 0;
  EditStamp stamp() => EditStamp(42, 'install', 'op-${++seq}');
  setUp(() {
    dir = Directory.systemTemp.createTempSync('otpanda-offline-organization-');
    path = '${dir.path}/db';
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('dropAllInTransaction clears the queue and restores the baseline', () {
    final db = openDb(path);
    final outbox = DurableOrganizationOutbox(db);
    try {
      final planned = outbox.applyDraft(
        expected: empty,
        draft: first,
        owned: owned,
        incarnations: {},
        draftIncarnations: {},
        stamp: stamp,
      );
      expect(planned, isNotEmpty);
      expect(outbox.projection(owned), first);
      db.transaction(() {
        outbox.dropAllInTransaction(owned: owned, incarnations: {});
      });
      expect(outbox.pending(), isEmpty);
      expect(db.organizationIntentCount(), 0);
      expect(outbox.projection(owned), empty);
    } finally {
      db.close();
    }
    final reopened = openDb(path, create: false);
    try {
      final restored = DurableOrganizationOutbox(reopened);
      expect(restored.pending(), isEmpty);
      expect(restored.projection(owned), empty);
    } finally {
      reopened.close();
    }
  });

  test(
    'empty cache renders empty and persists a tag plus two edits across reopen',
    () {
      final db = openDb(path);
      final outbox = DurableOrganizationOutbox(db);
      try {
        expect(outbox.projection(owned), empty);
        final planned = outbox.applyDraft(
          expected: empty,
          draft: first,
          owned: owned,
          incarnations: {},
          draftIncarnations: {},
          stamp: stamp,
        );
        expect(planned.map((e) => e.action), [
          OfflineOrganizationAction.createTag,
          OfflineOrganizationAction.pin,
          OfflineOrganizationAction.membership,
        ]);
        expect(outbox.projection(owned), first);
        expect(
          outbox.pending().map((e) => e.toJson()),
          planned.map((e) => e.toJson()),
        );
      } finally {
        db.close();
      }
      final reopened = openDb(path, create: false);
      try {
        final restored = DurableOrganizationOutbox(reopened);
        expect(restored.projection(owned), first);
        expect(restored.pending(), hasLength(3));
        expect(
          restored.pending().every(
            (e) => e.stamp.editedAtMs == 42 && e.incarnation == null,
          ),
          isTrue,
        );
      } finally {
        reopened.close();
      }
    },
  );

  test('no optimistic state escapes a failed durable commit', () {
    final db = openDb(path);
    try {
      final outbox = DurableOrganizationOutbox(db);
      expect(
        () => outbox.applyDraft(
          expected: empty,
          draft: first,
          owned: owned,
          incarnations: {},
          draftIncarnations: {},
          stamp: stamp,
          beforeCommit: () => throw StateError('fault'),
        ),
        throwsStateError,
      );
      expect(outbox.pending(), isEmpty);
      expect(outbox.projection(owned), empty);
    } finally {
      db.close();
    }
  });

  test('stale concurrent draft cannot erase local work; missing rows are not clearing edits', () {
    final db = openDb(path);
    try {
      final outbox = DurableOrganizationOutbox(db);
      outbox.applyDraft(
        expected: empty,
        draft: first,
        owned: owned,
        incarnations: {},
        draftIncarnations: {},
        stamp: stamp,
      );
      const partial = <String, Object?>{
        'tags': [
          {'id': 'work', 'label': 'Work'},
        ],
        'entries': [
          {'entryId': 'other', 'pinned': true, 'tagIds': <String>[]},
        ],
      };
      expect(
        () => outbox.applyDraft(
          expected: empty,
          draft: partial,
          owned: owned,
          incarnations: {},
          draftIncarnations: {},
          stamp: stamp,
        ),
        throwsStateError,
      );
      final one = outbox.applyDraft(
        expected: first,
        draft: partial,
        owned: owned,
        incarnations: {'other': 'known'},
        draftIncarnations: {'other': 'known'},
        stamp: stamp,
      );
      expect(one.single.incarnation, 'known');
      expect((outbox.projection(owned)['entries'] as List).length, 2);
      expect(outbox.pending(), hasLength(4));
    } finally {
      db.close();
    }
  });
  test(
    'a refresh preserves pending local fields and updates untouched fields',
    () {
      final db = openDb(path);
      try {
        final outbox = DurableOrganizationOutbox(db);
        final posted = outbox.applyDraft(
          expected: empty,
          draft: first,
          owned: owned,
          incarnations: {'entry': 'same'},
          draftIncarnations: {'entry': 'same'},
          stamp: stamp,
        );
        outbox.refreshBaseline(
          revision: 3,
          owned: owned,
          incarnations: {'entry': 'same'},
          document: {
            'tags': [
              {'id': 'remote', 'label': 'Remote'},
            ],
            'entries': [
              {
                'entryId': 'other',
                'pinned': true,
                'tagIds': ['remote'],
              },
            ],
          },
        );
        expect(outbox.projection(owned), {
          'tags': [
            {'id': 'remote', 'label': 'Remote'},
            {'id': 'work', 'label': 'Work'},
          ],
          'entries': [
            {
              'entryId': 'entry',
              'pinned': true,
              'tagIds': ['work'],
            },
            {
              'entryId': 'other',
              'pinned': true,
              'tagIds': ['remote'],
            },
          ],
        });
        expect(
          outbox.pending().map((e) => e.toJson()),
          posted.map((e) => e.toJson()),
        );
        outbox.refreshBaseline(
          revision: 4,
          owned: owned,
          incarnations: {'entry': 'replacement'},
          document: empty,
        );
        expect(outbox.projection(owned)['entries'], isEmpty);
        expect(outbox.pending(), hasLength(3)); // Refresh must not acknowledge.
        expect(
          () => outbox.applyDraft(
            expected: outbox.projection(owned),
            draft: first,
            owned: owned,
            incarnations: {'entry': 'replacement'},
            draftIncarnations: {'entry': 'same'},
            stamp: stamp,
          ),
          throwsStateError,
        );
      } finally {
        db.close();
      }
    },
  );

  test(
    'two legal partial drafts cannot commit an oversized merged projection',
    () {
      const bagSize = 100;
      final tags = [
        for (var i = 0; i < bagSize; i++)
          {'id': '${'a' * 96}-$i', 'label': 'Tag $i'},
      ];
      final ids = tags.map((t) => t['id']!).toList();
      final everyone = {for (var i = 0; i < 20; i++) 'owned-$i'};
      Map<String, Object?> half(int offset) => {
        'tags': tags,
        'entries': [
          for (var i = offset; i < offset + 10; i++)
            {'entryId': 'owned-$i', 'pinned': false, 'tagIds': ids},
        ],
      };
      final db = openDb(path);
      final outbox = DurableOrganizationOutbox(db);
      try {
        outbox.applyDraft(
          expected: empty,
          draft: half(0),
          owned: everyone,
          incarnations: {},
          draftIncarnations: {},
          stamp: stamp,
        );
        expect(outbox.pending(), hasLength(1100));
        expect(
          () => outbox.applyDraft(
            expected: half(0),
            draft: half(10),
            owned: everyone,
            incarnations: {},
            draftIncarnations: {},
            stamp: stamp,
          ),
          throwsFormatException,
        );
        expect(outbox.pending(), hasLength(1100));
      } finally {
        db.close();
      }
      final reopened = openDb(path, create: false);
      try {
        final again = DurableOrganizationOutbox(reopened);
        expect(again.pending(), hasLength(1100));
        expect((again.projection(everyone)['entries'] as List).length, 10);
      } finally {
        reopened.close();
      }
    },
  );

  test(
    'a legal dense draft pages more than 10,000 queue rows after reopen',
    () {
      final tags = [
        for (var i = 0; i < 100; i++) {'id': 't$i', 'label': 'Tag $i'},
      ];
      final everyone = {for (var i = 0; i < 101; i++) 'e$i'};
      final draft = <String, Object?>{
        'tags': tags,
        'entries': [
          for (final id in everyone)
            {
              'entryId': id,
              'pinned': false,
              'tagIds': tags.map((t) => t['id']!).toList(),
            },
        ],
      };
      final db = openDb(path);
      try {
        final outbox = DurableOrganizationOutbox(db);
        expect(
          outbox.applyDraft(
            expected: empty,
            draft: draft,
            owned: everyone,
            incarnations: {},
            draftIncarnations: {},
            stamp: stamp,
          ),
          hasLength(10200),
        );
      } finally {
        db.close();
      }
      final reopened = openDb(path, create: false);
      try {
        final outbox = DurableOrganizationOutbox(reopened);
        expect(
          outbox.pending().map((e) => e.stamp.operationId).toSet(),
          hasLength(10200),
        );
        expect((outbox.projection(everyone)['entries'] as List).length, 101);
      } finally {
        reopened.close();
      }
    },
  );
  test('unbound intent stays queued but does not paint an unverified authenticated binding', () {
    final db = openDb(path);
    try {
      final outbox = DurableOrganizationOutbox(db);
      final intents = outbox.applyDraft(
        expected: empty,
        draft: first,
        owned: owned,
        incarnations: {},
        draftIncarnations: {},
        stamp: stamp,
      );
      expect(outbox.projection(owned), first);
      outbox.refreshBaseline(
        revision: 1,
        owned: owned,
        incarnations: {'entry': 'unverified'},
        document: empty,
      );
      expect(outbox.projection(owned)['entries'], isEmpty);
      expect(
        outbox.pending().map((e) => e.toJson()),
        intents.map((e) => e.toJson()),
      );
      expect(
        () => outbox.refreshBaseline(
          revision: 1,
          owned: owned,
          incarnations: {'entry': 'unverified'},
          verifiedUnboundBindings: {
            intents.last.stamp.operationId: 'different',
          },
          document: empty,
        ),
        throwsFormatException,
      );
      outbox.refreshBaseline(
        revision: 1,
        owned: owned,
        incarnations: {'entry': 'unverified'},
        verifiedUnboundBindings: {
          for (final intent in intents.where((e) => e.entry != null))
            intent.stamp.operationId: 'unverified',
        },
        document: empty,
      );
      expect(outbox.projection(owned), first);
      expect(
        outbox.pending().map((e) => e.toJson()),
        intents.map((e) => e.toJson()),
      );
    } finally {
      db.close();
    }
  });
  test('rebindEntries moves queued intents to server IDs without proof or acknowledgement', () {
    final db = openDb(path);
    final outbox = DurableOrganizationOutbox(db);
    try {
      final planned = outbox.applyDraft(
        expected: empty,
        draft: first,
        owned: owned,
        incarnations: const {},
        draftIncarnations: const {},
        stamp: stamp,
      );
      db.transaction(
        () => outbox.rebindEntries(const {'entry': 'server-entry'}),
      );
      final pending = outbox.pending();
      expect(
        pending.map((e) => e.stamp.operationId),
        planned.map((e) => e.stamp.operationId),
      );
      for (final intent in pending) {
        if (intent.action == OfflineOrganizationAction.createTag) {
          expect(intent.entry, isNull);
        } else {
          expect(intent.entry, 'server-entry');
          expect(intent.incarnation, isNull);
        }
      }
    } finally {
      db.close();
    }
    final reopened = openDb(path, create: false);
    try {
      final restored = DurableOrganizationOutbox(reopened).pending();
      expect(
        restored.where((i) => i.entry != null).map((i) => i.entry).toSet(),
        {'server-entry'},
      );
    } finally {
      reopened.close();
    }
  });

  test('rebindEntries refuses conflicts and proof-carrying intents, queue untouched', () {
    final db = openDb(path);
    final outbox = DurableOrganizationOutbox(db);
    try {
      outbox.applyDraft(
        expected: empty,
        draft: first,
        owned: owned,
        incarnations: const {'entry': 'inc-1'},
        draftIncarnations: const {'entry': 'inc-1'},
        stamp: stamp,
      );
      // A mapping collapsing two local IDs onto one server ID is not lineage.
      expect(
        () => db.transaction(
          () => outbox.rebindEntries(const {'entry': 'same', 'other': 'same'}),
        ),
        throwsArgumentError,
      );
      // A queued intent that already carries a binding must never be rebound.
      expect(
        () => db.transaction(
          () => outbox.rebindEntries(const {'entry': 'server-entry'}),
        ),
        throwsFormatException,
      );
      db.transaction(() => outbox.rebindEntries(const {}));
      final pending = outbox.pending();
      expect(
        pending.where((i) => i.entry != null).map((i) => i.entry).toSet(),
        {'entry'},
      );
      expect(
        pending.where((i) => i.entry != null).map((i) => i.incarnation).toSet(),
        {'inc-1'},
      );
    } finally {
      db.close();
    }
  });

  // Ref #569: an offline tag create, its assignment and a later rename are three
  // separate queued operations, and all of them plus the newest local name
  // survive a reopen before anything reconnects.
  test('a rename queued after an offline tag create survives a reopen', () {
    final renamed = <String, Object?>{
      'tags': [
        {'id': 'work', 'label': 'Job'},
      ],
      'entries': [
        {
          'entryId': 'entry',
          'pinned': true,
          'tagIds': ['work'],
        },
      ],
    };
    final db = openDb(path);
    late List<Map<String, Object?>> queued;
    try {
      final outbox = DurableOrganizationOutbox(db);
      outbox.applyDraft(
        expected: empty,
        draft: first,
        owned: owned,
        incarnations: {},
        draftIncarnations: {},
        stamp: stamp,
      );
      final planned = outbox.applyDraft(
        expected: outbox.projection(owned),
        draft: renamed,
        owned: owned,
        incarnations: {},
        draftIncarnations: {},
        stamp: stamp,
      );
      expect(planned.map((e) => e.action), [
        OfflineOrganizationAction.renameTag,
      ]);
      expect(outbox.projection(owned), renamed);
      queued = outbox.pending().map((e) => e.toJson()).toList();
      expect(queued, hasLength(4));
    } finally {
      db.close();
    }
    final reopened = openDb(path, create: false);
    try {
      final restored = DurableOrganizationOutbox(reopened);
      expect(restored.pending().map((e) => e.toJson()), queued);
      expect(restored.projection(owned), renamed);
    } finally {
      reopened.close();
    }
  });
}
