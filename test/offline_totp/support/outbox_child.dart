// Child process for the process-death tests. Args: path phase
import 'dart:io';

import 'outbox_support.dart';

void main(List<String> args) {
  final path = args[0], phase = args[1];
  switch (phase) {
    case 'local-kill-before-commit':
      final s = store(
        openDb(path, create: false),
        crashPoint: (p) {
          if (p == 'local-before-commit') killSelf();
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
      killSelf(); // committed, never closed, never acknowledged
    case 'confirm-kill-before-commit':
      final s = store(
        openDb(path, create: false),
        crashPoint: (p) {
          if (p == 'confirm-before-commit') killSelf();
        },
      );
      final e = s.pending().single;
      s.confirm([e], e);
    case 'confirm-kill-after-commit':
      final s = store(openDb(path, create: false));
      final e = s.pending().single;
      s.confirm([e], e);
      killSelf();
    default:
      stderr.writeln('unknown phase');
      exit(64);
  }
  exit(0);
}
