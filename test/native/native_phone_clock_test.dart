import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_phone_requester.dart';

import 'package:otpanda_client/native/android_adapters.dart';

import 'native_auth_test.dart' show FakeKeystore;
import 'native_phone_requester_test.dart' show Custody, Store;

/// Server enforces the real API rules: begin lifetime from the SERVER clock,
/// signed `at` rejected when at > serverNow or older than 120 s.
class _Harness {
  _Harness(this.skewMs, {this.legacyApi = false});
  final int skewMs;
  final bool legacyApi;
  int server = 1800000000000, mono = 5000;
  int get phone => server + skewMs;
  final custody = Custody(), key = FakeKeystore(), store = Store();
  final signedAts = <int>[];
  final rejected = <String>[];
  Map<String, dynamic>? beginBody;

  Future<({int status, Map<String, dynamic>? body})> post(
    String path,
    Map<String, dynamic> b,
  ) async {
    if (path.endsWith('/time')) {
      return legacyApi
          ? (status: 404, body: null)
          : (status: 200, body: {'serverNow': server});
    }
    if (path.endsWith('/begin')) {
      beginBody = {
        'requestId': 'abcdefghijkl',
        'rendezvous': 'otpda_${'A' * 55}',
        'expiresAt': server + 600000,
        if (!legacyApi) 'serverNow': server,
      };
      return (status: 200, body: beginBody);
    }
    final at = b['at'] as int;
    if (at > server || server - at > 120000) {
      rejected.add('$path@${at - server}');
      return (status: 401, body: null);
    }
    signedAts.add(at);
    final exp = beginBody!['expiresAt'] as int;
    if (path.endsWith('/status')) {
      return (status: 200, body: {'status': 'pending', 'expiresAt': exp});
    }
    return (status: 200, body: {'number': '123456', 'expiresAt': exp});
  }

  NativePhoneRequester make() {
    key.der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
    return NativePhoneRequester(
      post: post,
      key: key,
      custody: custody,
      deviceStore: store,
      now: () => phone,
      monotonic: () => mono,
    );
  }
}

void main() {
  for (final skew in [0, -3000, 3000, -180000, 11 * 60000, -11 * 60000]) {
    test(
      'begin, status and answer succeed with phone clock skew $skew ms',
      () async {
        final h = _Harness(skew);
        final c = h.make();
        final shown = await c.start();
        expect(
          shown.expiresAt,
          h.server + 600000,
          reason: 'wire expiresAt kept',
        );
        h.server += 5000;
        h.mono += 5000;
        expect(await c.status(), 'pending');
        // Record was stored with the server's absolute expiresAt untouched.
        expect(
          jsonDecode(h.custody.record!)['expiresAt'],
          h.beginBody!['expiresAt'],
        );
        expect((jsonDecode(h.custody.record!) as Map).keys.toSet(), {
          'v',
          'id',
          'rendezvous',
          'number',
          'expiresAt',
          'verifier',
          'nonce',
          'public',
        }, reason: 'exact Kotlin key set');
        expect(h.rejected, isEmpty);
      },
    );
  }

  test(
    'bad begin lifetimes are rejected by server-clock arithmetic only',
    () async {
      for (final life in [0, -1, 600001]) {
        final h = _Harness(0);
        final c = NativePhoneRequester(
          post: (path, b) async => path.endsWith('/begin')
              ? (
                  status: 200,
                  body: {
                    'requestId': 'abcdefghijkl',
                    'rendezvous': 'otpda_${'A' * 55}',
                    'serverNow': 1000,
                    'expiresAt': 1000 + life,
                  },
                )
              : (status: 404, body: null),
          key: h.key..der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          custody: h.custody,
          deviceStore: h.store,
          now: () => 1000,
        );
        await expectLater(
          c.start(),
          throwsA(isA<NativeAuthException>()),
          reason: 'lifetime $life',
        );
        expect(h.custody.record, isNull);
      }
    },
  );

  test(
    'older API without serverNow/time keeps the legacy wall-clock checks',
    () async {
      final h = _Harness(0, legacyApi: true);
      final c = h.make();
      await c.start();
      h.server += 5000;
      h.mono += 5000;
      expect(await c.status(), 'pending');
    },
  );

  test(
    'wall clock jump re-syncs instead of signing with a stale offset',
    () async {
      final h = _Harness(0);
      final c = h.make();
      await c.start();
      // Device sleeps 100 s: wall (and server) advance, monotonic does not.
      h.server += 100000;
      expect(await c.status(), 'pending');
      expect(h.rejected, isEmpty);
      expect(h.signedAts.last, h.server);
    },
  );

  test('REAL androidJsonPost adapter: empty-body POST /time carries no body or Content-Type and the strict server accepts it', () async {
    final seen = <String>[];
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final len = (await req.fold<int>(0, (n, c) => n + c.length));
      seen.add('${req.uri.path} ct=${req.headers.contentType} len=$len');
      // Strict like the API: every non-time phone route needs exact JSON.
      final ok = req.uri.path.endsWith('/time');
      req.response.statusCode = ok ? 200 : 400;
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode(
          ok ? {'serverNow': 1800000000000} : {'error': 'invalid_request'},
        ),
      );
      await req.response.close();
    });
    final post = androidJsonPost('http://127.0.0.1:${server.port}');
    final r = await post('/auth/phone-signin/time', <String, dynamic>{});
    expect(r.status, 200);
    expect(r.body!['serverNow'], 1800000000000);
    expect(seen.single, '/auth/phone-signin/time ct=null len=0');
  });

  test('failed sync keeps the usable monotonic anchor and backs off instead of reverting to a skewed wall clock', () async {
    final h = _Harness(11 * 60000);
    final c = h.make();
    await c.start();
    var timeCalls = 0;
    final c2 = NativePhoneRequester(
      post: (path, b) async {
        if (path.endsWith('/time')) {
          timeCalls++;
          return (status: 429, body: null);
        }
        return h.post(path, b);
      },
      key: h.key..der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      custody: h.custody,
      deviceStore: h.store,
      now: () => h.phone,
      monotonic: () => h.mono,
    );
    // Anchor via begin on c; c2 shares no state, so start c2 on a fresh server record.
    h.custody.record = null;
    await c2.start(); // begin carries serverNow: anchored without /time
    h.server += 61000;
    h.mono += 61000; // anchor stale -> sync attempted, fails with 429
    expect(await c2.status(), 'pending');
    expect(
      h.rejected,
      isEmpty,
      reason: 'stale anchor still signs a server-time at',
    );
    final before = timeCalls;
    h.server += 1000;
    h.mono += 1000;
    expect(await c2.status(), 'pending');
    expect(timeCalls, before, reason: 'bounded: no retry within 15 s');
  });

  test('sleep (wall advances, monotonic pauses) with /time failing: fail closed, no guessed timestamp, custody kept', () async {
    final h = _Harness(0);
    var timeFails = false;
    final c = NativePhoneRequester(
      post: (path, b) async => path.endsWith('/time') && timeFails
          ? (status: 503, body: null)
          : h.post(path, b),
      key: h.key..der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      custody: h.custody,
      deviceStore: h.store,
      now: () => h.phone,
      monotonic: () => h.mono,
    );
    await c.start();
    final raw = h.custody.record;
    timeFails = true;
    h.server += 200000; // wall moves 200 s, monotonic does not
    await expectLater(
      c.status(),
      throwsA(
        isA<NativeAuthException>().having(
          (e) => e.toString(),
          'code',
          contains('phone_clock_unavailable'),
        ),
      ),
    );
    expect(h.signedAts, isEmpty, reason: 'no signed request sent');
    expect(h.custody.record, raw, reason: 'nothing erased');
    timeFails = false;
    h.mono += 16000; // past the 15 s backoff
    expect(await c.status(), 'pending');
  });

  test('fresh restart, no anchor, /time failing, phone clock 11 min ahead: pending record survives', () async {
    final h = _Harness(0);
    await h.make().start();
    final raw = h.custody.record;
    final ahead = _Harness(11 * 60000)
      ..server = h.server
      ..custody.record = raw;
    final c = NativePhoneRequester(
      post: (path, b) async =>
          path.endsWith('/time') ? (status: 503, body: null) : h.post(path, b),
      key: ahead.key..der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      custody: ahead.custody,
      deviceStore: ahead.store,
      now: () => ahead.phone,
      monotonic: () => h.mono,
    );
    expect(
      (await c.start()).expiresAt,
      h.beginBody!['expiresAt'],
      reason:
          'start() returns the stored record, never phone_expired on unknown',
    );
    await expectLater(c.status(), throwsA(isA<NativeAuthException>()));
    expect(
      ahead.custody.record,
      raw,
      reason: 'not cleared on an unverified wall clock',
    );
  });
}
