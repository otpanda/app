import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';
import 'package:otpanda_client/offline_totp/workspace_sync_pump.dart';

import '../../test/offline_totp/support/outbox_support.dart';

const phases = [
  'local-before-commit',
  'local-after-commit',
  'confirm-before-commit',
  'confirm-after-commit',
];
const timeout = Duration(seconds: 12);

void check(bool condition, String what) {
  if (!condition) throw StateError(what);
}

void seed(String path) {
  final db = openDb(path);
  try {
    store(db).applyLocal(snapshot(), [edit('label', 'OLD', 10)]);
  } finally {
    db.close();
  }
}

void child(String path, String phase) {
  void boundary() {
    // The parent's stdin pipe stays open and receives no bytes. A normal
    // return, close, or fixture error cannot produce a valid kill result.
    stdout.writeln('READY $phase $pid');
    stdin.readByteSync();
    stderr.writeln('Unexpected return from $phase boundary');
    exit(65);
  }

  final db = openDb(path, create: false);
  final s = store(
    db,
    crashPoint: (point) {
      if (point == phase) boundary();
    },
  );
  if (phase == 'control') {
    check(
      s.pending().single.stamp.editedAtMs == 10,
      'control could not read seed',
    );
    db.close();
    stdout.writeln('CONTROL_OK');
    return;
  }
  if (phase.startsWith('local-')) {
    s.applyLocal(snapshot(label: 'NEW'), [edit('label', 'NEW', 20, op: 'op2')]);
  } else {
    final e = s.pending().single;
    s.confirm([e], e);
  }
  if (phase.endsWith('after-commit')) boundary();
  stderr.writeln('Intended boundary not reached: $phase');
  exit(66);
}

class _Transport implements WorkspaceSyncTransport {
  int submits = 0;
  @override
  Future<List<WorkspaceEdit>> submit(String scope, WorkspaceEdit edit) async {
    submits++;
    return [edit];
  }
}

Future<void> verify(String path, String phase) async {
  final db = openDb(path, create: false);
  try {
    final s = store(db);
    final isLocalAfter = phase == 'local-after-commit';
    final isConfirmAfter = phase == 'confirm-after-commit';
    final before = s.pending();
    check(
      DurableAccess.snapshotLabel(db) == (isLocalAfter ? 'NEW' : 'svc'),
      'wrong recovered view at $phase',
    );
    if (isConfirmAfter) {
      check(before.isEmpty, 'acknowledged operation returned');
    } else {
      check(
        before.length == 1 &&
            before.single.value == (isLocalAfter ? 'NEW' : 'OLD') &&
            before.single.stamp.editedAtMs == (isLocalAfter ? 20 : 10),
        'wrong recovered pending edit at $phase',
      );
    }
    if (phase != 'local-before-commit') {
      final transport = _Transport();
      await WorkspaceSyncPump(s, transport, admitted: (_) => true).nudge();
      check(
        transport.submits == (isConfirmAfter ? 0 : 1) && s.pending().isEmpty,
        'wrong replay/ack behavior at $phase',
      );
    }
  } finally {
    db.close();
  }
}

Future<void> cycle(String phase) async {
  final dir = Directory.systemTemp.createTempSync('otpanda-crash-diagnostic-');
  final path = '${dir.path}${Platform.pathSeparator}db';
  Process? process;
  var reaped = false;
  try {
    seed(path);
    final started = Stopwatch()..start();
    process = await Process.start(Platform.resolvedExecutable, [
      'child',
      path,
      phase,
    ]);
    final p = process;
    final exitCode = p.exitCode;
    final stderrText = p.stderr.transform(utf8.decoder).join();
    final stdoutDone = Completer<void>();
    final ready = Completer<void>();
    final lines = <String>[];
    p.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            lines.add(line);
            if (line == 'READY $phase ${p.pid}' && !ready.isCompleted) {
              ready.complete();
            }
          },
          onError: stdoutDone.completeError,
          onDone: () {
            if (!stdoutDone.isCompleted) stdoutDone.complete();
          },
        );
    stdout.writeln(
      '$phase spawned pid=${p.pid} ms=${started.elapsedMilliseconds}',
    );
    if (phase == 'control') {
      final code = await exitCode.timeout(timeout);
      reaped = true;
      await stdoutDone.future.timeout(timeout);
      check(
        code == 0 &&
            lines.length == 1 &&
            lines.single == 'CONTROL_OK' &&
            (await stderrText.timeout(timeout)).isEmpty,
        'control child could not start/open/close the DB, code=$code',
      );
    } else {
      await Future.any<void>([
        ready.future,
        exitCode.then((code) {
          if (!ready.isCompleted) {
            throw StateError('child exited before phase marker: $code');
          }
        }),
      ]).timeout(timeout);
      check(
        ready.isCompleted && lines.length == 1,
        'missing exact phase marker',
      );
      stdout.writeln('$phase ready ms=${started.elapsedMilliseconds}');
      final signal = Platform.isWindows
          ? ProcessSignal.sigterm
          : ProcessSignal.sigkill;
      check(p.kill(signal), 'OS refused to terminate ready child');
      final code = await exitCode.timeout(timeout);
      reaped = true;
      await stdoutDone.future.timeout(timeout);
      check(
        lines.length == 1 && (await stderrText.timeout(timeout)).isEmpty,
        'child returned instead of dying at the phase',
      );
      check(
        Platform.isWindows
            ? code != 0 && ![64, 65, 66, 70].contains(code)
            : code == -9,
        'unexpected killed-child exit: $code',
      );
      stdout.writeln(
        '$phase terminated and reaped code=$code ms=${started.elapsedMilliseconds}',
      );
      await verify(path, phase).timeout(timeout);
      stdout.writeln("$phase recovered state and replay checks OK");
    }
  } finally {
    if (process != null && !reaped) {
      process.kill(
        Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
      );
      await process.exitCode.timeout(timeout);
    }
    // Strict cleanup: do not retry/hide an open handle and do not delete before
    // the exact child is reaped. A cleanup error independently fails the run.
    dir.deleteSync(recursive: true);
    check(!dir.existsSync(), 'fixture directory was not removed');
    stdout.writeln('$phase cleanup OK');
  }
}

Future<void> main(List<String> args) async {
  if (args.length == 3 &&
      args[0] == 'child' &&
      (phases.contains(args[2]) || args[2] == 'control')) {
    try {
      child(args[1], args[2]);
    } catch (error, stack) {
      stderr.writeln('$error\n$stack');
      exit(70);
    }
    return;
  }
  check(args.isEmpty, 'invalid diagnostic arguments');
  for (final phase in ['control', ...phases]) {
    await cycle(phase);
  }
}
