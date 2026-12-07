import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';
import 'package:otpanda_client/offline_totp/workspace_sync_nudger.dart';
import 'package:otpanda_client/offline_totp/workspace_sync_pump.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/outbox_support.dart';

WorkspaceEdit _e(String field, Object v, {int at = 10, String entry = 'e1'}) =>
    edit(field, v, at, entry: entry);

String _ok(Iterable<WorkspaceEdit> w) =>
    jsonEncode({'winners': w.map((e) => e.toJson()).toList()});

WorkspaceMetadataTransport _t(
  Future<WorkspaceMetadataReply> Function(String, Map<String, Object?>) r, {
  String scope = 's',
  bool manage = true,
}) => WorkspaceMetadataTransport(
  request: r,
  expectedScope: () => scope,
  canEditOwnerFields: (_) => manage,
);

Future<WorkspaceTransportFailure> _kind(Future<Object?> f) async {
  try {
    await f;
  } on WorkspaceTransportException catch (e) {
    return e.kind;
  }
  throw StateError('expected a transport failure');
}

void main() {
  test('canonical metadata text, empty account and safe stamp boundaries', () {
    expect(_e('account', '').value, '');
    for (final value in ['', ' spaced', 'line\nfeed', 'x' * 121]) {
      expect(() => _e('label', value), throwsFormatException);
    }
    expect(() => EditStamp(9007199254740992, 'd', 'o'), throwsFormatException);
    expect(() => EditStamp(1, 'd' * 65, 'o'), throwsFormatException);
    expect(() => EditStamp(1, 'd', 'o' * 65), throwsFormatException);
    expect(
      () => EditStamp(9007199254740991, 'd' * 64, 'o' * 64),
      returnsNormally,
    );
  });

  group('request', () {
    test(
      'sends exactly one edit with its original stamp and fixed path',
      () async {
        late String path;
        late Map<String, Object?> body;
        final e = _e('label', 'Work', at: 1234);
        final t = _t((p, b) async {
          path = p;
          body = b;
          return WorkspaceMetadataReply(200, _ok([e]));
        });
        await t.submit('s', e);
        expect(path, '/v1/manage/workspace/metadata');
        expect(body.keys, ['edits']);
        final sent = (body['edits'] as List).single as Map;
        expect(sent, e.toJson());
        expect(sent['editedAt'], 1234); // retry never re-stamps
        expect(sent.keys.toSet(), {
          'owner',
          'entry',
          'incarnation',
          'field',
          'value',
          'editedAt',
          'device',
          'operation',
        });
      },
    );

    test('scope mismatch, deleted and unmanaged owner fields never leave the device', () async {
      var calls = 0;
      final t = _t((p, b) async {
        calls++;
        return WorkspaceMetadataReply(200, '');
      });
      expect(
        await _kind(t.submit('other', _e('label', 'x'))),
        WorkspaceTransportFailure.refusedLocally,
      );
      expect(
        await _kind(t.submit('s', _e('deleted', true))),
        WorkspaceTransportFailure.refusedLocally,
      );
      final shared = _t((p, b) async {
        calls++;
        return WorkspaceMetadataReply(200, '');
      }, manage: false);
      expect(
        await _kind(shared.submit('s', _e('label', 'x'))),
        WorkspaceTransportFailure.refusedLocally,
      );
      expect(
        await _kind(shared.submit('s', _e('account', 'x'))),
        WorkspaceTransportFailure.refusedLocally,
      );
      expect(calls, 0);
    });

    test(
      'viewer-private pin and tag edits do not need manage authority',
      () async {
        final shared = _t((p, b) async {
          final w = WorkspaceEdit.fromJson(
            Map<String, Object?>.from((b['edits'] as List).single as Map),
          );
          return WorkspaceMetadataReply(200, _ok([w]));
        }, manage: false);
        expect(await shared.submit('s', _e('pinned', true)), hasLength(1));
        expect(await shared.submit('s', _e('tag/work', true)), hasLength(1));
      },
    );

    test('namespace is decided by field name only', () {
      expect(
        workspaceFieldNamespace('label'),
        WorkspaceFieldNamespace.ownerShared,
      );
      expect(
        workspaceFieldNamespace('account'),
        WorkspaceFieldNamespace.ownerShared,
      );
      expect(
        workspaceFieldNamespace('pinned'),
        WorkspaceFieldNamespace.viewerPrivate,
      );
      expect(
        workspaceFieldNamespace('tag/x'),
        WorkspaceFieldNamespace.viewerPrivate,
      );
      expect(() => workspaceFieldNamespace('seed'), throwsFormatException);
    });
  });

  group('status mapping', () {
    for (final s in [408, 425, 429, 500, 503]) {
      test('$s is retryable', () async {
        final t = _t((p, b) async => WorkspaceMetadataReply(s, ''));
        expect(
          await _kind(t.submit('s', _e('label', 'x'))),
          WorkspaceTransportFailure.retryable,
        );
      });
    }
    for (final s in [400, 401, 403, 404, 409, 413, 422]) {
      test(
        '$s is parked unclassified until the server contract maps it',
        () async {
          final t = _t((p, b) async => WorkspaceMetadataReply(s, ''));
          expect(
            await _kind(t.submit('s', _e('label', 'x'))),
            WorkspaceTransportFailure.rejected,
          );
        },
      );
    }
    test('201, 204 and 3xx are not success', () async {
      for (final s in [201, 204, 301, 302]) {
        final t = _t(
          (p, b) async => WorkspaceMetadataReply(s, _ok([_e('label', 'x')])),
        );
        await _kind(t.submit('s', _e('label', 'x')));
      }
    });
    test('network error is retryable', () async {
      final t = _t((p, b) async => throw const SocketException('down'));
      expect(
        await _kind(t.submit('s', _e('label', 'x'))),
        WorkspaceTransportFailure.retryable,
      );
    });
  });

  group('reply validation', () {
    final sent = _e('label', 'x');
    Future<WorkspaceTransportFailure> bad(String body) => _kind(
      _t((p, b) async => WorkspaceMetadataReply(200, body)).submit('s', sent),
    );
    Map<String, Object?> j(WorkspaceEdit e) => e.toJson();

    test('malformed shapes are refused', () async {
      for (final body in [
        '',
        'not json',
        '[]',
        '{}',
        '{"winners":[]}',
        '{"winners":{}}',
        jsonEncode({
          'winners': [j(sent)],
          'extra': 1,
        }),
        jsonEncode({
          'winners': [
            {...j(sent), 'extra': 1},
          ],
        }),
        jsonEncode({
          'winners': [Map.of(j(sent))..remove('device')],
        }),
        jsonEncode({
          'winners': [
            {...j(sent), 'value': null},
          ],
        }),
        jsonEncode({
          'winners': [
            {...j(sent), 'editedAt': '10'},
          ],
        }),
        jsonEncode({
          'winners': [
            {...j(sent), 'value': 5},
          ],
        }),
        jsonEncode({
          'winners': [
            {...j(sent), 'editedAt': -1},
          ],
        }),
        jsonEncode({
          'winners': ['x'],
        }),
      ]) {
        expect(
          await bad(body),
          WorkspaceTransportFailure.malformedReply,
          reason: body,
        );
      }
    });
    test('oversized reply refused', () async {
      expect(
        await bad('{"winners":[],"pad":"${'a' * 17000}"}'),
        WorkspaceTransportFailure.malformedReply,
      );
    });
    test('foreign owner, other entry, other incarnation, deleted, duplicates refused', () async {
      WorkspaceEdit foreign(String owner) => WorkspaceEdit(
        ownerId: owner,
        entryId: 'e1',
        incarnation: 'i1',
        field: 'label',
        value: 'x',
        stamp: EditStamp(10, 'dev1', 'op1'),
      );
      expect(
        await bad(_ok([foreign('other')])),
        WorkspaceTransportFailure.malformedReply,
      );
      expect(
        await bad(_ok([_e('label', 'x', entry: 'e2')])),
        WorkspaceTransportFailure.malformedReply,
      );
      expect(
        await bad(_ok([_e('pinned', true)])),
        WorkspaceTransportFailure.malformedReply,
        reason: 'no winner for the submitted field',
      );
      expect(
        await bad(_ok([sent, _e('deleted', true)])),
        WorkspaceTransportFailure.malformedReply,
      );
      expect(
        await bad(_ok([sent, sent])),
        WorkspaceTransportFailure.malformedReply,
      );
      final otherInc = WorkspaceEdit(
        ownerId: 'owner',
        entryId: 'e1',
        incarnation: 'i2',
        field: 'label',
        value: 'x',
        stamp: EditStamp(10, 'dev1', 'op1'),
      );
      expect(
        await bad(_ok([sent, otherInc])),
        WorkspaceTransportFailure.malformedReply,
      );
    });
    test('exactly one winner: siblings are refused', () async {
      expect(
        await bad(_ok([sent, _e('pinned', true, at: 3)])),
        WorkspaceTransportFailure.malformedReply,
      );
    });
    test(
      'winner older than submitted is unconfirmed, newer operation is accepted',
      () async {
        expect(
          await bad(_ok([_e('label', 'x', at: 9)])),
          WorkspaceTransportFailure.malformedReply,
        );
        final newer = edit('label', 'THEIRS', 50, device: 'dev2', op: 'zz');
        final r = await _t(
          (p, b) async => WorkspaceMetadataReply(200, _ok([newer])),
        ).submit('s', sent);
        expect(r.single.stamp.operationId, 'zz');
        final sameStampOtherOp = edit('label', 'x', 10, op: 'op0');
        // equal time, lower tie-break than ours (op0 < op1): older, refused
        expect(
          await bad(_ok([sameStampOtherOp])),
          WorkspaceTransportFailure.malformedReply,
        );
      },
    );
  });

  group('ACK boundary through the real durable store and pump', () {
    late Directory dir;
    late String path;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('otpanda-transport-');
      path = '${dir.path}/db';
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('malformed, rejected and error replies never acknowledge', () async {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [edit('label', 'OLD', 10)]);
      for (final reply in [
        const WorkspaceMetadataReply(200, 'garbage'),
        const WorkspaceMetadataReply(200, '{"winners":[]}'),
        const WorkspaceMetadataReply(422, ''),
        const WorkspaceMetadataReply(500, ''),
      ]) {
        final t = _t((p, b) async => reply, scope: s.scope);
        await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
        final p = s.pending().single;
        expect(p.value, 'OLD');
        expect(p.stamp.editedAtMs, 10);
      }
      db.close();
    });

    test('older winner than ours does not acknowledge', () async {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [edit('label', 'OLD', 10)]);
      final t = _t(
        (p, b) async =>
            WorkspaceMetadataReply(200, _ok([_e('label', 'ZZ', at: 5)])),
        scope: s.scope,
      );
      await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
      expect(s.pending(), hasLength(1));
      db.close();
    });

    test(
      'confirmed reply acknowledges; newer remote winner wins silently',
      () async {
        final db = openDb(path);
        final s = store(db);
        s.applyLocal(snapshot(), [
          edit('label', 'MINE', 10, op: 'a'),
          edit('pinned', true, 10, op: 'b'),
        ]);
        final t = _t((p, b) async {
          final e = WorkspaceEdit.fromJson(
            Map<String, Object?>.from((b['edits'] as List).single as Map),
          );
          return WorkspaceMetadataReply(
            200,
            e.field == 'label'
                ? _ok([edit('label', 'THEIRS', 99, device: 'dev2', op: 'z')])
                : _ok([e]),
          );
        }, scope: s.scope);
        await WorkspaceSyncPump(s, t, admitted: (_) => true).nudge();
        expect(s.pending(), isEmpty);
        expect(DurableAccess.journal(db).value('e1', 'i1', 'label'), 'THEIRS');
        db.close();
      },
    );

    test('retry after failure resends the same original stamp', () async {
      final db = openDb(path);
      final s = store(db);
      s.applyLocal(snapshot(), [edit('label', 'OLD', 10)]);
      final stamps = <Object?>[];
      var fail = true;
      final t = _t((p, b) async {
        final m = (b['edits'] as List).single as Map;
        stamps.add([m['editedAt'], m['device'], m['operation']]);
        if (fail) return const WorkspaceMetadataReply(503, '');
        return WorkspaceMetadataReply(200, _ok([edit('label', 'OLD', 10)]));
      }, scope: s.scope);
      final pump = WorkspaceSyncPump(s, t, admitted: (_) => true);
      await pump.nudge();
      fail = false;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await pump.nudge();
      expect(stamps, [
        [10, 'dev1', 'op1'],
        [10, 'dev1', 'op1'],
      ]);
      expect(s.pending(), isEmpty);
      db.close();
    });
  });

  group('nudger', () {
    final timers = <(Duration, void Function())>[];
    Timer fake(Duration d, void Function() f) {
      timers.add((d, f));
      return Timer(const Duration(days: 1), () {});
    }

    setUp(timers.clear);

    test(
      'retries with capped backoff while intent remains, resets when drained',
      () async {
        var pending = true;
        var calls = 0;
        final store0 = _FakeStore(() => pending ? [_e('label', 'x')] : []);
        final pump = WorkspaceSyncPump(
          store0,
          _FakeTransport(() {
            calls++;
            throw StateError('offline');
          }),
          admitted: (_) => true,
        );
        final n = WorkspaceSyncNudger(
          pump: pump,
          hasPending: () => pending,
          baseDelay: const Duration(seconds: 5),
          maxDelay: const Duration(seconds: 30),
          timer: fake,
        );
        await n.nudge();
        expect(timers.last.$1, const Duration(seconds: 5));
        timers.last.$2();
        await Future<void>.delayed(Duration.zero);
        expect(timers.last.$1, const Duration(seconds: 10));
        for (var i = 0; i < 6; i++) {
          timers.last.$2();
          await Future<void>.delayed(Duration.zero);
        }
        expect(timers.last.$1, const Duration(seconds: 30), reason: 'capped');
        expect(calls, greaterThan(3));
        pending = false;
        final before = timers.length;
        timers.last.$2();
        await Future<void>.delayed(Duration.zero);
        expect(timers.length, before, reason: 'no retry once drained');
        n.stop();
      },
    );

    test('stop cancels retries and a later timer fire does nothing', () async {
      final pump = WorkspaceSyncPump(
        _FakeStore(() => [_e('label', 'x')]),
        _FakeTransport(() => throw StateError('offline')),
        admitted: (_) => true,
      );
      final n = WorkspaceSyncNudger(
        pump: pump,
        hasPending: () => true,
        timer: fake,
      );
      await n.nudge();
      final n0 = timers.length;
      n.stop();
      timers.last.$2();
      await Future<void>.delayed(Duration.zero);
      expect(timers.length, n0);
      expect(n.running, isFalse);
    });

    test('stop does not delete durable pending edits', () async {
      final dir = Directory.systemTemp.createTempSync('otpanda-nudge-');
      final db = openDb('${dir.path}/db');
      final s = store(db);
      s.applyLocal(snapshot(), [edit('label', 'OLD', 10)]);
      final n = WorkspaceSyncNudger(
        pump: WorkspaceSyncPump(
          s,
          _FakeTransport(() => throw StateError('x')),
          admitted: (_) => true,
        ),
        hasPending: () => s.pending().isNotEmpty,
        timer: fake,
      );
      await n.nudge();
      n.stop();
      expect(s.pending().single.value, 'OLD');
      db.close();
      dir.deleteSync(recursive: true);
    });

    test('closed store: hasPending throwing means no retry loop', () async {
      final n = WorkspaceSyncNudger(
        pump: WorkspaceSyncPump(
          _FakeStore(() => throw StateError('closed')),
          _FakeTransport(() => []),
          admitted: (_) => true,
        ),
        hasPending: () => throw StateError('closed'),
        timer: fake,
      );
      await n.nudge();
      expect(timers, isEmpty);
    });
  });
}

final class _FakeStore implements WorkspaceSyncStore {
  _FakeStore(this._pending);
  final List<WorkspaceEdit> Function() _pending;
  @override
  String get scope => 's';
  @override
  List<WorkspaceEdit> pending() => _pending();
  @override
  void mergeRemote(Iterable<WorkspaceEdit> edits) {}
  @override
  void acknowledge(WorkspaceEdit edit) {}
}

final class _FakeTransport implements WorkspaceSyncTransport {
  _FakeTransport(this.f);
  final Object? Function() f;
  @override
  Future<List<WorkspaceEdit>> submit(String scope, WorkspaceEdit edit) async =>
      f() as List<WorkspaceEdit>? ?? [];
}
