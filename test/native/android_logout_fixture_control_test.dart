import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../integration_test/support/android_logout_fixture_control.dart';

void main() {
  test(
    'fixture success needs no Flutter guard in background app callback',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        await req.drain<void>();
        req.response.headers.contentType = ContentType.json;
        req.response.write('{"assertion":{"kind":"synthetic"}}');
        await req.response.close();
      });
      final origin = 'http://127.0.0.1:${server.port}';
      final entered = Completer<void>();
      final done = Completer<void>();
      final held = TestAsyncUtils.guard(() {
        entered.complete();
        return done.future;
      });
      await entered.future;
      Object? guardError;
      late Map<String, dynamic> result;
      try {
        try {
          // Positive control for the old code: even an HTTP 200 equality throws
          // from a background callback while another Flutter API is guarded.
          expect(200, 200);
        } catch (error) {
          guardError = error;
        }
        result = await logoutFixtureControl(
          origin,
          'POST',
          'logout-assertion',
          {'challenge': 'synthetic'},
        );
      } finally {
        done.complete();
        await held;
      }
      expect(guardError, isA<FlutterError>());
      expect(guardError.toString(), contains('Guarded function conflict'));
      expect(result['assertion'], {'kind': 'synthetic'});
    },
  );

  test(
    'control ignores a POST 303 and rejects a non-object response',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var otherRequests = 0;
      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/__harness/redirect') {
          req.response.statusCode = 303;
          req.response.headers.set(HttpHeaders.locationHeader, '/must-not-run');
        } else if (req.uri.path == '/__harness/bad-shape') {
          req.response.write('[]');
        } else {
          otherRequests++;
        }
        await req.response.close();
      });
      final origin = 'http://127.0.0.1:${server.port}';
      await expectLater(
        logoutFixtureControl(origin, 'POST', 'redirect', {}),
        throwsA(isA<HttpException>()),
      );
      await expectLater(
        logoutFixtureControl(origin, 'GET', 'bad-shape'),
        throwsFormatException,
      );
      expect(otherRequests, 0);
    },
  );
}
