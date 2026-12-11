import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Key, Size, SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_app.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_bridge.dart';
import 'package:otpanda_client/native/native_passkey.dart';
import 'package:otpanda_client/native/native_session.dart';
import 'package:otpanda_client/session_contract.dart';

class _Ks implements NativeKeystore {
  @override
  Future<Uint8List> ensureKey() async =>
      Uint8List.fromList([4, ...List.filled(64, 1)]);
  @override
  Future<Uint8List> beginNewKey() => ensureKey();
  @override
  Future<void> commitNewKey() async {}
  @override
  Future<void> discardNewKey() async {}
  @override
  Future<bool> hasPendingKey() async => false;
  @override
  Future<Uint8List> signDer(Uint8List m, {bool pending = false}) async =>
      Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
  @override
  Future<void> deleteKey() async {}
}

class _St implements NativeSecureStore {
  String? id;
  @override
  Future<String?> readDeviceId() async => id;
  @override
  Future<void> writeDeviceId(String v) async => id = v;
  @override
  Future<void> clear() async => id = null;
}

class _Br implements BrowserHandoff {
  int runs = 0;
  Uri? last;
  @override
  Future<Uri?> run(Uri u) async {
    runs++;
    last = u;
    return null;
  }
}

class _GTok implements GoogleIdTokenSource {
  @override
  bool get available => true;
  @override
  Future<String?> idToken({required String nonce}) async => 'IDTOK';
}

void main() {
  for (final (server, device) in [(true, true), (false, true), (true, false)]) {
    testWidgets('protected Google passkey capability $server/$device', (
      t,
    ) async {
      final calls = <String>[];
      var approved = false;
      const prefix = '/auth/native/google/verify/';
      final pending = 'otpda_${'B' * 55}';
      final provider = _VerifyPasskey();
      final c = NativeSessionController(
        NativeAuth(
          post: (path, body) async {
            calls.add(path);
            if (path.startsWith(prefix) && !path.endsWith('wait-ticket')) {
              expect(body['pending'], pending);
              expect(body['renewal_key'], isA<String>());
            }
            Map<String, dynamic>? value = switch (path) {
              '/auth/native/google/begin' => {'nonce': 'N'},
              '/auth/native/google/complete' => {
                'status': 'verification_required',
                'pending': pending,
                'expires_at': DateTime.now().millisecondsSinceEpoch + 300000,
                if (server) 'passkey_available': true,
              },
              '${prefix}status' => {
                'status': approved ? 'approved' : 'waiting',
                'number': '42',
              },
              '${prefix}passkey-begin' => {
                'token': 'synthetic-token',
                'expires_at': DateTime.now().millisecondsSinceEpoch + 120000,
                'options': {
                  'rpId': 'otpanda.github.io',
                  'userVerification': 'required',
                  'challenge': 'A' * 43,
                  'allowCredentials': [
                    {'id': 'syntheticCredential'},
                  ],
                },
              },
              '${prefix}passkey-finish' => {'status': 'approved'},
              '${prefix}complete' => {
                'device_id': 'DEV',
                'access': 'access',
                'access_expires_at': 9999999999999,
              },
              _ => null,
            };
            if (path == '${prefix}passkey-finish') {
              expect(body['token'], 'synthetic-token');
              expect(body['response'], isA<Map>());
              approved = true;
            }
            return (status: value == null ? 404 : 200, body: value);
          },
          keystore: _Ks(),
          store: _St(),
          browser: _Br(),
          google: _GTok(),
          apiOrigin: 'https://api.example',
          launchUrl: (c, s) => Uri.parse('https://x/'),
        ),
      );
      addTearDown(c.dispose);
      final bridge = NativeSessionBridge(
        c,
        (m, p, {body, query, required bearer}) async =>
            const SessionResponse(401, '{}'),
        googleAvailable: true,
        passkeys: device ? provider : null,
      );
      t.view.physicalSize = const Size(390, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        NativeApp(
          controller: c,
          googleAvailable: true,
          authBridge: bridge,
          signedInBuilder: (_) => const SizedBox(key: Key('verified-codes')),
        ),
      );
      await t.pumpAndSettle();
      await c.signInWithGoogle(remember: true);
      await t.pumpAndSettle();
      await bridge.protectionContinue('check');
      await t.pumpAndSettle();
      expect(find.text('Verify this device.'), findsOneWidget);
      expect(find.text('42'), findsOneWidget);
      expect(find.text('I approved on another device'), findsOneWidget);
      expect(
        find.text('Verify with passkey'),
        server && device ? findsOneWidget : findsNothing,
      );
      if (server && device) {
        // The first OS dismissal is silent and preserves the pending attempt.
        await t.tap(find.text('Verify with passkey'));
        await t.pumpAndSettle();
        expect(find.text('Verify with passkey'), findsOneWidget);
        expect(find.byKey(const Key('native-error')), findsNothing);
        expect(calls.where((p) => p == '${prefix}passkey-finish'), isEmpty);
        provider.cancel = false;
        await t.tap(find.text('Verify with passkey'));
        await t.pumpAndSettle();
        expect(c.phase, NativeSessionPhase.signedIn);
        expect(find.byKey(const Key('verified-codes')), findsOneWidget);
        expect(
          calls.where((p) => p == '${prefix}passkey-finish'),
          hasLength(1),
        );
        expect(calls.where((p) => p == '${prefix}complete'), hasLength(1));
      }
      await t.pumpWidget(const SizedBox());
    });
  }
}

class _VerifyPasskey implements PasskeyAssertionSource {
  bool cancel = true;
  @override
  bool get available => true;
  @override
  Future<String?> get(String requestJson) async {
    expect(requestJson, contains('syntheticCredential'));
    return cancel
        ? null
        : '{"id":"syntheticCredential","rawId":"syntheticCredential","type":"public-key","response":{"clientDataJSON":"synthetic","authenticatorData":"synthetic","signature":"synthetic"}}';
  }
}
