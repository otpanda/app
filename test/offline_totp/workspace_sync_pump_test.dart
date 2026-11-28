import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';
import 'package:otpanda_client/offline_totp/workspace_sync_pump.dart';

WorkspaceEdit edit(int time) => WorkspaceEdit(
  ownerId: 'owner',
  entryId: 'entry',
  incarnation: 'v1',
  field: 'label',
  value: 'value$time',
  stamp: EditStamp(time, 'device', 'op$time'),
);

class Store implements WorkspaceSyncStore {
  final journal = WorkspaceEditJournal('owner');
  @override
  String scope = 'owner/install/1';
  @override
  List<WorkspaceEdit> pending() => journal.pending;
  @override
  void mergeRemote(Iterable<WorkspaceEdit> edits) => journal.merge(edits);
  @override
  void acknowledge(WorkspaceEdit e) => journal.acknowledge(e);
}

class Transport implements WorkspaceSyncTransport {
  int calls = 0;
  bool fail = false;
  Completer<List<WorkspaceEdit>>? held;
  @override
  Future<List<WorkspaceEdit>> submit(String scope, WorkspaceEdit e) async {
    calls++;
    if (fail) throw StateError('offline');
    return held == null ? [e] : held!.future;
  }
}

void main() {
  test(
    'failed upload stays pending and next nudge retries stable edit',
    () async {
      final s = Store()..journal.merge([edit(10)], local: true),
          t = Transport()..fail = true;
      final p = WorkspaceSyncPump(s, t, admitted: (_) => true);
      await p.nudge();
      expect(s.pending().single.stamp.editedAtMs, 10);
      t.fail = false;
      await p.nudge();
      expect(s.pending(), isEmpty);
      expect(t.calls, 2);
    },
  );
  test(
    'single flight and old response cannot drop newer durable edit',
    () async {
      final s = Store()..journal.merge([edit(10)], local: true),
          t = Transport()..held = Completer();
      final p = WorkspaceSyncPump(s, t, admitted: (_) => true);
      final f = p.nudge();
      p.nudge();
      expect(t.calls, 1);
      s.journal.merge([edit(20)], local: true);
      final old = t.held!;
      t.held = null;
      old.complete([edit(10)]);
      await f;
      expect(t.calls, 2);
      expect(s.pending(), isEmpty);
      expect(s.journal.value('entry', 'v1', 'label'), 'value20');
    },
  );
  test('lock during upload preserves intent and ignores reply', () async {
    final s = Store()..journal.merge([edit(10)], local: true),
        t = Transport()..held = Completer();
    bool allowed = true;
    final p = WorkspaceSyncPump(s, t, admitted: (_) => allowed);
    final f = p.nudge();
    allowed = false;
    p.stop();
    t.held!.complete([edit(10)]);
    await f;
    expect(s.pending().length, 1);
  });
  test(
    'newer remote winner silently replaces conflicting local edit',
    () async {
      final s = Store()..journal.merge([edit(10)], local: true),
          t = Transport()..held = Completer();
      final p = WorkspaceSyncPump(s, t, admitted: (_) => true);
      final f = p.nudge();
      t.held!.complete([edit(20)]);
      await f;
      expect(s.pending(), isEmpty);
      expect(s.journal.value('entry', 'v1', 'label'), 'value20');
    },
  );
  test('unconfirmed response retains intent', () async {
    final s = Store()..journal.merge([edit(10)], local: true),
        t = Transport()..held = Completer();
    final p = WorkspaceSyncPump(s, t, admitted: (_) => true);
    final f = p.nudge();
    t.held!.complete([]);
    await f;
    expect(s.pending().length, 1);
  });
  test(
    'owner epoch switch during upload cannot acknowledge old reply',
    () async {
      final s = Store()..journal.merge([edit(10)], local: true),
          t = Transport()..held = Completer();
      final p = WorkspaceSyncPump(s, t, admitted: (_) => true);
      final f = p.nudge();
      s.scope = 'owner/install/2';
      t.held!.complete([edit(10)]);
      await f;
      expect(s.pending().length, 1);
    },
  );
}
