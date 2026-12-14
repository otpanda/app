import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'outbox_support.dart';

const _phaseBudget = Duration(seconds: 12);
const _cleanupBudget = Duration(seconds: 5);
ProcessSignal get _abruptStop =>
    Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill;

/// Compile once before any test DB exists. Restrict native hooks to the
/// workspace store's SQLCipher dependency; the root pubspec still selects
/// SQLCipher and the existing package config still pins the dependency graph.
Future<String> buildOutboxChild(String outputDirectory) async {
  final build = await Process.start(resolveDartExecutable(), [
    'build',
    'cli',
    '--root-package=sqlite3',
    '-t',
    'test/offline_totp/support/outbox_child.dart',
    '-o',
    outputDirectory,
  ]);
  final stdout = StringBuffer();
  final stderr = StringBuffer();
  int? code;
  final exit = build.exitCode.then<void>((value) {
    code = value;
  });
  final output = build.stdout
      .transform(const Utf8Decoder(allowMalformed: true))
      .listen(stdout.write);
  final errors = build.stderr
      .transform(const Utf8Decoder(allowMalformed: true))
      .listen(stderr.write);
  final done = Future.wait<Object?>([
    exit,
    output.asFuture<void>(),
    errors.asFuture<void>(),
  ]);
  try {
    await done.timeout(const Duration(seconds: 23));
  } on TimeoutException {
    if (code == null) build.kill(_abruptStop);
    await exit.timeout(_cleanupBudget, onTimeout: () {});
    // A descendant may still own a compiler output or inherit its pipes.
    // Close our readers, but leave the whole output directory untouched.
    await Future.wait([output.cancel(), errors.cancel()])
        .timeout(_cleanupBudget, onTimeout: () => []);
    throw StateError(
      'Outbox child build timed out; compiler exit=$code; '
      'stdout=$stdout; stderr=$stderr',
    );
  }
  if (code != 0) {
    throw StateError(
      'Outbox child build failed ($code); stdout=$stdout; stderr=$stderr',
    );
  }
  final exe = Platform.isWindows ? 'outbox_child.exe' : 'outbox_child';
  final path = [
    outputDirectory,
    'bundle',
    'bin',
    exe,
  ].join(Platform.pathSeparator);
  if (!File(path).existsSync()) throw StateError('Missing built child: $path');
  return path;
}

/// Require a witnessed phase and the OS exit from terminating that same PID.
/// The caller must not open or delete the DB if an exact child was not reaped.
Future<void> terminateOutboxAt(
  String executable,
  String path,
  String phase, {
  required void Function() onUnreaped,
  required void Function(String) log,
}) async {
  final started = Stopwatch()..start();
  final process = await Process.start(executable, [path, phase]);
  final expected = 'READY $phase ${process.pid}';
  final lines = <String>[];
  final errors = StringBuffer();
  final ready = Completer<void>();
  final out = process.stdout
      .transform(const Utf8Decoder(allowMalformed: true))
      .transform(const LineSplitter())
      .forEach((line) {
        lines.add(line);
        if (line == expected && !ready.isCompleted) ready.complete();
      });
  final err = process.stderr
      .transform(const Utf8Decoder(allowMalformed: true))
      .forEach(errors.write);
  int? code;
  final exited = process.exitCode.then((value) => code = value);
  final drained = Future.wait<void>([out, err]);
  // Observe pipe errors even if the phase check fails before draining.
  unawaited(drained.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
  try {
    await Future.any<void>([
      ready.future,
      exited.then((_) {
        if (!ready.isCompleted) throw StateError('Child exited before marker');
      }),
    ]).timeout(_phaseBudget);
    if (lines.length != 1 || code != null) {
      throw StateError('Child did not stop at the requested boundary');
    }
    log('$expected at ${started.elapsedMilliseconds} ms');
    if (!process.kill(_abruptStop)) throw StateError('OS refused termination');
    await exited.timeout(_cleanupBudget);
    await drained.timeout(_cleanupBudget);
    // Pinned Dart uses TerminateProcess(handle, -1) on Windows and reports
    // -signal on POSIX. A compile error or ordinary fixture exit cannot pass.
    if (code != (Platform.isWindows ? -1 : -9) ||
        lines.length != 1 ||
        errors.isNotEmpty) {
      throw StateError('Child did not die abruptly at the requested boundary');
    }
    log(
      '$phase pid=${process.pid} reaped exit=$code at ${started.elapsedMilliseconds} ms',
    );
  } catch (error, stack) {
    Object? cleanupError;
    try {
      if (code == null) {
        process.kill(_abruptStop);
        await exited.timeout(_cleanupBudget);
      }
      await drained.timeout(_cleanupBudget);
    } catch (error) {
      cleanupError = error;
      if (code == null) onUnreaped();
    }
    Error.throwWithStackTrace(
      StateError(
        'Outbox child $phase pid=${process.pid} after '
        '${started.elapsedMilliseconds}ms: $error; exit=$code; '
        'stdout=$lines; stderr=$errors'
        '${cleanupError == null ? '' : '; cleanup=$cleanupError'}',
      ),
      stack,
    );
  }
}
