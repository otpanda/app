import 'dart:io';

import 'android_adapters.dart';
import 'native_auth.dart';
import 'native_bridge.dart';

/// Installed disposable fixture transport, not a substitute for the emulator's
/// guest firewall. Every call binds to the same exact loopback origin.
final class AndroidLogoutFixtureHttp {
  AndroidLogoutFixtureHttp(String raw) : origin = requireLoopback(raw);
  final Uri origin;
  final _client = HttpClient()..findProxy = (_) => 'DIRECT';

  static Uri requireLoopback(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        !uri.hasPort ||
        uri.port < 1024 ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      throw ArgumentError('Invalid disposable Android fixture origin');
    }
    return uri.replace(path: '');
  }

  String _path(String path) {
    if (!path.startsWith('/') || path.startsWith('//') || path.contains('\\')) {
      throw ArgumentError('Invalid local fixture route');
    }
    final uri = origin.resolve(path);
    if (uri.origin != origin.origin || uri.hasFragment) {
      throw ArgumentError('Invalid local fixture route');
    }
    return path;
  }

  late final _auth = androidJsonPost(
    origin.origin,
    client: _client,
    followRedirects: false,
  );
  late final _bearer = androidBearerRequest(origin.origin, client: _client);
  late final _headers = androidHeaderRequest(origin.origin, client: _client);
  JsonPost get auth =>
      (path, body) => _auth(_path(path), body);
  BearerRequest get bearer =>
      (method, path, {body, query, required bearer}) => _bearer(
        method,
        _path(path),
        body: body,
        query: query,
        bearer: bearer,
      );
  HeaderRequest get withHeaders =>
      (method, path, {body, required bearer, required headers}) => _headers(
        method,
        _path(path),
        body: body,
        bearer: bearer,
        headers: headers,
      );

  void close() => _client.close(force: true);
}
