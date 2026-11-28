import 'dart:convert';

/// Exact sealed-export request shapes. This gate is not authorization, the
/// server independently authenticates owner, device, generation and the fresh
/// user-verifying passkey bound to the frozen set and the ephemeral key. It is
/// deliberately separate from the import allow-list: a path or body shape that
/// is valid for import is never valid here, and the reverse.
const exportMaxEntries = 200;
const _maxBody = 32768;
final _id = RegExp(r'^[A-Za-z0-9._-]{1,256}$');
final _version = RegExp(r'^[0-9a-f]{64}$');
final _b64url = RegExp(r'^[A-Za-z0-9_-]+$');

bool exportRequestAllowed(String path, Map<String, dynamic> body) {
  final keys = body.keys.toSet();
  bool exact(Set<String> a, [Set<String>? b]) =>
      (keys.length == a.length && keys.containsAll(a)) ||
      (b != null && keys.length == b.length && keys.containsAll(b));
  bool key(Object? v) =>
      v is String && v.length == 87 && _b64url.hasMatch(v); // 65 bytes
  try {
    switch (path) {
      case '/v1/manage/totp/export-list':
        if (!exact({}, {'after'}) ||
            (body.containsKey('after') &&
                (body['after'] is! String || !_id.hasMatch(body['after'])))) {
          return false;
        }
      case '/v1/manage/totp/export-begin':
        if (!exact({'ephemeralKey'}, {'ephemeralKey', 'entryIds'})) {
          return false;
        }
        if (!key(body['ephemeralKey'])) return false;
        if (body.containsKey('entryIds')) {
          final ids = body['entryIds'];
          if (ids is! List ||
              ids.isEmpty ||
              ids.length > exportMaxEntries ||
              ids.any((x) => x is! String || !_id.hasMatch(x)) ||
              ids.toSet().length != ids.length) {
            return false;
          }
        }
      case '/v1/manage/totp/export-finish':
        if (!exact({'ephemeralKey', 'entries', 'token', 'response'})) {
          return false;
        }
        final e = body['entries'];
        if (!key(body['ephemeralKey']) ||
            body['token'] is! String ||
            body['response'] is! Map ||
            e is! List ||
            e.isEmpty ||
            e.length > exportMaxEntries) {
          return false;
        }
        String? last;
        for (final x in e) {
          if (x is! Map ||
              x.length != 2 ||
              x['entryId'] is! String ||
              !_id.hasMatch(x['entryId'] as String) ||
              x['version'] is! String ||
              !_version.hasMatch(x['version'] as String)) {
            return false;
          }
          final id = x['entryId'] as String;
          if (last != null && last.compareTo(id) >= 0) return false;
          last = id;
        }
      default:
        return false;
    }
    return utf8.encode(jsonEncode(body)).length <= _maxBody;
  } catch (_) {
    return false;
  }
}

/// Worst-case bytes of the finish body that are not per-entry: key (87), token
/// (61), a generous WebAuthn assertion, JSON punctuation.
const _finishFixedReserve = 2200;

/// Largest number of the given ids one export can carry: at most
/// [exportMaxEntries] and small enough that the finish body (the larger of the
/// two requests, `{"entryId":"..","version":"<64>"},` per entry) stays under
/// the 32 KiB request cap. Measured against the real API shapes: 200 ids of
/// 36 characters need about 26.8 KB, 200 of 64 need 32.4 KB.
int exportSelectionCapacity(Iterable<String> ids) {
  var bytes = _finishFixedReserve, n = 0;
  for (final id in ids) {
    final next = bytes + 92 + id.length;
    if (n >= exportMaxEntries || next > _maxBody) break;
    bytes = next;
    n++;
  }
  return n;
}
