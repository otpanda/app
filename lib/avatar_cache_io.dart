import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../avatar_cache.dart';

AvatarStore? createAvatarStore({Future<Directory> Function()? directory}) =>
    _FileAvatarStore(directory ?? getApplicationSupportDirectory);

/// One small JSON file per source URL hash in the app support directory.
/// Writes go through a temp file so a crash cannot leave half a photo.
final class _FileAvatarStore implements AvatarStore {
  _FileAvatarStore(this._directory);

  final Future<Directory> Function() _directory;
  static const _prefix = 'avatar-';

  Future<File> _file(String key) async {
    final dir = await _directory();
    await dir.create(recursive: true);
    return File('${dir.path}${Platform.pathSeparator}$_prefix$key.json');
  }

  @override
  Future<CachedAvatar?> read(String key) async {
    try {
      final f = await _file(key);
      if (!await f.exists()) return null;
      final v = jsonDecode(await f.readAsString());
      if (v is! Map<String, dynamic>) return null;
      final at = v['savedAt'], bytes = v['bytes'];
      if (at is! int || at < 0 || bytes is! String) return null;
      return (bytes: base64Decode(bytes), savedAtMs: at);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String key, Uint8List bytes) async {
    try {
      final f = await _file(key);
      final temp = File('${f.path}.tmp');
      await temp.writeAsString(
        jsonEncode({
          'savedAt': DateTime.now().millisecondsSinceEpoch,
          'bytes': base64Encode(bytes),
        }),
        flush: true,
      );
      try {
        await temp.rename(f.path);
      } catch (_) {
        try {
          await temp.delete();
        } catch (_) {}
        rethrow;
      }
      // Old addresses are dead weight: keep only the entry just written.
      await for (final e in f.parent.list()) {
        if (e is File &&
            e.path != f.path &&
            e.uri.pathSegments.last.startsWith(_prefix)) {
          try {
            await e.delete();
          } catch (_) {}
        }
      }
    } catch (_) {
      // A cache write failure only means the next offline launch refetches.
    }
  }
}
