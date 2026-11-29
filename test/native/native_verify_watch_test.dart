// UNRUN: written without a Dart toolchain. Primary executes. Drives the real
// NativeSessionBridge, NativeSessionController and NativeAuth with a fake
// socket and fake HTTP routes. No stub counts stand in for the behavior.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_bridge.dart';
import 'package:otpanda_client/native/native_realtime.dart';
import 'package:otpanda_client/native/native_session.dart';
import 'package:otpanda_client/session_contract.dart';

class _Ks implements NativeKeystore {
  bool committed = false;
  @override
  Future<Uint8List> ensureKey() async =>
      Uint8List.fromList([4, ...List.filled(32, 1), ...List.filled(32, 2)]);
  @override
  Future<Uint8List> beginNewKey() => ensureKey();
  @override
  Future<void> commitNewKey() async => committed = true;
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
  @override
  Future<Uri?> run(Uri u) async => null;
}

class _G implements GoogleIdTokenSource {
  @override
  bool get available => true;
  @override
  Future<String?> idToken({required String nonce}) async => 'idtok';
}

class _Sock implements RealtimeSocket {
  final out = StreamController<String>();
  bool closed = false;
  @override
  String? get protocol => 'otpanda.v1';
  @override
  Stream<String> get messages => out.stream;
  @override
  int? get closeCode => closed ? 1000 : null;
  @override
  void close([int code = 1000]) {
    closed = true;
    if (!out.isClosed) unawaited(out.close());
  }
}

void main() {
  final pendingTok = 'otpda_${'B' * 55}';
  final ticket = 'pw1.${'A' * 16}.${'C' * 43}';
  late Map<String, ({int status, Map<String, dynamic>? body})> routes;
  late Map<String, int> count;
  late _Ks ks;
  late _St st;
  Completer<void>? completeGate;
  late List<List<String>> connects;
  late List<_Sock> sockets;

  NativeSessionController? ctl;
  Future<NativeSessionBridge> held() async {
    final auth = NativeAuth(
      post: (p, b) async {
        count[p] = (count[p] ?? 0) + 1;
        if (p == '/auth/native/google/verify/complete' && completeGate != null) {
          await completeGate!.future;
        }
        return routes[p] ?? (status: 404, body: null);
      },
      keystore: ks,
      browser: _Br(),
      google: _G(),
      store: st,
      apiOrigin: 'https://api.example',
      launchUrl: (c, s) => Uri.parse('https://x/#$c$s'),
    );
    final c = ctl = NativeSessionController(auth);
    routes['/auth/native/google/begin'] = (status: 200, body: {'nonce': 'N'});
    routes['/auth/native/google/complete'] = (
      status: 200,
      body: {
        'status': 'verification_required',
        'pending': pendingTok,
        'expires_at': DateTime.now().millisecondsSinceEpoch + 300000,
      },
    );
    await expectLater(auth.signInWithGoogle(), throwsA(isA<NativeAuthException>()));
    return NativeSessionBridge(
      c,
      (m, p, {body, query, required bearer}) async => SessionResponse(404, '{}'),
      verifyWaitConnector: (protocols) async {
        connects.add(protocols);
        final s = _Sock();
        sockets.add(s);
        return s;
      },
    );
  }

  setUp(() {
    ks = _Ks();
    st = _St();
    routes = {};
    count = {};
    connects = [];
    sockets = [];
    completeGate = null;
  });

  test('socket watch: ticket, subprotocol, exact hint only, no periodic read', () async {
    routes['/auth/native/google/verify/wait-ticket'] = (
      status: 200,
      body: {'ticket': ticket},
    );
    final b = await held();
    final seen = <String>[];
    final stop = b.protectionWatch(seen.add);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(connects, [
      ['otpanda.v1', ticket],
    ]);
    expect(count['/auth/native/google/verify/wait-ticket'], 1);
    expect(seen, ['changed'], reason: 'one read on open');
    sockets.single.out.add('{"v":1,"t":"changed"}');
    sockets.single.out.add('{"v":1,"t":"other"}');
    sockets.single.out.add('x');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(seen, ['changed', 'changed'], reason: 'only the exact hint counts');
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(seen.length, 2, reason: 'no periodic polling while connected');
    stop();
    expect(sockets.single.closed, isTrue);
  });

  test('socket watch: ticket failure reads once then backs off, no tight loop', () async {
    routes['/auth/native/google/verify/wait-ticket'] = (status: 404, body: null);
    final b = await held();
    final seen = <String>[];
    final stop = b.protectionWatch(seen.add);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(connects, isEmpty);
    expect(count['/auth/native/google/verify/wait-ticket']! <= 2, isTrue);
    expect(seen.length <= 2, isTrue);
    stop();
  });

  test('concurrent hint, tap and retry share one completion and one sign-in', () async {
    final b = await held();
    routes['/auth/native/google/verify/status'] = (
      status: 200,
      body: {'status': 'approved'},
    );
    routes['/auth/native/google/verify/complete'] = (
      status: 200,
      body: {
        'device_id': 'AbCdEfGhIjKl',
        'access': 'a',
        'access_expires_at': 9999999999999,
      },
    );
    completeGate = Completer<void>();
    final all = [
      b.protectionContinue('check'),
      b.protectionContinue('check'),
      b.protectionContinue('check'),
    ];
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(count['/auth/native/google/verify/complete'], 1);
    completeGate!.complete();
    final r = await Future.wait(all);
    expect(r, ['approved', 'approved', 'approved']);
    expect(count['/auth/native/google/verify/complete'], 1);
    expect(count['/auth/native/google/verify/status'], 1);
    expect(ctl!.phase, NativeSessionPhase.signedIn);
    expect(ks.committed, isTrue);
  });

  test('approved but completion fails transiently: a retry hint arrives on backoff and completes', () async {
    final b = await held();
    routes['/auth/native/google/verify/wait-ticket'] = (status: 404, body: null);
    routes['/auth/native/google/verify/status'] = (
      status: 200,
      body: {'status': 'approved'},
    );
    routes['/auth/native/google/verify/complete'] = (status: 503, body: null);
    final seen = <String>[];
    final stop = b.protectionWatch((r) {
      seen.add(r);
      if (r == 'changed') unawaited(b.protectionContinue('check'));
    });
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(ctl!.auth.googleVerifyApproved, isTrue);
    routes['/auth/native/google/verify/complete'] = (
      status: 200,
      body: {
        'device_id': 'AbCdEfGhIjKl',
        'access': 'a',
        'access_expires_at': 9999999999999,
      },
    );
    await Future<void>.delayed(const Duration(milliseconds: 3500));
    expect(ctl!.phase, NativeSessionPhase.signedIn);
    stop();
  });
}
