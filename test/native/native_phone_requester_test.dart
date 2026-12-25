import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_phone_requester.dart';

import 'native_auth_test.dart' show FakeKeystore;

import 'package:otpanda_client/native/native_auth.dart';

class Custody implements PhoneRequestCustody {
  String? record;
  bool failWrite = false;
  @override
  Future<String?> read() async => record;
  @override
  Future<void> write(String value) async {
    if (failWrite) throw StateError('disk');
    record = value;
  }

  @override
  Future<void> clear() async {
    record = null;
  }

  @override
  Future<Uint8List> pendingPublicKey() async =>
      Uint8List.fromList([4, ...List.filled(32, 1), ...List.filled(32, 2)]);
}

class Store implements NativeSecureStore {
  String? id;
  @override
  Future<String?> readDeviceId() async => id;
  @override
  Future<void> writeDeviceId(String value) async {
    id = value;
  }

  @override
  Future<void> clear() async {
    id = null;
  }
}

void main() {
  test('native close/recreate preserves verifier nonce and exact requester signature domain', () async {
    final custody = Custody(), key = FakeKeystore(), device = Store();
    key.der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
    final calls = <Map<String, dynamic>>[];
    var failClaim = true;
    Future<({int status, Map<String, dynamic>? body})> post(
      String path,
      Map<String, dynamic> b,
    ) async {
      if (path.endsWith('/time')) return (status: 404, body: null);
      if (path.endsWith('/begin')) {
        return (
          status: 200,
          body: {
            'requestId': 'abcdefghijkl',
            'rendezvous': 'otpda_${'A' * 55}',
            'number': '123456',
            'expiresAt': 500000,
          },
        );
      }
      if (path.endsWith('/status')) {
        return (status: 200, body: {'status': 'approved', 'expiresAt': 500000});
      }
      calls.add(b);
      if (failClaim) {
        failClaim = false;
        throw StateError('response lost');
      }
      return (
        status: 200,
        body: {
          'outcome': 'existing',
          'kind': 'android',
          'deviceId': 'mnopqrstuvwx',
          'access': 'otpda_${'B' * 55}',
          'accessExpiresAt': 600000,
        },
      );
    }

    NativePhoneRequester make() => NativePhoneRequester(
      post: post,
      key: key,
      custody: custody,
      deviceStore: device,
      now: () => 1000,
    );
    final started = await make().start();
    expect(started.number, isNull);
    final raw = custody.record;
    expect(await make().status(), 'approved');
    expect(jsonDecode(utf8.decode(key.lastMessage!)), [
      'otpanda-phone-signin-v1',
      'status',
      'abcdefghijkl',
      1000,
    ]);
    await expectLater(make().claim(), throwsStateError);
    expect(custody.record, raw);
    expect(key.committed, isFalse);
    final session = await make().claim();
    expect(session.deviceId, 'mnopqrstuvwx');
    expect(calls[0]['claim_nonce'], calls[1]['claim_nonce']);
    expect(calls[0]['verifier'], calls[1]['verifier']);
    expect(key.pendingSigned, isTrue);
    expect(device.id, session.deviceId);
    expect(key.committed, isTrue);
    expect(custody.record, isNull);
  });
  test('unreadable custody does not start or replace a key', () async {
    final custody = Custody()..record = 'broken', key = FakeKeystore();
    final c = NativePhoneRequester(
      post: (_, _) async => throw StateError('must not call'),
      key: key,
      custody: custody,
      deviceStore: Store(),
    );
    await expectLater(c.start(), throwsFormatException);
    expect(key.pending, isFalse);
    expect(custody.record, 'broken');
  });
  test('explicit restart clears unreadable or expired custody without deleting keys', () async {
    final custody = Custody()..record = 'broken', key = FakeKeystore();
    final c = NativePhoneRequester(
      post: (_, _) async => throw StateError('must not call'),
      key: key,
      custody: custody,
      deviceStore: Store(),
    );
    await c.restart();
    expect(custody.record, isNull);
    expect(key.discarded, isFalse);
    expect(key.deleted, isFalse);
    custody.record = '{"expired":true}';
    await c.restart();
    expect(custody.record, isNull);
  });
  test('atomic phone adoption owns exact key and never calls shared pending promotion', () async {
    final custody = Custody(), key = FakeKeystore(), device = Store();
    key.der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
    var adopted = 0;
    final c = NativePhoneRequester(
      key: key,
      custody: custody,
      deviceStore: device,
      now: () => 1000,
      adopt: (id, publicKey) async {
        expect(id, 'mnopqrstuvwx');
        expect(publicKey, await custody.pendingPublicKey());
        adopted++;
        await custody.clear();
      },
      post: (path, body) async => path.endsWith('/time')
          ? (status: 404, body: null)
          : (
              status: 200,
              body: path.endsWith('/begin')
                  ? {
                      'requestId': 'abcdefghijkl',
                      'rendezvous': 'otpda_${'A' * 55}',
                      'expiresAt': 500000,
                    }
                  : {
                      'outcome': 'claimed',
                      'kind': 'android',
                      'deviceId': 'mnopqrstuvwx',
                      'access': 'otpda_${'B' * 55}',
                      'accessExpiresAt': 600000,
                    },
            ),
    );
    await c.start();
    await c.claim();
    expect(adopted, 1);
    expect(key.committed, false);
    expect(device.id, isNull);
    expect(custody.record, isNull);
  });
  for (final c in [
    (
      name: 'sends the platform report with the claim',
      kind: 'android',
      provider: () async => <String, Object?>{
        'browser': null,
        'os': 'android',
        'name': 'Pixel 8',
      },
      expected: <String, Object?>{
        'browser': null,
        'os': 'android',
        'name': 'Pixel 8',
      },
    ),
    (
      name: 'keeps the Android platform report if the label source fails',
      kind: 'android',
      provider: () async => throw StateError('no label'),
      expected: <String, Object?>{
        'browser': null,
        'os': 'android',
        'name': null,
      },
    ),
    (
      name: 'keeps a platform report when no optional Android source is wired',
      kind: 'android',
      provider: null,
      expected: <String, Object?>{
        'browser': null,
        'os': 'android',
        'name': null,
      },
    ),
    (
      name: 'reports unknown desktop OS if its platform source fails',
      kind: 'desktop',
      provider: () async => throw StateError('no platform'),
      expected: <String, Object?>{'browser': null, 'os': null, 'name': null},
    ),
  ]) {
    test(c.name, () async {
      final custody = Custody(), key = FakeKeystore(), device = Store();
      key.der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
      Map<String, dynamic>? claimBody;
      Future<({int status, Map<String, dynamic>? body})> post(
        String path,
        Map<String, dynamic> b,
      ) async {
        if (path.endsWith('/time')) return (status: 404, body: null);
        if (path.endsWith('/begin')) {
          return (
            status: 200,
            body: {
              'requestId': 'abcdefghijkl',
              'rendezvous': 'otpda_${'A' * 55}',
              'number': '123456',
              'expiresAt': 500000,
            },
          );
        }
        claimBody = b;
        return (
          status: 200,
          body: {
            'outcome': 'claimed',
            'kind': c.kind,
            'deviceId': 'mnopqrstuvwx',
            'access': 'otpda_${'B' * 55}',
            'accessExpiresAt': 600000,
          },
        );
      }

      final r = NativePhoneRequester(
        post: post,
        key: key,
        custody: custody,
        deviceStore: device,
        clientKind: c.kind,
        platform: c.provider,
        now: () => 1000,
      );
      await r.start();
      final session = await r.claim();
      expect(session.deviceId, 'mnopqrstuvwx');
      expect(claimBody!['platform'], c.expected);
      expect(claimBody!.containsKey('platform'), isTrue);
    });
  }
}
