
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/native/native_root_io.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_session.dart';
import 'package:otpanda_client/session_contract.dart';

import 'native_auth_test.dart' show FakeKeystore, FakeBrowser, FakeGoogle;
import 'native_phone_watch_test.dart' show Socket;

class Store implements NativeSecureStore {
  String? id;
  @override
  Future<String?> readDeviceId() async => id;
  @override
  Future<void> writeDeviceId(String x) async {
    id = x;
  }

  @override
  Future<void> clear() async {
    id = null;
  }
}

void main() {
  for (final failClear in [false, true]) {
    testWidgets(
      'actual Android root phone adoption postcommit cleanup failure=$failClear',
      (t) async {
        final store = Store(),
            key = FakeKeystore()
              ..der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
        final point = Uint8List.fromList([
          4,
          ...List.filled(32, 1),
          ...List.filled(32, 2),
        ]);
        const id = 'abcdefghijkl';
        final now = DateTime.now().millisecondsSinceEpoch;
        var state = 'pending', claims = 0, adopts = 0, renews = 0;
        String? record;
        Socket? socket;
        final controller = NativeSessionController(
          NativeAuth(
            keystore: key,
            store: store,
            browser: FakeBrowser(),
            google: FakeGoogle(),
            apiOrigin: 'https://api.test',
            launchUrl: (challenge, state) =>
                Uri.parse('https://otpanda.github.io/app/'),
            post: (p, b) async {
              if (p.endsWith('/challenge')) {
                return (
                  status: 200,
                  body: {
                    'device_id': id,
                    'nonce': 'n',
                    'expires_at': now + 10000,
                  },
                );
              }
              if (p.endsWith('/renew')) {
                renews++;
                return (
                  status: 200,
                  body: {
                    'device_id': id,
                    'access': 'otpda_${'B' * 55}',
                    'access_expires_at': now + 900000,
                  },
                );
              }
              throw StateError(p);
            },
          ),
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        for (final name in ['app.otpanda/google', 'app.otpanda/passkey']) {
          messenger.setMockMethodCallHandler(
            MethodChannel(name),
            (c) async => false,
          );
        }
        messenger.setMockMethodCallHandler(
          const MethodChannel('app.otpanda/app-lock'),
          (c) async => false,
        );
        messenger.setMockMethodCallHandler(
          const MethodChannel('app.otpanda/lock-recovery'),
          (c) async => null,
        );
        messenger.setMockMethodCallHandler(
          const MethodChannel('app.otpanda/native'),
          (c) async {
            switch (c.method) {
              case 'phonePendingRead':
                return record;
              case 'phonePendingWrite':
                record = (c.arguments as Map)['value'];
                return null;
              case 'phonePendingClear':
                record = null;
                return null;
              case 'phoneRequestBegin':
              case 'phonePendingKey':
                return point;
              case 'phoneRequestSign':
                return key.der;
              case 'phoneRequestAdopt':
                final args = c.arguments as Map;
                expect(args['id'], id);
                expect(args['public'], point);
                adopts++;
                store.id = id;
                if (failClear) {
                  throw PlatformException(code: 'injected_after_commit');
                }
                record = null;
                return null;
              default:
                return false;
            }
          },
        );
        await t.pumpWidget(
          buildAndroidNativeRootForTest(
            session: controller,
            request: (m, p, {body, query, required bearer}) async =>
                const SessionResponse(503, '{}'),
            phoneConnect: (p) async => socket = Socket(),
            phonePost: (p, b) async {
              if (p.endsWith('/time')) return (status: 200, body: {'serverNow': now});
              if (p.endsWith('/begin')) {
                return (
                  status: 200,
                  body: {
                    'requestId': id,
                    'rendezvous': 'otpda_${'A' * 55}',
                    'expiresAt': now + 500000,
                  },
                );
              }
              if (p.endsWith('/status')) {
                return (
                  status: 200,
                  body: {'status': state, 'expiresAt': now + 500000},
                );
              }
              if (p.endsWith('/answer')) {
                return (
                  status: 200,
                  body: {'number': '123456', 'expiresAt': now + 500000},
                );
              }
              if (p.endsWith('/wait-ticket')) {
                return (
                  status: 200,
                  body: {
                    'ticket': 'ps1.${'A' * 16}.${'B' * 43}',
                    'expiresAt': now + 10000,
                  },
                );
              }
              if (p.endsWith('/claim')) {
                claims++;
                return (
                  status: 200,
                  body: {
                    'outcome': 'claimed',
                    'kind': 'android',
                    'deviceId': id,
                    'access': 'otpda_${'B' * 55}',
                    'accessExpiresAt': now + 900000,
                  },
                );
              }
              throw StateError(p);
            },
          ),
        );
        await t.pumpAndSettle();
        expect(controller.phase, NativeSessionPhase.signedOut);
        await t.tap(find.text('Sign in with your phone'));
        await t.pumpAndSettle();
        expect(
          socket,
          isNotNull,
          reason:
              'record=$record texts=${t.widgetList<Text>(find.byType(Text)).map((x) => x.data).join('|')}',
        );
        expect(record, isNotNull);
        state = 'approved';
        socket!.frames.add('{"v":1,"t":"changed"}');
        for (var i = 0; i < 25; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(controller.phase, NativeSessionPhase.signedIn);
        expect(controller.session?.deviceId, id);
        expect(controller.identityEpoch, greaterThan(0));
        expect(claims, 1);
        expect(adopts, 1);
        expect(renews, failClear ? 1 : 0);
        await t.pumpWidget(const SizedBox());
        for (var i = 0; i < 5; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        controller.dispose();
      },
    );
  }
}
