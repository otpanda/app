import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../profile_cache.dart';

/// Persistent per-install identity cache (email, display name, picture
/// source) so the settings header survives offline launches. Unlike the web
/// bridge's per-sign-in storage it keeps the record across sessions of the
/// same owner and is cleared on explicit sign-out. Reads match on the owner
/// alone: an empty owner reads whatever is stored, a different owner misses.
final class NativeProfileCache
    implements ProfileCacheBridge, ProfileCacheAsyncRead {
  NativeProfileCache({Future<Directory> Function()? directory})
    : _directory = directory ?? getApplicationSupportDirectory {
    unawaited(_preload());
  }

  final Future<Directory> Function() _directory;
  static const _fileName = 'profile-identity-v1.json';

  Map<String, Object?>? _memory;
  Future<void>? _preloading;
  int _gen = 0;

  Future<File> _file() async {
    final dir = await _directory();
    await dir.create(recursive: true);
    return File('${dir.path}${Platform.pathSeparator}$_fileName');
  }

  Future<void> _preload() => _preloading ??= _readInto();

  Future<void> _readInto() async {
    final gen = _gen;
    try {
      final f = await _file();
      if (await f.exists()) {
        final v = jsonDecode(await f.readAsString());
        // A write or clear that landed during the read wins over the file.
        if (v is Map<String, dynamic> && gen == _gen && _memory == null) {
          _memory = v;
        }
      }
    } catch (_) {
      // A corrupt or unreadable file is just a cold cache.
    }
  }

  @override
  String profileRead(String ownerId, String sessionId) {
    final v = _memory;
    if (v == null) return '';
    if (ownerId.isNotEmpty && v['ownerId'] != ownerId) return '';
    return jsonEncode({
      'email': v['email'],
      if (v['picture'] != null) 'picture': v['picture'],
      if (v['name'] != null) 'name': v['name'],
      'savedAt': v['savedAt'],
    });
  }

  @override
  Future<String> profileReadDeferred(String ownerId, String sessionId) async {
    await _preload();
    return profileRead(ownerId, sessionId);
  }

  @override
  void profileWrite(
    String ownerId,
    String sessionId,
    String email,
    String? picture, {
    String? name,
  }) {
    _gen++;
    _memory = {
      'ownerId': ownerId,
      'email': email,
      'picture': ?picture,
      'name': ?name,
      'savedAt': DateTime.now().millisecondsSinceEpoch,
    };
    unawaited(_persist());
  }

  Future<void> _persist() async {
    final v = _memory;
    if (v == null) return;
    try {
      final f = await _file();
      final temp = File('${f.path}.tmp');
      await temp.writeAsString(jsonEncode(v), flush: true);
      try {
        await temp.rename(f.path);
      } catch (_) {
        try {
          await temp.delete();
        } catch (_) {}
        rethrow;
      }
    } catch (_) {
      // The in-memory copy still serves this run; the next write retries.
    }
  }

  @override
  void profileClear() {
    _gen++;
    _memory = null;
    unawaited(() async {
      try {
        final f = await _file();
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }());
  }

  /// No other tabs on native: the cache is never revoked from outside.
  @override
  bool get profileRevoked => false;

  @override
  void onProfileRevoked(void Function() listener) {}
}
