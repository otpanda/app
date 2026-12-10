import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_bridge.dart';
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
  String? id = 'DEV';
  @override
  Future<String?> readDeviceId() async => id;
  @override
  Future<void> writeDeviceId(String v) async => id = v;
  @override
  Future<void> clear() async => id = null;
}

class _Br implements BrowserHandoff {
  @override
  Future<Uri?> run(Uri u) async => null;
}

class _G implements GoogleIdTokenSource {
  @override
  bool get available => false;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}

void main() {
  var now = DateTime.fromMillisecondsSinceEpoch(1000000);

  Future<NativeSessionController> signedIn() async {
    final c = NativeSessionController(
      NativeAuth(
        post: (p, b) async {
          if (p == '/auth/native/challenge') {
            return (
              status: 200,
              body: {'device_id': 'DEV', 'nonce': 'n', 'expires_at': 5},
            );
          }
          if (p == '/auth/native/renew') {
            return (
              status: 200,
              body: {
                'access': 'A1',
                'access_expires_at': now.millisecondsSinceEpoch + 300000,
              },
            );
          }
          return (status: 404, body: null);
        },
        keystore: _Ks(),
        browser: _Br(),
        google: _G(),
        store: _St(),
        apiOrigin: 'https://api.example',
        launchUrl: (c, s) => Uri.parse('https://x/#$c$s'),
      ),
      clock: () => now,
    );
    addTearDown(c.dispose);
    await c.start();
    expect(c.phase, NativeSessionPhase.signedIn);
    return c;
  }

  test('the session cache-v1 view is an allowed read (#518)', () async {
    final c = await signedIn();
    final seen = <String>[];
    final bridge = NativeSessionBridge(
      c,
      (m, p, {body, query, required bearer}) async {
        seen.add(p);
        return const SessionResponse(200, '{}');
      },
    );
    final r = await bridge.read('/v1/manage/session?view=cache-v1');
    expect(r.status, 200);
    expect(seen, ['/v1/manage/session?view=cache-v1']);
  });

  test('unlisted reads still throw', () async {
    final c = await signedIn();
    final bridge = NativeSessionBridge(
      c,
      (m, p, {body, query, required bearer}) async =>
          const SessionResponse(200, '{}'),
    );
    expect(
      () => bridge.read('/v1/manage/session?view=cache-v2'),
      throwsStateError,
    );
  });
}
