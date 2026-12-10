import 'dart:typed_data';

import 'avatar_cache_stub.dart'
    if (dart.library.io) 'avatar_cache_io.dart'
    as impl;

/// A cached profile photo. Keyed by the source URL hash, so a changed
/// picture address is a new entry; [savedAtMs] drives the freshness TTL.
typedef CachedAvatar = ({Uint8List bytes, int savedAtMs});

/// Disk-persistent photo bytes for offline display. Null on the web, where
/// there is no offline target.
abstract interface class AvatarStore {
  Future<CachedAvatar?> read(String key);
  Future<void> write(String key, Uint8List bytes);
}

/// Bytes older than this are refreshed from the network when it answers; a
/// failed refresh still shows the stale copy.
const avatarRefreshAfterMs = 24 * 3600 * 1000;

AvatarStore? createAvatarStore() => impl.createAvatarStore();
