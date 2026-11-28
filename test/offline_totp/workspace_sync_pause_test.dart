import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:otpanda_client/offline_totp/durable_workspace_sync_store.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';
import 'package:otpanda_client/offline_totp/workspace_sync_nudger.dart';
import 'package:otpanda_client/offline_totp/workspace_sync_pause.dart';
import 'package:otpanda_client/offline_totp/workspace_sync_pump.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/outbox_support.dart';

const r1 = WorkspaceRevisions(session: 's1', bootstrap: 'b1', client: 'c1');
WorkspaceRevisions rev({String s = 's1', String b = 'b1', String c = 'c1'}) =>
    WorkspaceRevisions(session: s, bootstrap: b, client: c);

final class _T implements WorkspaceSyncTransport {
  _T(this.respond);
  final List<WorkspaceEdit> Function(WorkspaceEdit) respond;
  final calls = <WorkspaceEdit>[];
  @override
  Future<List<WorkspaceEdit>> submit(String scope, WorkspaceEdit e) async {
    calls.add(e);
    return respond(e);
  }
}

WorkspaceSyncPump _pump(
  DurableWorkspaceSyncStore s,
  _T t, {
  WorkspaceRevisions Function()? revisions,
}) => WorkspaceSyncPump(
  s,
  t,
  admitted: (_) => true,
  revisions: revisions ?? () => r1,
);

void main() {
  late Directory dir;
  late String path;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('otpanda-pause-');
    path = '${dir.path}/db';
  });
  tearDown(() => dir.deleteSync(recursive: true));

  WorkspaceTransportException park(WorkspacePauseCause c) =>
      WorkspaceTransportException(WorkspaceTransportFailure.rejected, 403, c);

  test(
    'rejected first edit is parked and does not block unrelated edits',
    () async {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [
        edit('label', 'A', 10, op: 'a'),
        edit('pinned', true, 11, op: 'b'),
        edit('tag/x', true, 12, op: 'c'),
      ]);
      final first = s.pending().first;
      final t = _T((e) {
        if (e.field == first.field) throw park(WorkspacePauseCause.authority);
        return [e];
      });
      await _pump(s, t).nudge();
      expect(s.pending(), hasLength(1));
      expect(s.pending().single.field, first.field);
      expect(s.pending().single.value, first.value, reason: 'intent kept');
      expect(s.eligiblePending(), isEmpty);
      expect(t.calls.where((e) => e.field == first.field), hasLength(1));
      // No spin: further nudges send nothing for the parked operation.
      await _pump(s, t).nudge();
      await _pump(s, t).nudge();
      expect(t.calls.where((e) => e.field == first.field), hasLength(1));
      expect(s.paused().values.single, WorkspacePauseCause.authority);
      db.close();
    },
  );

  test(
    'backoff case (no pause) stops the drain and leaves everything eligible',
    () async {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [
        edit('label', 'A', 10, op: 'a'),
        edit('pinned', true, 11, op: 'b'),
      ]);
      final t = _T(
        (e) => throw const WorkspaceTransportException(
          WorkspaceTransportFailure.retryable,
          503,
        ),
      );
      await _pump(s, t).nudge();
      expect(t.calls, hasLength(1));
      expect(s.eligiblePending(), hasLength(2));
      expect(s.paused(), isEmpty);
      db.close();
    },
  );

  test(
    'pause survives close and reopen; a real SIGKILL right after pause too',
    () async {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [edit('label', 'A', 10)]);
      s.pause(s.pending().single, WorkspacePauseCause.session, r1);
      db.close();
      var db2 = openDb(path, create: false);
      var s2 = store(db2);
      expect(s2.pending().single.stamp.editedAtMs, 10);
      expect(s2.eligiblePending(), isEmpty);
      expect(s2.paused().values.single, WorkspacePauseCause.session);
      db2.close();

      final r = await Process.run(resolveDartExecutable(), [
        'run',
        'test/offline_totp/support/outbox_child.dart',
        path,
        'pause-kill-after-commit',
      ]);
      expect(r.exitCode, isNot(0));
      db2 = openDb(path, create: false);
      s2 = store(db2);
      // The killed child replaced the pause with an authority pause for the same op.
      expect(s2.paused().values.single, WorkspacePauseCause.authority);
      expect(s2.pending().single.value, 'A');
      db2.close();
    },
  );

  test('re-arm is cause specific and only on a changed watched revision', () {
    final db = openDb(path);
    final s = store(db);
    s.applyLocal(snapshot(), [
      edit('label', 'A', 10, op: 'a'),
      edit('account', 'B', 11, op: 'b'),
      edit('pinned', true, 12, op: 'c'),
      edit('tag/x', true, 13, op: 'd'),
    ]);
    final by = {for (final e in s.pending()) e.field: e};
    s.pause(by['label']!, WorkspacePauseCause.session, r1);
    s.pause(by['account']!, WorkspacePauseCause.authority, r1);
    s.pause(by['pinned']!, WorkspacePauseCause.schema, r1);
    s.pause(by['tag/x']!, WorkspacePauseCause.unclassified, r1);
    expect(s.eligiblePending(), isEmpty);

    expect(s.rearm(r1), 0, reason: 'unchanged revisions re-arm nothing');
    expect(s.rearm(rev(s: 's2')), 2); // session + unclassified
    expect(s.eligiblePending().map((e) => e.field).toSet(), {'label', 'tag/x'});
    expect(s.rearm(rev(s: 's2')), 0);
    expect(s.rearm(rev(s: 's2', b: 'b2')), 1); // authority only
    expect(s.eligiblePending().map((e) => e.field).toSet(), {
      'label',
      'tag/x',
      'account',
    });
    expect(
      s.paused().keys.single.field,
      'pinned',
      reason: 'schema still parked',
    );
    expect(s.rearm(rev(s: 's2', b: 'b2', c: 'c2')), 1);
    expect(s.paused(), isEmpty);
    expect(s.pending(), hasLength(4), reason: 'nothing was discarded');
    db.close();
  });

  test('a schema pause is not cleared by session or bootstrap change', () {
    final db = openDb(path);
    final s = store(db);
    s.applyLocal(snapshot(), [edit('label', 'A', 10)]);
    s.pause(s.pending().single, WorkspacePauseCause.schema, r1);
    expect(s.rearm(rev(s: 'x', b: 'y')), 0);
    expect(s.eligiblePending(), isEmpty);
    db.close();
  });

  test(
    'a new local edit on a parked field is eligible and the old pause is stale',
    () async {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [edit('label', 'OLD', 10, op: 'a')]);
      s.pause(s.pending().single, WorkspacePauseCause.schema, r1);
      s.applyLocal(snapshot(label: 'NEW'), [edit('label', 'NEW', 20, op: 'b')]);
      expect(s.eligiblePending().single.value, 'NEW');
      final t = _T((e) => [e]);
      await _pump(s, t).nudge();
      expect(s.pending(), isEmpty);
      expect(t.calls.single.stamp.operationId, 'b');
      expect(s.rearm(r1), 0);
      expect(db.records('syncState'), isEmpty, reason: 'stale pause purged');
      db.close();
    },
  );

  test('pausing an operation that is no longer pending is a no-op', () async {
    final db = openDb(path);
    final s = store(db);
    s.applyLocal(snapshot(), [edit('label', 'OLD', 10, op: 'a')]);
    final old = s.pending().single;
    s.applyLocal(snapshot(label: 'NEW'), [edit('label', 'NEW', 20, op: 'b')]);
    s.pause(old, WorkspacePauseCause.authority, r1);
    expect(s.paused(), isEmpty);
    expect(s.eligiblePending().single.value, 'NEW');
    db.close();
  });

  test('invalid revisions are refused', () {
    final db = openDb(path);
    final s = store(db);
    s.applyLocal(snapshot(), [edit('label', 'A', 10)]);
    expect(
      () => s.pause(
        s.pending().single,
        WorkspacePauseCause.session,
        const WorkspaceRevisions(session: '', bootstrap: 'b', client: 'c'),
      ),
      throwsFormatException,
    );
    db.close();
  });

  test('transport maps replies: contract classifier wins, default is unclassified, transient backs off', () async {
    Future<WorkspaceTransportException> run(
      int status, {
      WorkspaceRejectionClassifier? classify,
    }) async {
      final t = WorkspaceMetadataTransport(
        request: (p, b) async => WorkspaceMetadataReply(status, 'body'),
        expectedScope: () => 's',
        canEditOwnerFields: (_) => true,
        classify: classify,
      );
      try {
        await t.submit('s', edit('label', 'x', 10));
      } on WorkspaceTransportException catch (e) {
        return e;
      }
      throw StateError('no failure');
    }

    expect((await run(403)).pause, WorkspacePauseCause.unclassified);
    expect((await run(401)).pause, WorkspacePauseCause.unclassified);
    expect((await run(503)).pause, isNull);
    expect((await run(503)).kind, WorkspaceTransportFailure.retryable);
    expect(
      (await run(403, classify: (s, b) => WorkspacePauseCause.authority)).pause,
      WorkspacePauseCause.authority,
    );
    expect(
      (await run(401, classify: (s, b) => WorkspacePauseCause.session)).pause,
      WorkspacePauseCause.session,
    );
    // A contract may also say a 5xx is not transient.
    expect(
      (await run(500, classify: (s, b) => WorkspacePauseCause.schema)).pause,
      WorkspacePauseCause.schema,
    );
  });

  test('contract classifier honors only proposed status and code pairs', () {
    String b(String c) => '{"error":"$c"}';
    final cases = <(int, String, WorkspacePauseCause?)>[
      (401, 'session_required', WorkspacePauseCause.session),
      (403, 'scope_revoked', WorkspacePauseCause.authority),
      (404, 'incarnation_changed', WorkspacePauseCause.authority),
      (422, 'tag_missing', WorkspacePauseCause.tagMissing),
      (400, 'invalid_edit', WorkspacePauseCause.schema),
      (409, 'inconsistent_operation', WorkspacePauseCause.schema),
      (403, 'session_required', null), // wrong pairing
      (401, 'scope_revoked', null),
      (404, 'whatever', null),
      (503, 'session_required', null), // transient never mapped
      (429, 'scope_revoked', null),
    ];
    for (final (st, code, want) in cases) {
      expect(
        contractRejectionClassifier(st, b(code)),
        want,
        reason: '$st $code',
      );
    }
    for (final body in [
      '',
      'x',
      '[]',
      '{}',
      '{"error":1}',
      '{"error":"session_required","x":1}',
      '{"error":"${'a' * 300}"}',
    ]) {
      expect(contractRejectionClassifier(401, body), isNull, reason: body);
    }
  });

  test('malformed success pauses exact op without spinning or blocking another field', () async {
    final db = openDb(path), s = store(db);
    s.applyLocal(snapshot(), [
      edit('label', 'Mine', 10),
      edit('pinned', true, 11, op: 'pin'),
    ]);
    var calls = 0;
    final transport = WorkspaceMetadataTransport(
      expectedScope: () => s.scope,
      canEditOwnerFields: (_) => true,
      request: (_, body) async {
        calls++;
        final e = (body['edits'] as List).single as Map<String, Object?>;
        return WorkspaceMetadataReply(
          200,
          e['field'] == 'label'
              ? '{}'
              : jsonEncode({
                  'winners': [e],
                }),
        );
      },
    );
    final p = WorkspaceSyncPump(
      s,
      transport,
      admitted: (_) => true,
      revisions: () => r1,
    );
    await p.nudge();
    await p.nudge();
    expect(calls, 2);
    expect(s.pending().single.field, 'label');
    expect(s.eligiblePending(), isEmpty);
    db.close();
  });

  test('tagMissing parks only that membership edit and re-arms on bootstrap change only', () async {
    final db = openDb(path);
    final s = store(db);
    s.applyLocal(snapshot(), [
      edit('tag/ghost', true, 10, op: 'a'),
      edit('pinned', true, 11, op: 'b'),
    ]);
    final t = WorkspaceMetadataTransport(
      expectedScope: () => s.scope,
      canEditOwnerFields: (_) => true,
      classify: contractRejectionClassifier,
      request: (p, b) async {
        final e = WorkspaceEdit.fromJson(
          Map<String, Object?>.from((b['edits'] as List).single as Map),
        );
        if (e.field == 'tag/ghost') {
          return const WorkspaceMetadataReply(422, '{"error":"tag_missing"}');
        }
        return WorkspaceMetadataReply(200, '{"winners":[${_json(e)}]}');
      },
    );
    await WorkspaceSyncPump(
      s,
      t,
      admitted: (_) => true,
      revisions: () => r1,
    ).nudge();
    expect(s.pending().single.field, 'tag/ghost');
    expect(s.paused().values.single, WorkspacePauseCause.tagMissing);
    expect(s.rearm(rev(s: 'x', c: 'y')), 0);
    expect(s.rearm(rev(b: 'b2')), 1);
    db.close();
  });

  test('end to end: real transport rejects one field, nudger does not spin, session renewal re-arms', () async {
    final db = openDb(path);
    final s = store(db);
    s.applyLocal(snapshot(), [
      edit('label', 'A', 10, op: 'a'),
      edit('pinned', true, 11, op: 'b'),
    ]);
    var sessionRev = 's1';
    var unauthorized = true;
    final seen = <String>[];
    final transport = WorkspaceMetadataTransport(
      expectedScope: () => s.scope,
      canEditOwnerFields: (_) => true,
      classify: (st, body) => st == 401 ? WorkspacePauseCause.session : null,
      request: (p, b) async {
        final e = WorkspaceEdit.fromJson(
          Map<String, Object?>.from((b['edits'] as List).single as Map),
        );
        seen.add('${e.field}:${e.stamp.operationId}');
        if (e.field == 'label' && unauthorized) {
          return const WorkspaceMetadataReply(401, '');
        }
        return WorkspaceMetadataReply(200, '{"winners":[${_json(e)}]}');
      },
    );
    final timers = <void Function()>[];
    final n = WorkspaceSyncNudger(
      pump: WorkspaceSyncPump(
        s,
        transport,
        admitted: (_) => true,
        revisions: () => rev(s: sessionRev),
      ),
      hasPending: () => s.eligiblePending().isNotEmpty,
      timer: (d, f) {
        timers.add(f);
        return Timer(const Duration(days: 1), () {});
      },
    );
    await n.nudge();
    expect(seen, ['label:a', 'pinned:b']);
    expect(s.pending().single.field, 'label');
    expect(
      timers,
      isEmpty,
      reason: 'no retry timer while only parked work remains',
    );
    await n.nudge();
    expect(seen, hasLength(2), reason: 'parked op is not resent');

    // Session renewal changes the session revision: re-arm, then drain.
    unauthorized = false;
    sessionRev = 's2';
    expect(s.rearm(rev(s: sessionRev)), 1);
    await n.nudge();
    expect(seen.last, 'label:a');
    expect(s.pending(), isEmpty);
    n.stop();
    db.close();
  });
}

String _json(WorkspaceEdit e) {
  final j = e.toJson();
  final v = j['value'];
  return '{"owner":"${j['owner']}","entry":"${j['entry']}",'
      '"incarnation":"${j['incarnation']}","field":"${j['field']}",'
      '"value":${v is String ? '"$v"' : v},"editedAt":${j['editedAt']},'
      '"device":"${j['device']}","operation":"${j['operation']}"}';
}
