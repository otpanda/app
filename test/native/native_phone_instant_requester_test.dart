import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_phone_requester.dart';

import 'native_auth_test.dart' show FakeKeystore;
import 'native_phone_requester_test.dart' show Custody, Store;

typedef Resp = ({int status, Map<String, dynamic>? body});
typedef Post = Future<Resp> Function(String, Map<String, dynamic>);

NativePhoneRequester _req(Post post, {Custody? custody}) {
  final key = FakeKeystore()
    ..der = Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
  return NativePhoneRequester(
    key: key,
    custody: custody ?? Custody(),
    deviceStore: Store(),
    now: () => 1000,
    post: post,
  );
}

Resp _begun(int n) => (
  status: 200,
  body: {
    'requestId': 'abcdefghij${n.toString().padLeft(2, '0')}',
    'rendezvous': 'otpda_${'A' * 55}',
    'expiresAt': 500000,
    'serverNow': 1000,
  },
);

void main() {
  test(
    'begin sends instant:true and never asks for a number (synthetic post)',
    () async {
      final paths = <String>[];
      Map<String, dynamic>? begin;
      final c = _req((p, b) async {
        paths.add(p);
        if (p.endsWith('/time')) return (status: 404, body: null);
        begin = b;
        return _begun(1);
      });
      final r = await c.start();
      expect(begin!['instant'], true);
      expect(
        begin!.keys.toSet(),
        containsAll(['request_key_jwk', 'challenge', 'instant']),
      );
      expect(r.number, isNull);
      expect(paths.where((p) => p.endsWith('/answer')), isEmpty);
    },
  );

  test('begin 426 is phone_update_required', () async {
    final c = _req((p, b) async {
      if (p.endsWith('/time')) return (status: 200, body: {'serverNow': 1000});
      return (status: 426, body: <String, dynamic>{'error': 'update'});
    });
    await expectLater(
      c.start(),
      throwsA(
        isA<NativeAuthException>().having(
          (e) => e.kind,
          'kind',
          'phone_update_required',
        ),
      ),
    );
  });

  test(
    'begin 400 on a legacy API (/time 404) is phone_server_update_required',
    () async {
      final c = _req((p, b) async {
        if (p.endsWith('/time')) return (status: 404, body: null);
        return (status: 400, body: <String, dynamic>{});
      });
      await expectLater(
        c.start(),
        throwsA(
          isA<NativeAuthException>().having(
            (e) => e.kind,
            'kind',
            'phone_server_update_required',
          ),
        ),
      );
    },
  );

  test('begin 400 on a current API (/time 200) stays the generic refusal (cannot diagnose)', () async {
    final c = _req((p, b) async {
      if (p.endsWith('/time')) return (status: 200, body: {'serverNow': 1000});
      return (status: 400, body: <String, dynamic>{});
    });
    await expectLater(
      c.start(),
      throwsA(
        isA<NativeAuthException>().having(
          (e) => e.kind,
          'kind',
          'phone_request_refused',
        ),
      ),
    );
  });

  test('begin 500 with a legacy /time is the update error only for the refusal class; 404/time-less transport stays as is', () async {
    final c = _req((p, b) async {
      if (p.endsWith('/time')) return (status: 404, body: null);
      return (status: 500, body: null);
    });
    // 500 is a refusal class too; with /time 404 the typed update error is
    // the documented v3 behaviour. Pinned so a change is deliberate.
    await expectLater(
      c.start(),
      throwsA(
        isA<NativeAuthException>().having(
          (e) => e.kind,
          'kind',
          'phone_server_update_required',
        ),
      ),
    );
  });

  // Persisted-record handling: status answer decides whether the old record is discarded.
  Future<({Custody custody, int begins, String id})> resume(
    Resp? Function(String) status,
  ) async {
    final custody = Custody();
    var n = 1;
    final first = _req((p, b) async {
      if (p.endsWith('/time')) return (status: 404, body: null);
      return _begun(n++);
    }, custody: custody);
    final one = await first.start();
    var begins = 0;
    final second = _req((p, b) async {
      if (p.endsWith('/time')) return (status: 404, body: null);
      if (p.endsWith('/status')) {
        final r = status(p);
        if (r == null) throw StateError('network');
        return r;
      }
      begins++;
      return _begun(n++);
    }, custody: custody);
    final two = await second.start();
    return (
      custody: custody,
      begins: begins,
      id: two.requestId == one.requestId ? 'same' : 'new',
    );
  }

  test('legacy record (status instant:false) is discarded and a fresh instant request begins', () async {
    final r = await resume(
      (p) => (status: 200, body: {'status': 'pending', 'instant': false}),
    );
    expect(r.begins, 1);
    expect(r.id, 'new');
  });

  test(
    'instant record (instant:true) is kept and resumed, no new begin',
    () async {
      final r = await resume(
        (p) => (status: 200, body: {'status': 'pending', 'instant': true}),
      );
      expect(r.begins, 0);
      expect(r.id, 'same');
    },
  );

  test('unknown answer (no instant field) keeps the record', () async {
    final r = await resume((p) => (status: 200, body: {'status': 'pending'}));
    expect(r.begins, 0);
    expect(r.id, 'same');
  });

  test('status error (500 / thrown) keeps the record', () async {
    for (final f in <Resp? Function(String)>[
      (p) => (status: 500, body: null),
      (p) => null,
    ]) {
      final r = await resume(f);
      expect(r.begins, 0);
      expect(r.id, 'same');
    }
  });
}
