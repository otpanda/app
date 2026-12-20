import 'dart:convert';
import 'dart:io';

import 'package:otpanda_client/native/android_logout_fixture_http.dart';

/// Uses ordinary response validation because app callbacks can run while the
/// widget tester is pumping in a different guarded zone. No test matcher
/// belongs inside those callbacks, including the fixture passkey source.
Future<Map<String, dynamic>> logoutFixtureControl(
  String rawOrigin,
  String method,
  String path, [
  Object? payload,
]) async {
  final origin = AndroidLogoutFixtureHttp.requireLoopback(rawOrigin);
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  try {
    final req = await client.openUrl(
      method,
      origin.replace(path: '/__harness/$path'),
    );
    req.followRedirects = false;
    req.maxRedirects = 0;
    if (payload != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(payload));
    }
    final response = await req.close();
    if (response.statusCode != 200) {
      await response.drain<void>();
      throw const HttpException('Unexpected disposable fixture response');
    }
    final text = await utf8.decoder.bind(response).join();
    final value = jsonDecode(text);
    if (value is! Map<String, dynamic>) {
      throw const FormatException('Invalid disposable fixture JSON shape');
    }
    return value;
  } finally {
    client.close(force: true);
  }
}
