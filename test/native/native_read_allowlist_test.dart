import 'dart:async';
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

  Future<NativeSessionController> signedIn({
    Future<void> Function()? holdRenew,
  }) async {
    var renews = 0;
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
            if (++renews > 1) await holdRenew?.call();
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
    final bridge = NativeSessionBridge(c, (
      m,
      p, {
      body,
      query,
      required bearer,
    }) async {
      seen.add(p);
      return const SessionResponse(200, '{}');
    });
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

  test('expired successor lease prevents a late bearer dispatch', () async {
    final renewing = Completer<void>();
    final allowRenewal = Completer<void>();
    final c = await signedIn(
      holdRenew: () {
        renewing.complete();
        return allowRenewal.future;
      },
    );
    final sent = <String>[];
    final bridge = NativeSessionBridge(c, (
      m,
      p, {
      body,
      query,
      required bearer,
    }) async {
      sent.add(p);
      return const SessionResponse(200, '{}');
    });
    // Start the snapshot request with an access token about to expire. Native
    // renewal is allowed, but the original Settings scope is lost before its
    // successful reply releases the first possible bearer dispatch.
    now = now.add(const Duration(minutes: 5));
    var scope = Object();
    final captured = scope;
    final result = bridge.readSuccessorSnapshot(
      '/v1/manage/entries',
      () => identical(scope, captured),
    );
    await renewing.future;
    expect(sent, isEmpty);
    scope = Object();
    allowRenewal.complete();
    expect((await result).status, 409);
    expect(sent, isEmpty);
    expect((await bridge.read('/v1/manage/entries')).status, 200);
    expect(sent, ['/v1/manage/entries']);
  });

  test('successor lease also prevents a late retry after 401', () async {
    final renewing = Completer<void>();
    final allowRenewal = Completer<void>();
    final c = await signedIn(
      holdRenew: () {
        renewing.complete();
        return allowRenewal.future;
      },
    );
    var live = true;
    var sent = 0;
    final bridge = NativeSessionBridge(
      c,
      (m, p, {body, query, required bearer}) async =>
          SessionResponse(++sent == 1 ? 401 : 200, '{}'),
    );
    final result = bridge.readSuccessorSnapshot(
      '/v1/manage/session',
      () => live,
    );
    await renewing.future;
    expect(sent, 1);
    live = false;
    allowRenewal.complete();
    expect((await result).status, 409);
    expect(sent, 1);
  });
}
