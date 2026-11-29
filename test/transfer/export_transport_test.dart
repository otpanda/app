import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/foreground_settle.dart';
import 'package:otpanda_client/native/native_passkey.dart';
import 'package:otpanda_client/transfer/export_plan.dart';
import 'package:otpanda_client/transfer/export_routes.dart';
import 'package:otpanda_client/transfer/export_seal.dart';
import 'package:otpanda_client/transfer/export_transport.dart';
import 'package:otpanda_client/transfer/sealed_export_source.dart';

Map<String, dynamic> _fx() => jsonDecode(
  File('test/transfer/fixtures/export-scenario.json').readAsStringSync(),
) as Map<String, dynamic>;

final _tok = 'otpda_${'A' * 55}';
final _ch = 'B' * 43;
const _now = 1000000;

class _Pk implements PasskeyAssertionSource {
  _Pk([
    this.reply = '{"id":"c","rawId":"c","type":"public-key","response":{"clientDataJSON":"a","authenticatorData":"b","signature":"c","userHandle":null}}',
  ]);
  String? reply;
  int calls = 0;
  String? last;
  @override
  bool get available => true;
  @override
  Future<String?> get(String requestJson) async {
    calls++;
    last = requestJson;
    return reply;
  }
}

class _Server {
  _Server(this.s);
  final Map<String, dynamic> s;
  final posts = <(String, Map<String, dynamic>)>[];
  int beginStatus = 200, finishStatus = 200;
  String? beginError, finishError;
  Map<String, dynamic>? beginOverride;
  Future<({int status, Map<String, dynamic>? body})> post(
    String path,
    Map<String, dynamic> body,
  ) async {
    posts.add((path, jsonDecode(jsonEncode(body)) as Map<String, dynamic>));
    if (path.endsWith('export-begin')) {
      if (beginStatus != 200) {
        return (status: beginStatus, body: {'error': beginError});
      }
      return (
        status: 200,
        body:
            beginOverride ??
            {
              'token': _tok,
              'options': {
                'rpId': 'otpanda.github.io',
                'userVerification': 'required',
                'challenge': _ch,
                'allowCredentials': [
                  {'id': 'abc'},
                ],
              },
              'expiresAt': _now + 60000,
              'ownerId': s['owner'],
              'deviceId': s['device'],
              'generation': s['generation'],
              'entries': s['begin'],
              'unavailable': <String>[],
            },
      );
    }
    if (finishStatus != 200) {
      return (status: finishStatus, body: {'error': finishError});
    }
    return (status: 200, body: s['response'] as Map<String, dynamic>);
  }
}

void main() {
  var s = _fx();
  setUp(() => s = _fx());
  ExportEphemeralKey key() => ExportEphemeralKey.fromScalarForTest(
    BigInt.parse(hex(unb64u(s['clientScalar'] as String)), radix: 16),
  );
  PasskeyExportTransport transport(
    _Server sv,
    _Pk pk, {
    bool live = true,
    ExportIdentity? Function()? who,
  }) => PasskeyExportTransport(
    post: sv.post,
    passkeys: pk,
    current: () async => live,
    identity: () async =>
        (who ??
        () => ExportIdentity.native(
          ownerId: s['owner'] as String,
          deviceId: s['device'] as String,
          generation: s['generation'] as int,
        ))(),
    nowMs: () => _now,
  );

  group('allow-list is exact and separate from import', () {
    final k = key().publicBase64Url;
    final ver = 'a' * 64;
    Map<String, dynamic> fin({List? entries}) => {
      'ephemeralKey': k,
      'entries':
          entries ??
          [
            {'entryId': 'a', 'version': ver},
            {'entryId': 'b', 'version': ver},
          ],
      'token': 't',
      'response': {'id': 'x'},
    };
    test('accepts the real shapes', () {
      expect(
        exportRequestAllowed('/v1/manage/totp/export-begin', {
          'ephemeralKey': k,
        }),
        isTrue,
      );
      expect(
        exportRequestAllowed('/v1/manage/totp/export-begin', {
          'ephemeralKey': k,
          'entryIds': ['a', 'b'],
        }),
        isTrue,
      );
      expect(
        exportRequestAllowed('/v1/manage/totp/export-finish', fin()),
        isTrue,
      );
    });
    test('refuses everything else', () {
      const b = '/v1/manage/totp/export-begin',
          f = '/v1/manage/totp/export-finish';
      expect(
        exportRequestAllowed('/v1/manage/totp/batch-begin', {
          'ephemeralKey': k,
        }),
        isFalse,
      );
      expect(
        exportRequestAllowed('/v1/manage/totp/export', {'ephemeralKey': k}),
        isFalse,
      );
      expect(exportRequestAllowed(b, {}), isFalse);
      expect(
        exportRequestAllowed(b, {'ephemeralKey': k, 'protocol': 2}),
        isFalse,
      );
      expect(exportRequestAllowed(b, {'ephemeralKey': 'short'}), isFalse);
      expect(
        exportRequestAllowed(b, {'ephemeralKey': k, 'entryIds': []}),
        isFalse,
      );
      expect(
        exportRequestAllowed(b, {
          'ephemeralKey': k,
          'entryIds': ['a', 'a'],
        }),
        isFalse,
      );
      expect(
        exportRequestAllowed(b, {
          'ephemeralKey': k,
          'entryIds': ['bad id'],
        }),
        isFalse,
      );
      expect(
        exportRequestAllowed(b, {
          'ephemeralKey': k,
          'entryIds': List.generate(201, (i) => 'e$i'),
        }),
        isFalse,
      );
      expect(
        exportRequestAllowed(b, {
          'ephemeralKey': k,
          'entryIds': List.generate(200, (i) => 'e$i'),
        }),
        isTrue,
      );
      expect(exportRequestAllowed(f, {...fin(), 'extra': 1}), isFalse);
      expect(exportRequestAllowed(f, {...fin()}..remove('token')), isFalse);
      expect(exportRequestAllowed(f, fin(entries: [])), isFalse);
      expect(
        exportRequestAllowed(
          f,
          fin(
            entries: [
              {'entryId': 'b', 'version': ver},
              {'entryId': 'a', 'version': ver},
            ],
          ),
        ),
        isFalse,
      );
      expect(
        exportRequestAllowed(
          f,
          fin(
            entries: [
              {'entryId': 'a', 'version': 'short'},
            ],
          ),
        ),
        isFalse,
      );
      expect(
        exportRequestAllowed(
          f,
          fin(
            entries: [
              {'entryId': 'a', 'version': ver, 'x': 1},
            ],
          ),
        ),
        isFalse,
      );
    });
  });

  test('real transport + real source + real opener: one prompt, one finish, no seed in requests', () async {
    final sv = _Server(s), pk = _Pk();
    final src = SealedSeedExportSource(transport(sv, pk), newKey: key);
    final entries = await src.exportEntries();
    expect(entries, isNotEmpty);
    expect(pk.calls, 1);
    expect(pk.last, contains('"userVerification":"required"'));
    expect(
      [for (final p in sv.posts) p.$1],
      ['/v1/manage/totp/export-begin', '/v1/manage/totp/export-finish'],
    );
    final fin = sv.posts[1].$2;
    expect(fin['token'], _tok);
    expect((fin['entries'] as List).length, (s['begin'] as List).length);
    for (final e in entries) {
      e.dispose();
    }
  });

  test('cancelled passkey sends no finish and shows nothing', () async {
    final sv = _Server(s), pk = _Pk(null);
    final src = SealedSeedExportSource(transport(sv, pk), newKey: key);
    await expectLater(src.exportEntries(), throwsA(isA<ExportAuthException>()));
    expect(sv.posts.length, 1);
  });

  test('begin refusals map to typed outcomes, nothing prompts', () async {
    for (final (status, err, matcher) in <(int, String, Matcher)>[
      (413, 'too_many', isA<ExportTooManyException>()),
      (409, 'passkey_required', isA<ExportRefusedException>()),
      (409, 'nothing_to_export', isA<ExportRefusedException>()),
      (429, 'rate_limited', isA<ExportRefusedException>()),
      (400, 'invalid_request', isA<ExportRefusedException>()),
      (503, 'unavailable', isA<StateError>()),
    ]) {
      final sv = _Server(s)
        ..beginStatus = status
        ..beginError = err;
      final pk = _Pk();
      final src = SealedSeedExportSource(transport(sv, pk), newKey: key);
      await expectLater(
        src.exportEntries(),
        throwsA(matcher),
        reason: '$status',
      );
      expect(pk.calls, 0);
    }
  });

  test('finish failures: changed, reauth, lost reply; never resent', () async {
    for (final (status, err, matcher) in <(int, String, Matcher)>[
      (409, 'changed', isA<ExportChangedException>()),
      (403, 'reauthenticate', isA<ExportAuthException>()),
      (401, 'unauthorized', isA<ExportAuthException>()),
      (503, 'unavailable', isA<StateError>()),
    ]) {
      final sv = _Server(s)
        ..finishStatus = status
        ..finishError = err;
      final pk = _Pk();
      final src = SealedSeedExportSource(transport(sv, pk), newKey: key);
      await expectLater(
        src.exportEntries(),
        throwsA(matcher),
        reason: '$status',
      );
      expect(sv.posts.where((p) => p.$1.endsWith('export-finish')).length, 1);
      expect(pk.calls, 1);
    }
  });

  test('server begin shape violations fail before the prompt', () async {
    final good = _Server(s);
    final first = (await good.post('/v1/manage/totp/export-begin', {
      'ephemeralKey': key().publicBase64Url,
    })).body!;
    final entries = (first['entries'] as List).cast<Map>();
    for (final bad in <Map<String, dynamic>>[
      {...first, 'entries': entries.reversed.toList()},
      {...first, 'generation': '1'},
      {...first, 'entries': <Map>[]},
      {
        ...first,
        'entries': [
          {...entries.first, 'version': 'x'},
        ],
      },
    ]) {
      final sv = _Server(s)..beginOverride = bad;
      final pk = _Pk();
      final src = SealedSeedExportSource(transport(sv, pk), newKey: key);
      await expectLater(src.exportEntries(), throwsA(anything));
      expect(pk.calls, 0);
    }
  });

  test('identity change cancels without prompting or opening', () async {
    final sv = _Server(s), pk = _Pk();
    final src = SealedSeedExportSource(
      transport(sv, pk, live: false),
      newKey: key,
    );
    await expectLater(src.exportEntries(), throwsA(isA<ExportAuthException>()));
    expect(sv.posts, isEmpty);
    expect(pk.calls, 0);
  });

  test(
    'verified session namespace binds owner and device without raw device',
    () async {
      final good = exportSessionNamespace(
        s['owner'] as String,
        s['device'] as String,
      );
      // Known vector: sha256('otpanda-session-id-v1\no\nd').
      expect(
        exportSessionNamespace('owner-abc', 'device-xyz'),
        'c5492f232ef0f7390192ccbc71b7412c7ae4cf507dda082f92ec4df2e8c3e918',
      );
      final sv0 = _Server(s), pk0 = _Pk();
      final ok = await SealedSeedExportSource(
        transport(
          sv0,
          pk0,
          who: () => ExportIdentity.web(
            ownerId: s['owner'] as String,
            sessionId: good,
          ),
        ),
        newKey: key,
      ).exportEntries();
      expect(ok, isNotEmpty);
      expect(pk0.calls, 1);
      for (final who in <ExportIdentity Function()>[
        () => ExportIdentity.web(
          ownerId: s['owner'] as String,
          sessionId: exportSessionNamespace(
            s['owner'] as String,
            'other-device',
          ),
        ),
        () => ExportIdentity.web(ownerId: 'someone-else', sessionId: good),
        () => ExportIdentity.web(
          ownerId: s['owner'] as String,
          sessionId: 'x' * 64,
        ),
        () => ExportIdentity.web(ownerId: s['owner'] as String, sessionId: ''),
        () => ExportIdentity.web(
          ownerId: s['owner'] as String,
          sessionId: good.toUpperCase(),
        ),
      ]) {
        final sv = _Server(s), pk = _Pk();
        await expectLater(
          SealedSeedExportSource(
            transport(sv, pk, who: who),
            newKey: key,
          ).exportEntries(),
          throwsA(
            isA<ExportRefusedException>().having(
              (e) => e.reason,
              'reason',
              ExportRefusal.identityMismatch,
            ),
          ),
        );
        expect(pk.calls, 0);
        expect(sv.posts.length, 1, reason: 'no finish');
      }
    },
  );

  test('begin naming another owner, device or generation is refused before the prompt', () async {
    for (final who in <ExportIdentity? Function()>[
      () => ExportIdentity.native(
        ownerId: 'someone-else',
        deviceId: s['device'] as String,
        generation: s['generation'] as int,
      ),
      () => ExportIdentity.native(
        ownerId: s['owner'] as String,
        deviceId: 'other-device',
        generation: s['generation'] as int,
      ),
      () => ExportIdentity.native(
        ownerId: s['owner'] as String,
        deviceId: s['device'] as String,
        generation: (s['generation'] as int) + 1,
      ),
    ]) {
      final sv = _Server(s), pk = _Pk();
      final src = SealedSeedExportSource(
        transport(sv, pk, who: who),
        newKey: key,
      );
      await expectLater(
        src.exportEntries(),
        throwsA(
          isA<ExportRefusedException>().having(
            (e) => e.reason,
            'reason',
            ExportRefusal.identityMismatch,
          ),
        ),
      );
      expect(pk.calls, 0);
      expect(sv.posts.length, 1, reason: 'no finish');
    }
  });

  test('no verified session at begin: cancelled, no prompt', () async {
    final sv = _Server(s), pk = _Pk();
    final src = SealedSeedExportSource(
      transport(sv, pk, who: () => null),
      newKey: key,
    );
    await expectLater(src.exportEntries(), throwsA(isA<ExportAuthException>()));
    expect(pk.calls, 0);
  });

  test('unavailable ids from begin are counted on the source', () async {
    final sv = _Server(s);
    final first = (await sv.post('/v1/manage/totp/export-begin', {
      'ephemeralKey': key().publicBase64Url,
    })).body!;
    sv.posts.clear();
    sv.beginOverride = {
      ...first,
      'unavailable': ['x1', 'x2'],
    };
    final src = SealedSeedExportSource(transport(sv, _Pk()), newKey: key);
    final entries = await src.exportEntries();
    expect(src.unavailableCount, 2);
    for (final e in entries) {
      e.dispose();
    }
  });

  // The passkey sheet returns its result before Flutter reports `resumed`:
  // `inactive` at the moment get() returns, `resumed` a moment later.
  group('result arrives before resumed', () {
    _Server sv0() => _Server(s);
    _Pk racing(ForegroundSettle fg, {Duration? resumeAfter}) {
      final pk = _RacingPk(fg, resumeAfter);
      return pk;
    }

    PasskeyExportTransport withCurrent(
      _Server sv,
      _Pk pk,
      Future<bool> Function() current,
    ) => PasskeyExportTransport(
      post: sv.post,
      passkeys: pk,
      current: current,
      identity: () async => ExportIdentity.native(
        ownerId: s['owner'] as String,
        deviceId: s['device'] as String,
        generation: s['generation'] as int,
      ),
      nowMs: () => _now,
    );

    test(
      'OLD behaviour: a plain foreground check cancels a good result',
      () async {
        final fg = ForegroundSettle();
        final sv = sv0();
        final src = SealedSeedExportSource(
          withCurrent(
            sv,
            racing(fg, resumeAfter: const Duration(milliseconds: 50)),
            () async => fg.resumed,
          ),
          newKey: key,
        );
        await expectLater(
          src.exportEntries(),
          throwsA(
            isA<ExportAuthException>().having(
              (e) => e.outcome,
              'outcome',
              ExportAuthOutcome.cancelled,
            ),
          ),
        );
        expect(
          sv.posts.map((p) => p.$1).where((x) => x.endsWith('finish')),
          isEmpty,
        );
      },
    );

    test('settled foreground waits for resume, then finishes once', () async {
      final fg = ForegroundSettle();
      final sv = sv0();
      Future<bool> current() async {
        await fg.settled();
        return fg.resumed;
      }

      final src = SealedSeedExportSource(
        withCurrent(
          sv,
          racing(fg, resumeAfter: const Duration(milliseconds: 50)),
          current,
        ),
        newKey: key,
      );
      final entries = await src.exportEntries();
      expect(entries, isNotEmpty);
      expect(
        sv.posts.map((p) => p.$1).where((x) => x.endsWith('finish')).length,
        1,
      );
      for (final e in entries) {
        e.dispose();
      }
    });

    test(
      'never resumes: still cancelled after the bounded wait, no finish',
      () async {
        final fg = ForegroundSettle(timeout: const Duration(milliseconds: 100));
        final sv = sv0();
        Future<bool> current() async {
          await fg.settled();
          return fg.resumed;
        }

        final src = SealedSeedExportSource(
          withCurrent(sv, racing(fg), current),
          newKey: key,
        );
        await expectLater(
          src.exportEntries(),
          throwsA(
            isA<ExportAuthException>().having(
              (e) => e.outcome,
              'outcome',
              ExportAuthOutcome.cancelled,
            ),
          ),
        );
        expect(
          sv.posts.map((p) => p.$1).where((x) => x.endsWith('finish')),
          isEmpty,
        );
      },
    );
  });
}

class _RacingPk extends _Pk {
  _RacingPk(this.fg, this.resumeAfter);
  final ForegroundSettle fg;
  final Duration? resumeAfter;
  @override
  Future<String?> get(String requestJson) async {
    final r = await super.get(requestJson);
    fg.update(AppLifecycleState.inactive);
    if (resumeAfter != null) {
      Future<void>.delayed(
        resumeAfter!,
        () => fg.update(AppLifecycleState.resumed),
      );
    }
    return r;
  }
}
