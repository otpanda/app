// Direct child for synthetic process-death tests. Args: path phase.
import 'dart:io';

import 'package:otpanda_client/offline_totp/workspace_sync_pause.dart';

import 'outbox_support.dart';

void main(List<String> args) {
  if (args.length != 2) exit(64);
  final path = args[0], phase = args[1];
  Never boundary() {
    stdout.writeln('READY $phase $pid');
    // The parent keeps stdin open and writes nothing. Do not leave the
    // checkpoint or close the DB. Even unexpected EOF is a fixture failure.
    stdin.readByteSync();
    stderr.writeln('Unexpected return from $phase boundary');
    exit(65);
  }

  switch (phase) {
    case 'local-kill-before-commit':
      final s = store(
        openDb(path, create: false),
        crashPoint: (p) {
          if (p == 'local-before-commit') boundary();
        },
      );
      s.applyLocal(snapshot(label: 'NEW'), [
        edit('label', 'NEW', 20, op: 'op2'),
      ]);
    case 'local-kill-after-commit':
      final s = store(openDb(path, create: false));
      s.applyLocal(snapshot(label: 'NEW'), [
        edit('label', 'NEW', 20, op: 'op2'),
      ]);
      boundary(); // committed, never closed, never acknowledged
    case 'confirm-kill-before-commit':
      final s = store(
        openDb(path, create: false),
        crashPoint: (p) {
          if (p == 'confirm-before-commit') boundary();
        },
      );
      final e = s.pending().single;
      s.confirm([e], e);
    case 'confirm-kill-after-commit':
      final s = store(openDb(path, create: false));
      final e = s.pending().single;
      s.confirm([e], e);
      boundary();
    case 'pause-kill-after-commit':
      final s = store(openDb(path, create: false));
      s.pause(
        s.pending().single,
        WorkspacePauseCause.authority,
        const WorkspaceRevisions(session: 's1', bootstrap: 'b1', client: 'c1'),
      );
      boundary();
    default:
      stderr.writeln('unknown phase');
      exit(64);
  }
  stderr.writeln('Intended boundary not reached: $phase');
  exit(66);
}
