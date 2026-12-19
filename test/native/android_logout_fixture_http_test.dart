import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/android_logout_fixture_http.dart';

void main() {
  test(
    'fixture auth and bearer stay on one loopback origin without redirects',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final paths = <String>[];
      server.listen((req) async {
        paths.add(req.uri.path);
        expect(
          req.headers.value(HttpHeaders.contentTypeHeader),
          'application/json',
        );
        await req.drain<void>();
        req.response.statusCode = HttpStatus.temporaryRedirect;
        req.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${server.port}/not-followed',
        );
        await req.response.close();
      });
      final http = AndroidLogoutFixtureHttp('http://127.0.0.1:${server.port}');
      addTearDown(http.close);
      expect(
        (await http.auth('/auth/native/logout', {'test': true})).status,
        307,
      );
      expect(
        (await http.bearer(
          'POST',
          '/v1/test',
          bearer: 'synthetic',
          body: '{}',
        )).status,
        307,
      );
      expect(paths, ['/auth/native/logout', '/v1/test']);
      for (final route in [
        'https://example.test',
        '//example.test',
        '/#not-a-route',
        '/\\elsewhere',
      ]) {
        expect(() => http.auth(route, {}), throwsArgumentError);
      }
    },
  );

  test('fixture refuses an absent or ambiguous origin', () {
    for (final raw in [
      '',
      'http://127.0.0.1',
      'https://127.0.0.1:8787',
      'http://localhost:8787',
      'http://127.0.0.1:8787?x=1',
      'http://127.0.0.1:8787/a',
      'http://placeholder@127.0.0.1:8787',
    ]) {
      expect(
        () => AndroidLogoutFixtureHttp.requireLoopback(raw),
        throwsArgumentError,
      );
    }
  });
}
