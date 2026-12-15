import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/android_seed_custody.dart';
import 'package:otpanda_client/offline_totp.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('custody-test');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AndroidSeedCustody custody;
  setUp(() {
    custody = AndroidSeedCustody(channel: channel);
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));
  testWidgets('channel timeout is unavailable, never a fresh owner default', (
    t,
  ) async {
    final pending = Completer<Object?>();
    messenger.setMockMethodCallHandler(channel, (c) => pending.future);
    Object? failure;
    final request = custody.readOwnerState('owner').catchError((Object e) {
      failure = e;
      return const CustodyOwnerState(epoch: 99, enabled: false);
    });
    await t.pump(const Duration(seconds: 16));
    await request;
    expect(
      failure,
      isA<CustodyException>().having(
        (e) => e.error,
        'error',
        CustodyError.unavailable,
      ),
    );
    pending.complete({'epoch': 0, 'enabled': true});
    await t.pump();
  });
  test(
    'display channel only accepts reuse for an exact lease request',
    () async {
      final lease = List.filled(64, '0').join();
      const req = BatchCodeRequest(
        entryId: 'entry',
        seedVersion: 7,
        unixSeconds: 59,
      );
      Map<String, Object?> result(Map<String, Object?> payload) => {
        'entry': 'entry',
        'unixSeconds': 59,
        ...payload,
      };
      Future<DisplayCodeCheck> run(String? previous, Object? reply) async {
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'readDisplayBatch');
          expect(call.arguments, {
            'owner': 'owner',
            'items': [
              {
                'entry': 'entry',
                'seedVersion': 7,
                'unixSeconds': 59,
                'lease': previous,
              },
            ],
          });
          return reply;
        });
        return (await custody.readDisplayBatch('owner', [
          (code: req, lease: previous),
        ])).single;
      }

      expect(
        await run(null, [
          result({'code': '123456', 'lease': lease}),
        ]),
        isA<DisplayCodeDerived>(),
      );
      expect(
        await run(lease, [
          result({'reused': true}),
        ]),
        isA<DisplayCodeReused>(),
      );
      expect(
        await run(lease, [
          result({'error': 'LOCKED'}),
        ]),
        isA<DisplayCodeDenied>(),
      );
      await expectLater(
        run(null, [
          result({'reused': true}),
        ]),
        throwsA(isA<CustodyException>()),
      );
      await expectLater(
        run(lease, [
          result({'reused': true, 'unixSeconds': 60}),
        ]),
        throwsA(isA<CustodyException>()),
      );
      await expectLater(
        run(lease, [
          result({'code': '123456', 'lease': lease}),
        ]),
        throwsA(isA<CustodyException>()),
      );
    },
  );
  test('owner state is strict, read-only metadata', () async {
    messenger.setMockMethodCallHandler(channel, (c) async {
      expect(c.method, 'readOwnerState');
      expect(c.arguments, {'owner': 'owner'});
      return {'epoch': 4, 'enabled': false};
    });
    final state = await custody.readOwnerState('owner');
    expect(state.epoch, 4);
    expect(state.enabled, false);
    for (final value in [
      {'epoch': -1, 'enabled': true},
      {'epoch': 1.5, 'enabled': true},
      {'epoch': 0, 'enabled': 'true'},
      {'epoch': 0, 'enabled': true, 'extra': 0},
    ]) {
      messenger.setMockMethodCallHandler(channel, (c) async => value);
      await expectLater(
        custody.readOwnerState('owner'),
        throwsA(isA<CustodyException>()),
      );
    }
  });
  test(
    'catalog strict nested shape and lifecycle purge effective epoch',
    () async {
      Map<String, Object?> row() => {
        'entry': 'entry',
        'seedVersion': 3,
        'epoch': 4,
        'algorithm': 'sha256',
        'digits': 7,
        'periodSeconds': 30,
        'protection': 'software',
        'floor': 3,
        'minAcceptedVersion': 2,
      };
      Map<String, Object?> catalog() => {
        'epoch': 4,
        'enabled': true,
        'entries': [row()],
        'pendingPurge': ['old'],
      };
      Object? reply = catalog();
      messenger.setMockMethodCallHandler(channel, (c) async => reply);
      final result = await custody.readCatalog('owner');
      expect(result.entries.single.seedVersion, 3);
      expect(result.pendingPurge, ['old']);
      for (final bad in [
        {...catalog(), 'extra': 0},
        {
          ...catalog(),
          'entries': [row(), row()],
        },
        {
          ...catalog(),
          'pendingPurge': ['old', 'old'],
        },
        {
          ...catalog(),
          'entries': [
            {...row(), 'extra': 0},
          ],
        },
        {
          ...catalog(),
          'entries': [
            {...row(), 'algorithm': 'md5'},
          ],
        },
        {
          ...catalog(),
          'entries': [
            {...row(), 'epoch': 3},
          ],
        },
        {
          ...catalog(),
          'entries': [
            {...row(), 'protection': 'OS ENCRYPTED'},
          ],
        },
        {
          ...catalog(),
          'entries': [
            {...row(), 'periodSeconds': 0},
          ],
        },
        {
          ...catalog(),
          'entries': [
            {...row(), 'digits': 11},
          ],
        },
        {...catalog(), 'enabled': false},
        {...catalog(), 'pendingPurge': List.filled(5001, 'x')},
      ]) {
        reply = bad;
        await expectLater(
          custody.readCatalog('owner'),
          throwsA(isA<CustodyException>()),
        );
      }
      reply = {'purged': false, 'epoch': 7};
      final purge = await custody.purgeOwner('owner', epoch: 4);
      expect(purge.epoch, 7);
      expect(purge.purged, false);
      for (final bad in [
        {'purged': true, 'epoch': 3},
        {'purged': true, 'epoch': 4, 'extra': 0},
        {'purged': 'true', 'epoch': 4},
        {'purged': true, 'epoch': custodyMaxSafeInt},
      ]) {
        reply = bad;
        await expectLater(
          custody.purgeOwner('owner', epoch: 4),
          throwsA(isA<CustodyException>()),
        );
      }
      messenger.setMockMethodCallHandler(
        channel,
        (c) async => throw PlatformException(code: 'EPOCH_MISMATCH'),
      );
      await expectLater(
        custody.clearOwner('owner', epoch: 9),
        throwsA(
          isA<CustodyException>().having(
            (e) => e.error,
            'error',
            CustodyError.epochMismatch,
          ),
        ),
      );
    },
  );
  test('measured software protection is not upgraded to hardware', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (c) async => {'protection': 'OS_ENCRYPTED', 'reason': null},
    );
    expect(
      (await custody.capability()).protection,
      CustodyProtection.osEncrypted,
    );
  });
  test('provision exact wire shape and caller bytes preserved', () async {
    final seed = Uint8List.fromList(List.filled(20, 1));
    messenger.setMockMethodCallHandler(channel, (c) async {
      expect(c.method, 'provision');
      expect((c.arguments as Map).keys.toSet(), {
        'owner',
        'entry',
        'seedVersion',
        'algorithm',
        'digits',
        'periodSeconds',
        'seed',
        'epoch',
      });
      expect(c.arguments['algorithm'], 'sha256');
      expect(c.arguments['seed'], seed);
      return null;
    });
    await custody.provision(
      ownerId: 'owner',
      entryId: 'entry',
      seedVersion: 1,
      algorithm: OtpAlgorithm.sha256,
      digits: 8,
      period: 30,
      seed: seed,
      epoch: 0,
    );
    expect(seed, everyElement(1));
  });
  test('all platform errors map without private diagnostic text', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (c) async => throw PlatformException(
        code: 'METADATA_UNAVAILABLE',
        message: 'private',
      ),
    );
    await expectLater(
      custody.clearOwner('owner', epoch: 0),
      throwsA(
        isA<CustodyException>().having(
          (e) => e.error,
          'error',
          CustodyError.metadataUnavailable,
        ),
      ),
    );
  });
  test('malformed and unknown native answers fail closed', () async {
    for (final answer in [
      null,
      {'protection': 'HARDWARE', 'reason': null},
      {'protection': 'OS_ENCRYPTED', 'reason': null, 'seed': 'x'},
    ]) {
      messenger.setMockMethodCallHandler(channel, (c) async => answer);
      await expectLater(custody.capability(), throwsA(isA<CustodyException>()));
    }
  });
  test('clear requires durable denied flag, not just purged', () async {
    for (final denied in [false, null]) {
      messenger.setMockMethodCallHandler(
        channel,
        (c) async => {'denied': denied, 'purged': true},
      );
      await expectLater(
        custody.clearOwner('owner', epoch: 0),
        throwsA(isA<CustodyException>()),
      );
    }
    messenger.setMockMethodCallHandler(
      channel,
      (c) async => {'denied': true, 'purged': false},
    );
    expect((await custody.clearOwner('owner', epoch: 0)).purged, false);
  });
  test('generate never accepts non-code or empty answers', () async {
    for (final answer in ['', null, 123456]) {
      messenger.setMockMethodCallHandler(channel, (c) async => answer);
      await expectLater(
        custody.generate(
          ownerId: 'owner',
          entryId: 'entry',
          seedVersion: 1,
          unixSeconds: 59,
        ),
        throwsA(isA<CustodyException>()),
      );
    }
    messenger.setMockMethodCallHandler(channel, (c) async => '012345');
    expect(
      await custody.generate(
        ownerId: 'owner',
        entryId: 'entry',
        seedVersion: 1,
        unixSeconds: 59,
      ),
      '012345',
    );
  });
  test('generateBatch maps per-item codes and errors in order', () async {
    messenger.setMockMethodCallHandler(channel, (c) async {
      expect(c.method, 'generateBatch');
      expect(c.arguments, {
        'owner': 'owner',
        'items': [
          {'entry': 'a', 'seedVersion': 1, 'unixSeconds': 59},
          {'entry': 'b', 'seedVersion': 2, 'unixSeconds': 59},
        ],
      });
      return [
        {'entry': 'a', 'unixSeconds': 59, 'code': '123456'},
        {'entry': 'b', 'unixSeconds': 59, 'error': 'LOCKED'},
      ];
    });
    final results = await custody.generateBatch('owner', const [
      BatchCodeRequest(entryId: 'a', seedVersion: 1, unixSeconds: 59),
      BatchCodeRequest(entryId: 'b', seedVersion: 2, unixSeconds: 59),
    ]);
    expect(results, hasLength(2));
    expect(results[0].value, '123456');
    expect(results[0].error, isNull);
    expect(results[1].value, isNull);
    expect(results[1].error!.error, CustodyError.locked);
  });
  test('generateBatch refuses a mismatched or malformed reply', () async {
    for (final answer in [
      [
        {'entry': 'other', 'unixSeconds': 59, 'code': '123456'},
      ],
      [
        {'entry': 'a', 'unixSeconds': 59},
      ],
      [
        {'entry': 'a', 'unixSeconds': 59, 'code': ''},
      ],
      [
        {'entry': 'a', 'unixSeconds': 59, 'error': 'NOT_A_ERROR'},
      ],
      <Object?>[],
    ]) {
      messenger.setMockMethodCallHandler(channel, (c) async => answer);
      await expectLater(
        custody.generateBatch('owner', const [
          BatchCodeRequest(entryId: 'a', seedVersion: 1, unixSeconds: 59),
        ]),
        throwsA(isA<CustodyException>()),
      );
    }
  });
}
