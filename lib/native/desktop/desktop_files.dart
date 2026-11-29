import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../import_recovery_journal.dart';
import '../native_auth.dart';
import 'desktop_custody.dart';
import 'desktop_durability.dart';

/// A small JSON cell in a per-user directory. Writers take an exclusive OS file
/// lock (works across processes on Linux, macOS and Windows), write a temp
/// file, flush it, then rename over the target. Readers also take the lock, so
/// they never see a partial file. A leftover temp file is ignored.
///
/// Durability: after the rename the target file and its directory are
/// fsynced (F_FULLFSYNC on macOS; write-through MoveFileExW on Windows). [sync]
/// repeats that barrier and says whether it succeeded. Callers delete keys
/// only after a true [sync]. Only the OS call results are observed here: a
/// real power cut was not tested. Files are 0600 and the directory 0700 on
/// POSIX; Windows relies on the inherited per-user AppData ACL.
/// Owner-only mode on POSIX (0600 file, 0700 directory). Fails closed: a
/// chmod the OS refuses throws, and nothing is written.
void _private(String path, [int mode = 384]) {
  if (!Durability.instance.chmod(path, mode)) {
    throw const NativeAuthException('custody_permissions');
  }
}

class FileStateCell implements DesktopStateCell {
  FileStateCell(this.dir, this.name);
  final Directory dir;
  final String name;

  @override
  Future<bool> sync() => _exclusive(_sync);

  Future<bool> _sync() async {
    await dir.create(recursive: true);
    _private(dir.path, 448);
    final lock = await File('${dir.path}/$name.lock')
        .open(mode: FileMode.append);
    try {
      _private('${dir.path}/$name.lock');
      await lock.lock(FileLock.blockingExclusive);
      final f = File('${dir.path}/$name');
      if (!await f.exists()) {
        return Durability.instance.syncPath(dir.path, isDir: true);
      }
      return Durability.instance.syncPath(f.path) &&
          Durability.instance.syncPath(dir.path, isDir: true);
    } finally {
      try {
        await lock.unlock();
      } catch (_) {}
      await lock.close();
    }
  }

  /// POSIX record locks are per process, so two cells on one path inside this
  /// process would not exclude each other. This chain does, per file path.
  static final Map<String, Future<void>> _chains = {};

  Future<T> _exclusive<T>(Future<T> Function() f) {
    final key = '${dir.absolute.path}/$name';
    final prev = _chains[key] ?? Future<void>.value();
    final run = prev.then((_) => f());
    final tail = run.then<void>((_) {}, onError: (_) {});
    _chains[key] = tail;
    tail.then((_) {
      if (identical(_chains[key], tail)) _chains.remove(key);
    });
    return run;
  }

  @override
  Future<R> transact<R>(
    FutureOr<({String? next, R result})> Function(String? current) f,
  ) => _exclusive(() => _transact(f));

  /// Removes temp files a crashed writer left behind. Only called under the
  /// lock, so a live writer's temp file is never touched.
  Future<void> _sweepTemp() async {
    await for (final e in dir.list()) {
      final base = e.uri.pathSegments.last;
      if (e is File && base.startsWith('$name.tmp')) {
        try {
          await e.delete();
        } catch (_) {}
      }
    }
  }

  Future<R> _transact<R>(
    FutureOr<({String? next, R result})> Function(String? current) f,
  ) async {
    await dir.create(recursive: true);
    _private(dir.path, 448);
    final lockFile = File('${dir.path}/$name.lock');
    if (!await lockFile.exists()) await lockFile.create();
    _private(lockFile.path);
    final lock = await lockFile.open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
      await _sweepTemp();
      final file = File('${dir.path}/$name');
      if (await file.exists()) _private(file.path);
      final current = await file.exists() ? await file.readAsString() : null;
      final out = await f(current);
      final next = out.next;
      if (next != null) {
        final tmp = File(
          '${dir.path}/$name.tmp${Random.secure().nextInt(1 << 30)}',
        );
        await tmp.create(exclusive: true);
        _private(tmp.path); // 0600 BEFORE any content is written
        final raf = await tmp.open(mode: FileMode.write);
        try {
          await raf.writeString(next);
          await raf.flush();
        } finally {
          await raf.close();
        }
        await Durability.instance.rename(tmp, file.path);
        // Best effort here; key deletion re-runs and requires sync().
        Durability.instance.syncPath(file.path);
        Durability.instance.syncPath(dir.path, isDir: true);
      }
      return out.result;
    } finally {
      try {
        await lock.unlock();
      } catch (_) {}
      await lock.close();
    }
  }
}

/// Durable import journal with the same compare-and-set rules as the Android
/// one. Holds only seed-free recovery metadata (see [ImportAttempt]). An
/// unreadable record throws and is never treated as absent.
class FileImportJournal implements ImportJournal {
  FileImportJournal(this.cell);
  final DesktopStateCell cell;

  ImportAttempt? _parse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final r = ImportAttempt.decode(raw);
    if (r == null) {
      throw const FormatException('Import recovery metadata unavailable');
    }
    return r;
  }

  @override
  Future<ImportAttempt?> read() =>
      cell.transact((raw) => (next: null, result: _parse(raw)));

  @override
  Future<bool> claim(ImportAttempt value) => cell.transact((raw) {
    if (_parse(raw) != null) return (next: null, result: false);
    return (next: value.encode(), result: true);
  });

  @override
  Future<bool> replace(ImportAttempt expected, ImportAttempt terminal) =>
      cell.transact((raw) {
        final cur = _parse(raw);
        if (cur == null || cur.encode() != expected.encode()) {
          return (next: null, result: false);
        }
        return (next: terminal.encode(), result: true);
      });

  @override
  Future<bool> clear(ImportAttempt expected) => cell.transact((raw) {
    final cur = _parse(raw);
    if (cur == null || cur.encode() != expected.encode()) {
      return (next: null, result: false);
    }
    return (next: '', result: true);
  });
}

/// Atomic file helper shared by vaults that keep OS-encrypted blobs on disk.
Future<void> writeFileAtomic(File target, List<int> bytes) async {
  await target.parent.create(recursive: true);
  _private(target.parent.path, 448);
  final tmp = File('${target.path}.tmp${Random.secure().nextInt(1 << 30)}');
  await tmp.create(exclusive: true);
  _private(tmp.path); // 0600 before any content
  final raf = await tmp.open(mode: FileMode.write);
  try {
    await raf.writeFrom(bytes);
    await raf.flush();
  } finally {
    await raf.close();
  }
  await Durability.instance.rename(tmp, target.path);
  Durability.instance.syncPath(target.path);
  Durability.instance.syncPath(target.parent.path, isDir: true);
}

String encodeForName(String s) =>
    base64Url.encode(utf8.encode(s)).replaceAll('=', '');
