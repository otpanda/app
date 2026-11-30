import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sensitive_private_engine/native/native_auth.dart';
import 'package:sensitive_private_engine/native/native_session.dart';
import 'package:sensitive_private_engine/native/private_channel.dart';
import 'package:sensitive_private_engine/native/private_executor.dart';
import 'package:sensitive_private_engine/fakes.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'native engine bytes, close-before-replacement, retained Dart owner',
    (tester) async {
      final auth = NativeAuth(
        post: (path, body) async => path.endsWith('challenge')
            ? (
                status: 200,
                body: <String, dynamic>{
                  'device_id': 'device',
                  'nonce': 'a' * 43,
                  'expires_at': 9000,
                },
              )
            : (
                status: 200,
                body: <String, dynamic>{
                  'device_id': 'device',
                  'access': 'fixture-only',
                  'access_expires_at': 9999999999999,
                },
              ),
        keystore: Ks(),
        browser: Browser(),
        google: Google(),
        store: Store(),
        apiOrigin: 'https://api.invalid',
        launchUrl: (a, b) => Uri.parse('https://app.invalid'),
      );
      final controller = NativeSessionController(auth);
      await controller.start();
      var calls = 0, cancels = 0, refusals = 0;
      final late = Completer<StreamReply>();
      final networkFailures = <String>[];
      final channel = PrivateRecoveryChannel(controller, (p, b, r) {
        calls++;
        if (b != 'fixture-only') networkFailures.add('unexpected bearer');
        if (p.endsWith('session-context')) {
          final now = DateTime.now().millisecondsSinceEpoch;
          return NetworkCall(
            Future.value(
              StreamReply(
                200,
                Stream.value(
                  utf8.encode(
                    jsonEncode({
                      'ok': true,
                      'result': {
                        'version': 1,
                        'ownerId': 'owner',
                        'deviceId': 'device',
                        'generation': 0,
                        'clientKind': 'android',
                        'serverNow': now,
                        'accessExpiresAt': now + 120000,
                        'accessExpiresInMs': 120000,
                      },
                    }),
                  ),
                ),
              ),
            ),
            () {},
          );
        }
        if (r.length == 1 && r[0] == 8)
          return NetworkCall(Completer<StreamReply>().future, () {
            cancels++;
          });
        if (r.isNotEmpty && r[0] == 123) {
          refusals++;
          return NetworkCall(
            Future.value(
              StreamReply(refusals == 1 ? 401 : 403, Stream.value([1])),
            ),
            () {},
          );
        }
        if (r.length == 1 && r[0] == 4)
          return NetworkCall(late.future, () {
            cancels++;
          });
        if (r.length != 3 || r[0] != 1 || r[1] != 2 || r[2] != 3)
          networkFailures.add('unexpected byte body');
        return NetworkCall(
          Future.value(StreamReply(200, Stream.value([255, 1]))),
          () {
            cancels++;
          },
        );
      });
      const driver = MethodChannel('org.otpanda.qualify/driver');
      final result = await driver.invokeMethod<Map<dynamic, dynamic>>('run');
      expect(result!['state'], 'byte-roundtrip-replaced');
      expect(result['retiredWaitMs'], lessThan(5000));
      expect(result['destroyFenced'], true);
      expect(result['postCloseRefused'], true);
      print(
        'SENSITIVE_DISPOSE_OUTCOME=${result['disposeOutcome']} POST_CLOSE_REFUSED=${result['postCloseRefused']} TIMEOUT_MS=${result['timeoutMs']} MUTATIONS=$mutationAttempts REFUSALS=$refusals',
      );
      expect(networkFailures, isEmpty);
      expect(mutationAttempts, 0);
      expect(calls, 8);
      expect(refusals, 2);
      expect(result['timeoutMs'], greaterThanOrEqualTo(24000));
      expect(cancels, greaterThanOrEqualTo(1));
      late.complete(StreamReply(200, Stream.value([2])));
      await tester.pump();
      channel.close();
      controller.dispose();
      print(
        'SENSITIVE_PRIVATE_ENGINE_PASS bytes+retained-owner+pending-close+replacement; no custody',
      );
    },
  );
}
