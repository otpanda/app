import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/android_adapters.dart';
import 'package:otpanda_client/native/native_auth.dart';

const api = 'https://otpanda-api.abrahammurciano.workers.dev';

Uint8List hex(String h) => Uint8List.fromList([
  for (var i = 0; i < h.length; i += 2)
    int.parse(h.substring(i, i + 2), radix: 16),
]);

class FakeKeystore implements NativeKeystore {
  bool deleted = false;
  bool deleteFails = false;
  bool pending = false,
      committed = false,
      discarded = false,
      pendingExists = false;
  bool pendingSigned = false;
  Uint8List? lastMessage;
  late Uint8List der;
  Future<void> Function()? beforeSign;
  @override
  Future<Uint8List> ensureKey() async =>
      Uint8List.fromList([4, ...List.filled(32, 1), ...List.filled(32, 2)]);
  @override
  Future<Uint8List> beginNewKey() async {
    pending = true;
    return ensureKey();
  }

  @override
  Future<void> commitNewKey() async => committed = true;
  @override
  Future<void> discardNewKey() async => discarded = true;
  @override
  Future<bool> hasPendingKey() async => pendingExists;
  @override
  Future<Uint8List> signDer(Uint8List m, {bool pending = false}) async {
    if (pending) pendingSigned = true;
    await beforeSign?.call();
    lastMessage = m;
    return der;
  }

  @override
  Future<void> deleteKey() async {
    if (deleteFails) throw StateError('local key clear failed');
    deleted = true;
  }
}

class FakeStore implements NativeSecureStore {
  String? id;
  @override
  Future<String?> readDeviceId() async => id;
  @override
  Future<void> writeDeviceId(String v) async => id = v;
  @override
  Future<void> clear() async => id = null;
}

class FakeBrowser implements BrowserHandoff {
  Uri? opened;
  Uri? Function(Uri)? reply;
  @override
  Future<Uri?> run(Uri url) async {
    opened = url;
    return reply?.call(url);
  }
}

class FakeGoogle implements GoogleIdTokenSource {
  @override
  bool available = true;
  String? token = 'idtok';
  String? nonceSeen;
  @override
  Future<String?> idToken({required String nonce}) async {
    nonceSeen = nonce;
    return token;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Map<String, Object?> okBody([Map<String, Object?> extra = const {}]) => {
    'device_id': 'AbCdEfGhIjKl',
    'access': 'a',
    'access_expires_at': 7,
    ...extra,
  };
  final v = jsonDecode(
    File('test/fixtures/native-vector.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final renew = (v['cases'] as Map)['renew'] as Map<String, dynamic>;

  late FakeKeystore ks;
  late FakeStore st;
  late FakeBrowser br;
  late FakeGoogle g;
  late List<(String, Map<String, dynamic>)> calls;
  late Map<String, ({int status, Map<String, dynamic>? body})> routes;
  var throwPaths = <String>{};

  NativeAuth make({
    Future<String?> Function()? label,
    GoogleIdTokenSource? google,
    JsonPost? respond,
  }) => NativeAuth(
    deviceLabel: label,
    post: (p, b) async {
      calls.add((p, b));
      if (throwPaths.contains(p)) throw const SocketException('offline');
      if (respond != null) return respond(p, b);
      return routes[p] ?? (status: 404, body: null);
    },
    keystore: ks,
    browser: br,
    google: google ?? g,
    store: st,
    apiOrigin: api,
    launchUrl: (c, s) => Uri.https('otpanda.github.io', '/app/', {
      'native_challenge': c,
      'native_state': s,
    }),
  );

  setUp(() {
    ks = FakeKeystore()..der = hex(renew['signature_der_hex'] as String);
    st = FakeStore();
    br = FakeBrowser();
    g = FakeGoogle();
    calls = [];
    routes = {};
    throwPaths = {};
  });

  test(
    'browser sign-in: exchange carries code, verifier matching challenge, key',
    () async {
      br.reply = (u) => Uri.parse(
        '$api/app-return#code=CODE&state=${u.queryParameters['native_state']}',
      );
      routes['/auth/native/exchange'] = (
        status: 200,
        body: {
          'device_id': 'AbCdEfGhIjKl',
          'access': 'tok',
          'access_expires_at': 5,
        },
      );
      final s = await make().signInWithBrowser();
      expect(s.deviceId, 'AbCdEfGhIjKl');
      expect(st.id, 'AbCdEfGhIjKl');
      expect(ks.pending && ks.committed && !ks.discarded, isTrue);
      final b = calls.single.$2;
      expect(b['code'], 'CODE');
      expect(b['redirect_uri'], '$api/app-return');
      expect((b['renewal_key'] as String).isNotEmpty, isTrue);
      expect(b.keys.toSet(), {
        'code',
        'verifier',
        'redirect_uri',
        'renewal_key',
        'platform',
        // A browser sign-in on a native client asks for the offline enroll
        // grant, so the admission after sign-in can set the device up.
        'enroll',
      });
      // No label source (not the Android app): nothing it cannot vouch for.
      expect(b['platform'], {'browser': null, 'os': null, 'name': null});
      expect((b['enroll'] as Map)['secretHash'], isA<String>());
    },
  );

  test('browser sign-in reports the OS and a clean device name', () async {
    br.reply = (u) => Uri.parse(
      '$api/app-return#code=CODE&state=${u.queryParameters['native_state']}',
    );
    routes['/auth/native/exchange'] = (
      status: 200,
      body: {
        'device_id': 'AbCdEfGhIjKl',
        'access': 'a',
        'access_expires_at': 1,
      },
    );
    await make(label: () async => 'Pixel\u0000 8a\u200b').signInWithBrowser();
    expect(calls.single.$2['platform'], {
      'browser': null,
      'os': 'android',
      'name': 'Pixel 8a',
    });
  });

  test(
    'browser sign-in: wrong state, cancel, and 401 all fail without storing',
    () async {
      br.reply = (u) => Uri.parse('$api/app-return#code=C&state=bad');
      await expectLater(
        make().signInWithBrowser(),
        throwsA(
          isA<NativeAuthException>().having((e) => e.kind, 'kind', 'protocol'),
        ),
      );
      expect(calls, isEmpty);
      br.reply = (u) => null;
      await expectLater(
        make().signInWithBrowser(),
        throwsA(
          isA<NativeAuthException>().having((e) => e.kind, 'kind', 'cancelled'),
        ),
      );
      br.reply = (u) => Uri.parse(
        '$api/app-return#code=C&state=${u.queryParameters['native_state']}',
      );
      routes['/auth/native/exchange'] = (
        status: 401,
        body: {'error': 'invalid_grant'},
      );
      await expectLater(
        make().signInWithBrowser(),
        throwsA(
          isA<NativeAuthException>().having(
            (e) => e.kind,
            'kind',
            'invalid_grant',
          ),
        ),
      );
      expect(st.id, isNull);
      expect(ks.committed, isFalse);
      expect(ks.discarded, isTrue);
      expect(ks.deleted, isFalse);
    },
  );

  test(
    'google: nonce from begin goes to the token source, then complete',
    () async {
      routes['/auth/native/google/begin'] = (
        status: 200,
        body: {'nonce': 'N1', 'expires_at': 9},
      );
      routes['/auth/native/google/complete'] = (
        status: 200,
        body: {
          'device_id': 'AbCdEfGhIjKl',
          'access': 'a',
          'access_expires_at': 7,
        },
      );
      await make().signInWithGoogle();
      expect(g.nonceSeen, 'N1');
      expect(calls[0].$2, isEmpty);
      expect(calls[1].$2['id_token'], 'idtok');
      expect(st.id, 'AbCdEfGhIjKl');
    },
  );

  for (final (result, expectedName, olderApi) in <(Object, String?, bool)>[
    (
      {'idToken': 'idtok', 'displayName': '  Example Name  '},
      'Example Name',
      false,
    ),
    ({'idToken': 'idtok', 'displayName': 'Example Name'}, 'Example Name', true),
    ({'idToken': 'idtok', 'displayName': 42}, null, false),
    ('idtok', null, false),
  ]) {
    test(
      'google picker: optional name ($expectedName, old API=$olderApi, ${result.runtimeType})',
      () async {
        const channel = MethodChannel('test/otp521/google');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'available') return true;
          expect(call.method, 'idToken');
          expect(call.arguments['nonce'], 'N1');
          return result;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final google = AndroidGoogleSource(channel: channel);
        await google.probe();
        final auth = make(
          google: google,
          respond: (path, body) async {
            if (path.endsWith('/begin')) {
              return (status: 200, body: {'nonce': 'N1'});
            }
            if (olderApi && body.containsKey('display_name')) {
              return (status: 400, body: {'error': 'invalid_request'});
            }
            return (status: 200, body: okBody());
          },
        );
        expect((await auth.signInWithGoogle()).deviceId, 'AbCdEfGhIjKl');
        expect(calls[1].$2['id_token'], 'idtok');
        expect(calls[1].$2['display_name'], expectedName);
        expect(calls[1].$2.containsKey('display_name'), expectedName != null);
        expect(calls, hasLength(olderApi ? 3 : 2));
        if (olderApi) {
          expect(calls.last.$2, Map.of(calls[1].$2)..remove('display_name'));
          expect(calls.last.$2['verify'], isTrue);
        }
      },
    );
  }

  test('google: complete carries only the hash of a fresh secret; the grant it returns is kept with that secret', () async {
    routes['/auth/native/google/begin'] = (
      status: 200,
      body: {'nonce': 'N1', 'expires_at': 9},
    );
    final grant = 'otpda_${'G' * 55}';
    routes['/auth/native/google/complete'] = (
      status: 200,
      body: {
        'device_id': 'AbCdEfGhIjKl',
        'access': 'a',
        'access_expires_at': 7,
        'seed_enroll_grant': grant,
        'seed_enroll_grant_expires_at': 99,
      },
    );
    final s = await make().signInWithGoogle();
    final enroll = calls[1].$2['enroll'] as Map;
    expect(enroll.keys.toList(), ['secretHash']);
    expect(enroll['secretHash'], matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
    expect(s.seedGrant, grant);
    // The secret itself never goes on the wire; only its hash does.
    expect(s.seedSecret, isNot(enroll['secretHash']));
    expect(s.seedSecret, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
    expect(calls[1].$2.toString().contains(s.seedSecret!), isFalse);
  });

  test(
    'google: a malformed grant is ignored, the sign-in still succeeds',
    () async {
      routes['/auth/native/google/begin'] = (
        status: 200,
        body: {'nonce': 'N1', 'expires_at': 9},
      );
      routes['/auth/native/google/complete'] = (
        status: 200,
        body: {
          'device_id': 'AbCdEfGhIjKl',
          'access': 'a',
          'access_expires_at': 7,
          'seed_enroll_grant': 'nope',
        },
      );
      final s = await make().signInWithGoogle();
      expect(s.seedGrant, isNull);
      expect(s.deviceId, 'AbCdEfGhIjKl');
    },
  );

  // UNRUN: written without a Dart toolchain. Primary runs these.
  final gvPending = 'otpda_${'B' * 55}';
  Future<NativeAuth> heldVerify() async {
    routes['/auth/native/challenge'] = (
      status: 200,
      body: {
        'device_id': 'AbCdEfGhIjKl',
        'nonce': renew['nonce'],
        'expires_at': renew['expires_at'],
      },
    );
    routes['/auth/native/google/begin'] = (status: 200, body: {'nonce': 'N1'});
    routes['/auth/native/google/complete'] = (
      status: 200,
      body: {
        'status': 'verification_required',
        'pending': gvPending,
        'expires_at': DateTime.now().millisecondsSinceEpoch + 300000,
      },
    );
    final a = make();
    await expectLater(
      a.signInWithGoogle(),
      throwsA(isA<NativeAuthException>()),
    );
    expect(a.googleVerifyStage, isNotNull);
    return a;
  }

  test(
    'verify: 429/5xx/network on status or complete keep the pending',
    () async {
      final a = await heldVerify();
      for (final st in [429, 500, 503]) {
        routes['/auth/native/google/verify/status'] = (status: st, body: null);
        expect(await a.googleVerifyCheck(), isNull);
        expect(a.googleVerifyStage, isNotNull);
      }
      routes['/auth/native/google/verify/status'] = (
        status: 200,
        body: {'status': 'approved'},
      );
      for (final st in [429, 502]) {
        routes['/auth/native/google/verify/complete'] = (
          status: st,
          body: null,
        );
        expect(await a.googleVerifyCheck(), isNull);
        expect(a.googleVerifyStage, isNotNull);
        expect(a.googleVerifyApproved, isTrue);
      }
      expect(ks.discarded, isFalse);
      // A thrown network error (not just a status) also keeps the pending.
      for (final path in [
        '/auth/native/google/verify/status',
        '/auth/native/google/verify/complete',
      ]) {
        throwPaths = {path};
        expect(await a.googleVerifyCheck(), isNull);
        expect(a.googleVerifyStage, isNotNull);
      }
      throwPaths = {};
    },
  );

  test(
    'verify: existing outcome renews with the pending key, then commits the id',
    () async {
      final a = await heldVerify();
      routes['/auth/native/google/verify/status'] = (
        status: 200,
        body: {'status': 'approved'},
      );
      routes['/auth/native/google/verify/complete'] = (
        status: 200,
        body: {'device_id': 'AbCdEfGhIjKl', 'outcome': 'existing'},
      );
      routes['/auth/native/renew'] = (status: 200, body: okBody());
      final s = await a.googleVerifyCheck();
      expect(s, isNotNull);
      expect(ks.pendingSigned, isTrue);
      expect(ks.committed, isTrue);
      expect(st.id, 'AbCdEfGhIjKl');
    },
  );

  test(
    'verify: a 401 on the signed renew restores the prior device id and ends',
    () async {
      st.id = 'PriorDeviceId1';
      final a = await heldVerify();
      routes['/auth/native/google/verify/status'] = (
        status: 200,
        body: {'status': 'approved'},
      );
      routes['/auth/native/google/verify/complete'] = (
        status: 200,
        body: {'device_id': 'AbCdEfGhIjKl', 'outcome': 'existing'},
      );
      routes['/auth/native/renew'] = (status: 401, body: null);
      await expectLater(
        a.googleVerifyCheck(),
        throwsA(isA<NativeAuthException>()),
      );
      expect(st.id, 'PriorDeviceId1');
      expect(ks.committed, isFalse);
      expect(a.googleVerifyStage, isNull);
    },
  );

  test('verify: a 503 on the signed renew keeps the pending and never stores the new id', () async {
    st.id = 'PriorDeviceId1';
    final a = await heldVerify();
    routes['/auth/native/google/verify/status'] = (
      status: 200,
      body: {'status': 'approved'},
    );
    routes['/auth/native/google/verify/complete'] = (
      status: 200,
      body: {'device_id': 'AbCdEfGhIjKl', 'outcome': 'existing'},
    );
    routes['/auth/native/renew'] = (status: 503, body: null);
    expect(await a.googleVerifyCheck(), isNull);
    expect(st.id, 'PriorDeviceId1');
    expect(a.googleVerifyStage, isNotNull);
    expect(ks.committed, isFalse);
    // Expiry then ends the attempt without ever having stored the new id.
    await a.googleVerifyAbort();
    expect(st.id, 'PriorDeviceId1');
  });

  test(
    'verify: complete carries one enroll for the attempt; the returned grant is kept with its secret',
    () async {
      final a = await heldVerify();
      routes['/auth/native/google/verify/status'] = (
        status: 200,
        body: {'status': 'approved'},
      );
      final grant = 'otpda_${'V' * 55}';
      // A retry first: the enroll must be identical on both attempts.
      routes['/auth/native/google/verify/complete'] = (
        status: 503,
        body: null,
      );
      expect(await a.googleVerifyCheck(), isNull);
      routes['/auth/native/google/verify/complete'] = (
        status: 200,
        body: okBody({
          'seed_enroll_grant': grant,
          'seed_enroll_grant_expires_at': 99,
        }),
      );
      final s = await a.googleVerifyCheck();
      expect(s, isNotNull);
      final completes =
          calls
              .where((c) => c.$1 == '/auth/native/google/verify/complete')
              .toList();
      expect(completes, hasLength(2));
      final first = completes[0].$2['enroll'] as Map;
      expect(first.keys.toList(), ['secretHash']);
      expect(completes[1].$2['enroll'], first);
      expect(s!.seedGrant, grant);
      expect(s.seedSecret, isNot(first['secretHash']));
      expect(s.seedSecret, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
      expect(s.hasFreshSeedGrant, isTrue);
    },
  );

  test('verify: no grant returned means no grant held', () async {
    final a = await heldVerify();
    routes['/auth/native/google/verify/status'] = (
      status: 200,
      body: {'status': 'approved'},
    );
    routes['/auth/native/google/verify/complete'] = (
      status: 200,
      body: okBody(),
    );
    final s = await a.googleVerifyCheck();
    expect(s, isNotNull);
    expect(s!.seedGrant, isNull);
    expect(s.seedSecret, isNull);
  });

  final grantTok = 'otpda_${'A' * 55}';

  test('enroll_grant: optional on exchange and google complete, absent means none, kept in memory only', () async {
    br.reply = (u) => Uri.parse(
      '$api/app-return#code=CODE&state=${u.queryParameters['native_state']}',
    );
    routes['/auth/native/exchange'] = (status: 200, body: okBody());
    expect((await make().signInWithBrowser()).enrollGrant, isNull);
    routes['/auth/native/exchange'] = (
      status: 200,
      body: okBody({'enroll_grant': grantTok, 'future_key': 1}),
    );
    final s = await make().signInWithBrowser();
    expect(s.enrollGrant, grantTok);
    routes['/auth/native/google/begin'] = (
      status: 200,
      body: {'nonce': 'N1', 'expires_at': 9},
    );
    routes['/auth/native/google/complete'] = (
      status: 200,
      body: okBody({'enroll_grant': grantTok}),
    );
    expect((await make().signInWithGoogle()).enrollGrant, grantTok);
  });

  test(
    'enroll_grant: null, wrong type or malformed is a protocol error',
    () async {
      routes['/auth/native/google/begin'] = (
        status: 200,
        body: {'nonce': 'N1', 'expires_at': 9},
      );
      for (final bad in <Object?>[
        null,
        5,
        'otpda_short',
        '${grantTok}x',
        'tok_${'A' * 55}',
      ]) {
        routes['/auth/native/google/complete'] = (
          status: 200,
          body: okBody({'enroll_grant': bad}),
        );
        await expectLater(
          make().signInWithGoogle(),
          throwsA(
            isA<NativeAuthException>().having(
              (e) => e.kind,
              'kind',
              'protocol',
            ),
          ),
        );
      }
    },
  );

  test('google: unavailable flavor, browser_required and cancel', () async {
    g.available = false;
    await expectLater(
      make().signInWithGoogle(),
      throwsA(
        isA<NativeAuthException>().having((e) => e.kind, 'kind', 'unavailable'),
      ),
    );
    g.available = true;
    routes['/auth/native/google/begin'] = (
      status: 200,
      body: {'nonce': 'N', 'expires_at': 9},
    );
    routes['/auth/native/google/complete'] = (
      status: 409,
      body: {'error': 'browser_required'},
    );
    await expectLater(
      make().signInWithGoogle(),
      throwsA(
        isA<NativeAuthException>().having(
          (e) => e.kind,
          'kind',
          'browser_required',
        ),
      ),
    );
    g.token = null;
    await expectLater(
      make().signInWithGoogle(),
      throwsA(
        isA<NativeAuthException>().having((e) => e.kind, 'kind', 'cancelled'),
      ),
    );
    expect(st.id, isNull);
  });

  test('renew signs the exact API message and sends raw r||s', () async {
    st.id = renew['device_id'] as String;
    routes['/auth/native/challenge'] = (
      status: 200,
      body: {
        'device_id': renew['device_id'],
        'nonce': renew['nonce'],
        'expires_at': renew['expires_at'],
      },
    );
    routes['/auth/native/renew'] = (
      status: 200,
      body: {'access': 'a2', 'access_expires_at': 11},
    );
    final s = await make().renew();
    expect(s!.access, 'a2');
    expect(utf8.decode(ks.lastMessage!), renew['message_utf8']);
    final b = calls[1].$2;
    expect(b['signature'], renew['signature_raw']);
    expect(b['purpose'], isNull);
    expect(calls[0].$2['purpose'], 'renew');
  });

  test(
    'renewal reply may omit or confirm device id, but may not replace it',
    () async {
      final expected = st.id = renew['device_id'] as String;
      routes['/auth/native/challenge'] = (
        status: 200,
        body: {
          'device_id': expected,
          'nonce': renew['nonce'],
          'expires_at': renew['expires_at'],
        },
      );
      final auth = make();
      for (final extra in <Map<String, Object?>>[
        {},
        {'device_id': expected},
      ]) {
        routes['/auth/native/renew'] = (
          status: 200,
          body: {'access': 'a2', 'access_expires_at': 11, ...extra},
        );
        expect((await auth.renew())?.deviceId, expected);
      }
      for (final wrong in <Object?>['different-device', null, 7]) {
        routes['/auth/native/renew'] = (
          status: 200,
          body: {'access': 'a2', 'access_expires_at': 11, 'device_id': wrong},
        );
        await expectLater(
          auth.renew(),
          throwsA(
            isA<NativeAuthException>().having(
              (e) => e.kind,
              'kind',
              'protocol',
            ),
          ),
        );
        expect(st.id, expected);
        expect(ks.deleted, isFalse);
      }
    },
  );

  test('mismatched renewal cannot promote a pending native key', () async {
    final expected = st.id = renew['device_id'] as String;
    ks.pendingExists = true;
    var attempts = 0;
    final auth = NativeAuth(
      post: (path, body) async {
        if (path == '/auth/native/challenge') {
          return (
            status: 200,
            body: {
              'device_id': expected,
              'nonce': renew['nonce'],
              'expires_at': renew['expires_at'],
            },
          );
        }
        expect(path, '/auth/native/renew');
        if (++attempts <= 2) return (status: 401, body: null);
        return (
          status: 200,
          body: {
            'access': 'secure-test-fixture',
            'access_expires_at': 11,
            'device_id': 'different-device',
          },
        );
      },
      keystore: ks,
      browser: br,
      google: g,
      store: st,
      apiOrigin: api,
      launchUrl: (_, _) => Uri.parse('https://example.invalid'),
    );
    await expectLater(
      auth.renew(),
      throwsA(
        isA<NativeAuthException>().having((e) => e.kind, 'kind', 'protocol'),
      ),
    );
    expect(ks.pendingSigned, isTrue);
    expect(ks.committed, isFalse);
    expect(ks.deleted, isFalse);
    expect(st.id, expected);
  });

  test('renew: signed out is null; 401 retries once and keeps the key; outage keeps it', () async {
    expect(await make().renew(), isNull);
    st.id = renew['device_id'] as String;
    routes['/auth/native/challenge'] = (
      status: 200,
      body: {
        'device_id': renew['device_id'],
        'nonce': renew['nonce'],
        'expires_at': renew['expires_at'],
      },
    );
    routes['/auth/native/renew'] = (status: 503, body: null);
    await expectLater(make().renew(), throwsA(isA<NativeAuthException>()));
    expect(st.id, isNotNull);
    expect(ks.deleted, isFalse);
    calls.clear();
    routes['/auth/native/renew'] = (
      status: 401,
      body: {'error': 'invalid_grant'},
    );
    await expectLater(
      make().renew(),
      throwsA(
        isA<NativeAuthException>().having(
          (e) => e.kind,
          'kind',
          'invalid_grant',
        ),
      ),
    );
    expect(calls.where((c) => c.$1 == '/auth/native/challenge'), hasLength(2));
    expect(st.id, isNotNull);
    expect(ks.deleted, isFalse);
  });

  test('logout clears local material only after server 204', () async {
    st.id = renew['device_id'] as String;
    routes['/auth/native/challenge'] = (
      status: 200,
      body: {
        'device_id': renew['device_id'],
        'nonce': renew['nonce'],
        'expires_at': renew['expires_at'],
      },
    );
    routes['/auth/native/logout'] = (status: 429, body: null);
    await expectLater(make().logout(), throwsA(isA<NativeAuthException>()));
    expect(st.id, isNotNull);
    routes['/auth/native/logout'] = (status: 401, body: null);
    await expectLater(make().logout(), throwsA(isA<NativeAuthException>()));
    expect(ks.deleted, isFalse);
    routes['/auth/native/logout'] = (status: 204, body: null);
    await make().logout();
    expect(st.id, isNull);
    expect(ks.deleted, isTrue);
  });
  test(
    'typed logout reports no registration without making a request',
    () async {
      expect(await make().logoutOutcome(), NativeLogoutOutcome.noRegistration);
      expect(calls, isEmpty);
      expect(ks.deleted, isFalse);
    },
  );

  test(
    'typed logout does not classify refusal or network loss as confirmed',
    () async {
      st.id = renew['device_id'] as String;
      routes['/auth/native/challenge'] = (status: 200, body: renew);
      routes['/auth/native/logout'] = (status: 401, body: null);
      final auth = make();
      await expectLater(
        auth.logoutOutcome(),
        throwsA(isA<NativeAuthException>()),
      );
      throwPaths.add('/auth/native/logout');
      await expectLater(
        auth.logoutOutcome(),
        throwsA(isA<NativeAuthException>()),
      );
      expect(st.id, renew['device_id']);
      expect(ks.deleted, isFalse);
    },
  );

  test(
    'typed logout distinguishes 204 with failed local key removal',
    () async {
      st.id = renew['device_id'] as String;
      routes['/auth/native/challenge'] = (status: 200, body: renew);
      routes['/auth/native/logout'] = (status: 204, body: null);
      ks.deleteFails = true;
      expect(await make().logoutOutcome(), NativeLogoutOutcome.cleanupPending);
      expect(st.id, isNull);
      expect(ks.deleted, isFalse);
    },
  );

  test('same-id replacement while logout signing is held never returns a dispatchable request', () async {
    final auth = make();
    st.id = 'AbCdEfGhIjKl';
    routes['/auth/native/challenge'] = (
      status: 200,
      body: {'device_id': st.id, 'nonce': 'fake-nonce', 'expires_at': 7},
    );
    final signing = Completer<void>(), release = Completer<void>();
    ks.beforeSign = () async {
      signing.complete();
      await release.future;
    };
    var current = true;
    final prepared = auth.prepareLogoutReplay(st.id!, current: () => current);
    final assertion = expectLater(
      prepared,
      throwsA(
        isA<NativeAuthException>().having((e) => e.kind, 'kind', 'superseded'),
      ),
    );
    await signing.future;
    current = false;
    release.complete();
    await assertion;
    expect(st.id, 'AbCdEfGhIjKl');
    expect(ks.deleted, isFalse);
    expect(calls.map((entry) => entry.$1), ['/auth/native/challenge']);
  });

  test('journal replay uses the same signed request without signing again', () async {
    st.id = renew['device_id'] as String;
    final id = st.id!;
    routes['/auth/native/challenge'] = (status: 200, body: renew);
    routes['/auth/native/logout'] = (status: 204, body: null);
    final auth = make();
    final prepared = await auth.prepareLogoutReplay(id);
    expect(calls.map((c) => c.$1), ['/auth/native/challenge']);
    expect(await auth.replaySignedLogout(id, prepared), 204);
    expect(await auth.replaySignedLogout(id, prepared), 204);
    expect(calls.map((c) => c.$1), ['/auth/native/challenge', '/auth/native/logout', '/auth/native/logout']);
    expect(calls[1].$2, calls[2].$2);
    expect(st.id, id);
    expect(ks.deleted, isFalse);
  });

  test('parallel renew calls share one challenge and renew', () async {
    st.id = renew['device_id'] as String;
    routes['/auth/native/challenge'] = (
      status: 200,
      body: {
        'device_id': renew['device_id'],
        'nonce': renew['nonce'],
        'expires_at': renew['expires_at'],
      },
    );
    routes['/auth/native/renew'] = (
      status: 200,
      body: {'access': 'a', 'access_expires_at': 1},
    );
    final a = make();
    final r = await Future.wait([a.renew(), a.renew()]);
    expect(r[0], same(r[1]));
    expect(calls.where((c) => c.$1 == '/auth/native/renew'), hasLength(1));
    await a.renew();
    expect(calls.where((c) => c.$1 == '/auth/native/renew'), hasLength(2));
  });
  test(
    'concurrent sign-in is refused and cannot touch the first one\'s key',
    () async {
      final gate = Completer<Uri?>();
      br.reply = null;
      final slow = _SlowBrowser(gate);
      final a = NativeAuth(
        post: (p, b) async => routes[p] ?? (status: 404, body: null),
        keystore: ks,
        browser: slow,
        google: g,
        store: st,
        apiOrigin: api,
        launchUrl: (c, s) => Uri.parse('https://x/#$c$s'),
      );
      final first = a.signInWithBrowser();
      await Future<void>.delayed(Duration.zero);
      await expectLater(
        a.signInWithBrowser(),
        throwsA(
          isA<NativeAuthException>().having((e) => e.kind, 'kind', 'busy'),
        ),
      );
      expect(ks.discarded, isFalse);
      gate.complete(null);
      await expectLater(first, throwsA(isA<NativeAuthException>()));
      expect(ks.discarded, isTrue);
    },
  );

  test(
    'crash after server accepted: device id kept, pending key recovers renew',
    () async {
      // Simulated state after a crash between writeDeviceId and commitNewKey.
      st.id = renew['device_id'] as String;
      ks.pendingExists = true;
      routes['/auth/native/challenge'] = (
        status: 200,
        body: {
          'device_id': renew['device_id'],
          'nonce': renew['nonce'],
          'expires_at': renew['expires_at'],
        },
      );
      var n = 0;
      final a = NativeAuth(
        post: (p, b) async {
          if (p == '/auth/native/renew') {
            n++;
            // Active (old) key is rejected twice; the pending key is accepted.
            return n <= 2
                ? (status: 401, body: {'error': 'invalid_grant'})
                : (status: 200, body: {'access': 'ok', 'access_expires_at': 3});
          }
          return routes[p] ?? (status: 404, body: null);
        },
        keystore: ks,
        browser: br,
        google: g,
        store: st,
        apiOrigin: api,
        launchUrl: (c, s) => Uri.parse('https://x/#$c$s'),
      );
      final s = await a.renew();
      expect(s!.access, 'ok');
      expect(ks.pendingSigned, isTrue);
      expect(ks.committed, isTrue);
      expect(ks.deleted, isFalse);
    },
  );
}

class _SlowBrowser implements BrowserHandoff {
  _SlowBrowser(this.gate);
  final Completer<Uri?> gate;
  @override
  Future<Uri?> run(Uri url) => gate.future;
}
