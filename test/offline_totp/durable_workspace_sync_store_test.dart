// Leave room for bounded compiler/child diagnostics and cleanup to finish.
@Timeout(Duration(seconds: 50))
library;

import 'dart:convert';
import 'dart:io';

import 'package:otpanda_client/offline_totp/encrypted_workspace_database.dart';
import 'package:otpanda_client/offline_totp/workspace_bootstrap.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';
import 'package:otpanda_client/offline_totp/workspace_sync_pump.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/workspace_sync_pause.dart';

import 'support/outbox_process.dart';
import 'support/outbox_support.dart';

final class _Transport implements WorkspaceSyncTransport {
  _Transport(this.respond);
  final List<WorkspaceEdit> Function(WorkspaceEdit) respond;
  final submitted = <WorkspaceEdit>[];
  @override
  Future<List<WorkspaceEdit>> submit(String scope, WorkspaceEdit e) async {
    submitted.add(e);
    return respond(e);
  }
}

void main() {
  late Directory dir;
  late String path;
  var safeToDelete = true;
  String? crashPhase;
  setUp(() {
    safeToDelete = true;
    crashPhase = null;
    dir = Directory.systemTemp.createTempSync('otpanda-outbox-');
    path = '${dir.path}${Platform.pathSeparator}db';
  });
  tearDown(() {
    if (!safeToDelete) {
      fail('Outbox child not reaped; retained fixture at ${dir.path}');
    }
    dir.deleteSync(recursive: true);
    expect(dir.existsSync(), isFalse);
    if (crashPhase case final phase?) {
      stdout.writeln('$phase fixture cleanup OK');
    }
  });

  /// Seeds one pending label edit (stamp 10) and closes the database.
  void seed() {
    final db = openDb(path);
    try {
      store(db).applyLocal(snapshot(), [edit('label', 'OLD', 10)]);
    } finally {
      db.close();
    }
  }

  test(
    'pending edit survives restart with its original stamp and retries',
    () async {
      seed();
      final db = openDb(path, create: false);
      final s = store(db);
      expect(s.pending().single.stamp.editedAtMs, 10);
      var fail = true;
      final t = _Transport((e) => fail ? throw StateError('offline') : [e]);
      final pump = WorkspaceSyncPump(s, t, admitted: (_) => true);
      await pump.nudge();
      expect(
        s.pending().single.stamp.editedAtMs,
        10,
        reason: 'failure keeps intent',
      );
      fail = false;
      await pump.nudge();
      expect(s.pending(), isEmpty);
      expect(t.submitted.map((e) => e.stamp.editedAtMs), [10, 10]);
      db.close();
    },
  );

  test(
    'a newer local edit during upload is not erased by the old ACK',
    () async {
      seed();
      final db = openDb(path, create: false);
      final s = store(db);
      var first = true;
      final t = _Transport((e) {
        if (first) {
          first = false;
          s.applyLocal(snapshot(label: 'NEWER'), [
            edit('label', 'NEWER', 30, op: 'op3'),
          ]);
        }
        return [e];
      });
      await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
      // Old ACK did not erase NEWER: it was uploaded next, then acknowledged.
      expect(t.submitted.map((e) => e.value), ['OLD', 'NEWER']);
      expect(s.pending(), isEmpty);
      db.close();
    },
  );

  test(
    'later stamp wins silently per field, other fields unaffected',
    () async {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [
        edit('label', 'MINE', 10, op: 'a'),
        edit('pinned', true, 10, op: 'b'),
      ]);
      final t = _Transport(
        (e) => e.field == 'label'
            ? [edit('label', 'THEIRS', 50, device: 'dev2', op: 'z')]
            : [e],
      );
      await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
      expect(s.pending(), isEmpty);
      // The remote winner is the stored latest value for label.
      final j = DurableAccess.journal(db);
      expect(j.value('e1', 'i1', 'label'), 'THEIRS');
      expect(j.value('e1', 'i1', 'pinned'), true);
      db.close();
    },
  );

  test('older remote edit does not remove a newer pending local edit', () {
    final db = openDb(path);
    final s = store(db);
    s.applyLocal(snapshot(), [edit('label', 'MINE', 40, op: 'a')]);
    s.mergeRemote([edit('label', 'OLDER', 5, device: 'dev2', op: 'q')]);
    expect(s.pending().single.value, 'MINE');
    db.close();
  });

  test('deleted field is refused locally and remotely, nothing written', () {
    final db = openDb(path);
    final s = store(db);
    expect(
      () => s.applyLocal(snapshot(), [edit('deleted', true, 10)]),
      throwsFormatException,
    );
    expect(
      () => s.mergeRemote([edit('deleted', true, 10, device: 'dev2')]),
      throwsFormatException,
    );
    expect(s.pending(), isEmpty);
    expect(DurableAccess.journal(db).deleted('e1', 'i1'), false);
    db.close();
  });

  test('winner that does not confirm our edit leaves it pending', () async {
    seed();
    final db = openDb(path, create: false);
    final s = store(db);
    final t = _Transport((e) => [edit('pinned', true, 99, op: 'x')]);
    await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
    expect(s.pending().single.stamp.editedAtMs, 10);
    db.close();
  });

  test('foreign-owner winner fails the whole confirm atomically', () async {
    seed();
    final db = openDb(path, create: false);
    final s = store(db);
    final foreign = WorkspaceEdit(
      ownerId: 'other',
      entryId: 'e1',
      incarnation: 'i1',
      field: 'label',
      value: 'X',
      stamp: EditStamp(10, 'dev1', 'op1'),
    );
    final t = _Transport((e) => [e, foreign]);
    await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
    expect(s.pending().single.value, 'OLD', reason: 'no partial merge or ack');
    db.close();
  });

  test(
    'closed or locked store never throws out of nudge and keeps intent',
    () async {
      seed();
      final db = openDb(path, create: false);
      final s = store(db);
      db.close();
      final t = _Transport((e) => [e]);
      await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
      expect(t.submitted, isEmpty);
      final again = openDb(path, create: false);
      expect(store(again).pending().single.stamp.editedAtMs, 10);
      again.close();
    },
  );

  test(
    'scope fences: other epoch or owner cannot open or drain this outbox',
    () {
      seed();
      expect(
        () => openDb(path, create: false, epoch: 3),
        throwsA(isA<WorkspaceDatabaseException>()),
      );
      expect(
        () => openDb(path, create: false, owner: 'other'),
        throwsA(isA<WorkspaceDatabaseException>()),
      );
      final db = openDb(path, create: false);
      expect(store(db).scope, contains('"owner"'));
      db.close();
    },
  );

  test('dart executable selection is deliberate and fails loudly', () {
    final bundled = [
      '/f',
      'bin',
      'cache',
      'dart-sdk',
      'bin',
      Platform.isWindows ? 'dart.exe' : 'dart',
    ].join(Platform.pathSeparator);
    expect(
      resolveDartExecutable(
        env: {'OTPANDA_DART': '/x/dart', 'FLUTTER_ROOT': '/f'},
        probe: (c) => c == bundled,
      ),
      bundled,
    );
    expect(
      resolveDartExecutable(
        env: {'OTPANDA_DART': '/x/dart'},
        probe: (c) => c == '/x/dart',
      ),
      '/x/dart',
    );
    expect(
      () => resolveDartExecutable(env: {}, probe: (_) => false),
      throwsStateError,
    );
    // Real probe: whichever executable is chosen really is a Dart SDK.
    expect(resolveDartExecutable(), isNotEmpty);
  });

  group('process death (witnessed abrupt termination)', () {
    late String executable;
    var canDeleteBundle = false;
    setUpAll(() async {
      final buildDir = Directory.systemTemp.createTempSync(
        'otpanda-outbox-cli-',
      );
      addTearDown(() {
        if (!canDeleteBundle) {
          stdout.writeln('Retaining outbox CLI directory at ${buildDir.path}');
          return;
        }
        buildDir.deleteSync(recursive: true);
        expect(buildDir.existsSync(), isFalse);
        stdout.writeln('Outbox CLI bundle cleanup OK');
      });
      executable = await buildOutboxChild(buildDir.path);
      // Failed builds cannot prove their tool descendants have released it.
      canDeleteBundle = true;
    });

    Future<void> killAt(String phase) {
      crashPhase = phase;
      return terminateOutboxAt(
        executable,
        path,
        phase,
        onUnreaped: () {
          safeToDelete = false;
          canDeleteBundle = false;
        },
        log: stdout.writeln,
      );
    }

    Future<void> reopen(
      Future<void> Function(EncryptedWorkspaceDatabase db) verify,
    ) async {
      final db = openDb(path, create: false);
      try {
        await verify(db);
      } finally {
        db.close();
      }
    }

    test('a child that never reaches its phase cannot pass', () async {
      seed();
      await expectLater(
        killAt('invalid-phase'),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(contains('Child exited before marker'), contains('exit=64')),
          ),
        ),
      );
    });

    test(
      'killed before the local commit: old intent and UI unchanged',
      () async {
        seed();
        await killAt('local-kill-before-commit');
        await reopen((db) async {
          final pending = store(db).pending().single;
          expect(pending.value, 'OLD');
          expect(pending.stamp.editedAtMs, 10);
          expect(DurableAccess.snapshotLabel(db), 'svc');
        });
      },
    );

    test(
      'killed after the local commit: both UI and pending survive',
      () async {
        seed();
        await killAt('local-kill-after-commit');
        await reopen((db) async {
          final s = store(db);
          expect(s.pending().single.value, 'NEW');
          expect(s.pending().single.stamp.editedAtMs, 20);
          expect(DurableAccess.snapshotLabel(db), 'NEW');
          final t = _Transport((e) => [e]);
          await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
          expect(t.submitted, hasLength(1));
          expect(s.pending(), isEmpty);
        });
      },
    );

    test(
      'killed inside confirm before commit: still pending, resubmits once',
      () async {
        seed();
        await killAt('confirm-kill-before-commit');
        await reopen((db) async {
          final s = store(db);
          expect(s.pending().single.value, 'OLD');
          expect(s.pending().single.stamp.editedAtMs, 10);
          expect(DurableAccess.snapshotLabel(db), 'svc');
          final t = _Transport((e) => [e]);
          await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
          expect(t.submitted, hasLength(1));
          expect(s.pending(), isEmpty);
        });
      },
    );

    test(
      'killed after confirm commit: acknowledged, nothing resubmitted',
      () async {
        seed();
        await killAt('confirm-kill-after-commit');
        await reopen((db) async {
          final s = store(db);
          expect(s.pending(), isEmpty);
          expect(DurableAccess.snapshotLabel(db), 'svc');
          final t = _Transport((e) => [e]);
          await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
          expect(t.submitted, isEmpty);
          expect(s.pending(), isEmpty);
        });
      },
    );

    test(
      'killed after pause commit: same edit remains paused for authority',
      () async {
        final initial = openDb(path);
        try {
          final s = store(initial);
          s.applyLocal(snapshot(), [edit('label', 'A', 10)]);
          s.pause(
            s.pending().single,
            WorkspacePauseCause.session,
            const WorkspaceRevisions(
              session: 's1',
              bootstrap: 'b1',
              client: 'c1',
            ),
          );
        } finally {
          initial.close();
        }
        await killAt('pause-kill-after-commit');
        await reopen((db) async {
          final s = store(db);
          expect(s.paused().values.single, WorkspacePauseCause.authority);
          expect(s.pending().single.value, 'A');
          expect(s.pending().single.stamp.editedAtMs, 10);
          expect(s.eligiblePending(), isEmpty);
        });
      },
    );
  });

  group('delete wins', () {
    String bootstrapOf(List<String> ids) => jsonEncode({
      'revision': 'rev',
      'serverTime': 1,
      'complete': true,
      'tags': [],
      'entries': [
        for (final id in ids)
          {
            'entry': id,
            'role': 'owner',
            'incarnation': 'inc-$id',
            'winners': [],
          },
      ],
    });
    WorkspaceEdit live(String entry, int at) => WorkspaceEdit(
      ownerId: 'owner',
      entryId: entry,
      incarnation: 'inc-$entry',
      field: 'label',
      value: 'New',
      stamp: EditStamp(at, 'dev1', 'op-$entry'),
    );

    test('edits for an entry that is gone are dropped, others stay', () {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [live('e1', 10), live('e2', 11)]);
      s.applyBootstrap(
        WorkspaceBootstrap.parse(bootstrapOf(['e2']), viewerId: 'owner'),
      );
      expect(s.pending().map((e) => e.entryId), ['e2']);
      db.close();
    });

    test('an entry made again under a new incarnation drops the old edit', () {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [edit('label', 'Old', 10)]);
      expect(s.pending(), hasLength(1));
      s.applyBootstrap(
        WorkspaceBootstrap.parse(bootstrapOf(['e1']), viewerId: 'owner'),
      );
      expect(s.pending(), isEmpty);
      db.close();
    });

    test('a bootstrap that still has the entry keeps its edit', () {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [live('e1', 10)]);
      s.applyBootstrap(
        WorkspaceBootstrap.parse(bootstrapOf(['e1']), viewerId: 'owner'),
      );
      expect(s.pending().single.entryId, 'e1');
      db.close();
    });
  });
}
