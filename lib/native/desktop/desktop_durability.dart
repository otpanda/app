import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _OpenC = Int32 Function(Pointer<Utf8>, Int32);
typedef _OpenD = int Function(Pointer<Utf8>, int);
typedef _FsyncC = Int32 Function(Int32);
typedef _FsyncD = int Function(int);
typedef _FcntlC = Int32 Function(Int32, Int32, Int32);
typedef _FcntlD = int Function(int, int, int);
typedef _ChmodC = Int32 Function(Pointer<Utf8>, Uint32);
typedef _ChmodD = int Function(Pointer<Utf8>, int);
typedef _MoveC = Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32);
typedef _MoveD = int Function(Pointer<Utf16>, Pointer<Utf16>, int);

/// Platform durability primitives Dart's dart:io does not expose: fsync of a
/// directory entry, F_FULLFSYNC on macOS, chmod, and a write-through rename on
/// Windows. Every call reports success as a bool; a false means "durability
/// not established" and callers must keep old keys instead of deleting them.
///
/// What this does NOT prove: that a physical power cut keeps the rename. Only
/// the OS call returning success is observed here.
class Durability {
  Durability._();
  static final Durability instance = Durability._();

  late final DynamicLibrary _libc = DynamicLibrary.process();
  late final _OpenD _open = _libc.lookupFunction<_OpenC, _OpenD>('open');
  late final _FsyncD _fsync = _libc.lookupFunction<_FsyncC, _FsyncD>('fsync');
  late final _FsyncD _close = _libc.lookupFunction<_FsyncC, _FsyncD>('close');
  late final _FcntlD _fcntl = _libc.lookupFunction<_FcntlC, _FcntlD>('fcntl');
  late final _ChmodD _chmod = _libc.lookupFunction<_ChmodC, _ChmodD>('chmod');
  late final _MoveD _move = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<_MoveC, _MoveD>('MoveFileExW');

  /// fsync [path] (a file or a directory). On macOS uses F_FULLFSYNC (51),
  /// which asks the drive to flush its cache; plain fsync does not on macOS.
  bool syncPath(String path) {
    if (Platform.isWindows) return true; // see renameDurable
    try {
      final p = path.toNativeUtf8();
      try {
        final fd = _open(p, 0); // O_RDONLY, also valid on directories
        if (fd < 0) return false;
        try {
          var ok = _fsync(fd) == 0;
          if (Platform.isMacOS) ok = _fcntl(fd, 51, 0) == 0 && ok;
          return ok;
        } finally {
          _close(fd);
        }
      } finally {
        calloc.free(p);
      }
    } catch (_) {
      return false;
    }
  }

  /// Owner-only permissions on POSIX. Windows relies on the inherited
  /// per-user %LOCALAPPDATA% ACL; no ACL is set here.
  bool chmod(String path, int mode) {
    if (Platform.isWindows) return true;
    try {
      final p = path.toNativeUtf8();
      try {
        return _chmod(p, mode) == 0;
      } finally {
        calloc.free(p);
      }
    } catch (_) {
      return false;
    }
  }

  /// Replace [to] with [from]. On Windows uses MOVEFILE_REPLACE_EXISTING |
  /// MOVEFILE_WRITE_THROUGH (the call returns after the move is flushed).
  /// Elsewhere File.rename (atomic) and the caller syncs the directory.
  Future<void> rename(File from, String to) async {
    if (!Platform.isWindows) {
      await from.rename(to);
      return;
    }
    final a = from.path.toNativeUtf16();
    final b = to.toNativeUtf16();
    try {
      if (_move(a, b, 0x1 | 0x8) == 0) {
        throw const FileSystemException('MoveFileExW failed');
      }
    } finally {
      calloc.free(a);
      calloc.free(b);
    }
  }
}
