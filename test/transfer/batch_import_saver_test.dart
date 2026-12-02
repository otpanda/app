import 'dart:async';

import 'package:otpanda_client/import_recovery_journal.dart';
import 'package:otpanda_client/native/native_device_routes.dart'
    show DevicePost;
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/transfer/batch_import_saver.dart';
import 'package:otpanda_client/transfer/import_review.dart';

import 'dart:typed_data';

class Journal implements ImportJournal {
  ImportAttempt? value;
  @override
  Future<ImportAttempt?> read() async => value;
  @override
  Future<bool> claim(ImportAttempt r) async {
    if (value != null) return false;
    value = r;
    return true;
  }

  @override
  Future<bool> replace(ImportAttempt r, ImportAttempt n) async {
    if (value?.encode() != r.encode()) return false;
    value = n;
    return true;
  }

  @override
  Future<bool> clear(ImportAttempt r) async {
    if (value?.encode() != r.encode()) return false;
    value = null;
    return true;
  }
}

BatchImportSaver makeSaver({
  required DevicePost post,
  required Future<bool> Function() current,
  int Function()? nowMs,
}) => BatchImportSaver(
  post: post,
  current: current,
  nowMs: nowMs,
  recovery: ImportRecoveryBarrier(
    journal: Journal(),
    ownerId: 'owner',
    deviceId: 'device',
    current: current,
    fence: (body) => post('/v1/manage/totp/batch-outcome', body),
  ),
);

void main() {
  test('old review acknowledgement cannot acknowledge the next explicitly saved result', () async {
    final j = Journal();
    final saver = BatchImportSaver(
      post: (p, b) async => (
        status: 201,
        body: <String, dynamic>{
          'protocol': 3,
          'status': 'saved',
          'entryIds': ['one'],
        },
      ),
      current: () async => true,
      recovery: ImportRecoveryBarrier(
        journal: j,
        ownerId: 'owner',
        deviceId: 'device',
        current: () async => true,
        fence: (b) async => (status: 500, body: null),
      ),
    );
    final selection = [
      OtpAccount(
        issuer: null,
        accountName: 'a',
        secret: Uint8List.fromList(List.filled(20, 42)),
      ),
    ];
    expect(await saver.save(selection), ImportSaveOutcome.saved);
    final ackA = saver.captureShownAcknowledgement();
    expect(await ackA(), true);
    expect(await saver.save(selection), ImportSaveOutcome.saved);
    final second = j.value!.encode();
    final ackB = saver.captureShownAcknowledgement();
    expect(await ackA(), false);
    expect(j.value?.encode(), second);
    expect(await ackB(), true);
    expect(j.value, null);
  });

  test('acknowledgement cannot clear a different terminal than the presented attempt', () async {
    final j = Journal();
    final saver = BatchImportSaver(
      post: (p, b) async => (
        status: 201,
        body: <String, dynamic>{
          'protocol': 3,
          'status': 'saved',
          'entryIds': ['one'],
        },
      ),
      current: () async => true,
      recovery: ImportRecoveryBarrier(
        journal: j,
        ownerId: 'owner',
        deviceId: 'device',
        current: () async => true,
        fence: (b) async => (status: 500, body: null),
      ),
    );
    expect(
      await saver.save([
        OtpAccount(
          issuer: null,
          accountName: 'a',
          secret: Uint8List.fromList(List.filled(20, 42)),
        ),
      ]),
      ImportSaveOutcome.saved,
    );
    final other = ImportAttempt(
      ownerId: 'owner',
      deviceId: 'device',
      nonce: 'v2:${'Z' * 32}',
      admissionId: 'C' * 32,
      count: 1,
    ).terminal('fenced');
    j.value = other;
    expect(await saver.acknowledgeShown(), false);
    expect(j.value?.encode(), other.encode());
    expect(await saver.reconcile(), ImportSaveOutcome.unknown);
  });

  test(
    'seeded terminal plus invalid selection never acknowledges unseen result',
    () async {
      for (final outcome in ['saved', 'fenced']) {
        final rec = ImportAttempt(
          ownerId: 'owner',
          deviceId: 'device',
          nonce: 'v2:${'A' * 32}',
          admissionId: 'B' * 32,
          count: 1,
        ).terminal(outcome);
        final j = Journal()..value = rec;
        var posts = 0;
        final saver = BatchImportSaver(
          post: (p, b) async {
            posts++;
            return (status: 500, body: null);
          },
          current: () async => true,
          recovery: ImportRecoveryBarrier(
            journal: j,
            ownerId: 'owner',
            deviceId: 'device',
            current: () async => true,
            fence: (b) async => (status: 500, body: null),
          ),
        );
        expect(await saver.save([]), ImportSaveOutcome.blocked);
        expect(await saver.acknowledgeShown(), true);
        expect(j.value?.encode(), rec.encode());
        expect(posts, 0);
      }
    },
  );

  final accounts = [
    for (var i = 0; i < 2; i++)
      OtpAccount(
        issuer: 'Synthetic',
        accountName: 'a$i',
        secret: Uint8List(20)..fillRange(0, 20, 42),
      ),
  ];
  Map<String, dynamic> savedReply(List<String> ids) => <String, dynamic>{
    'protocol': 3,
    'status': 'saved',
    'entryIds': ids,
  };
  test('whole reviewed batch commits in one begin request', () async {
    final calls = <String>[];
    Map<String, dynamic>? sent;
    final saver = makeSaver(
      current: () async => true,
      nowMs: () => 1000000,
      post: (path, body) async {
        calls.add(path);
        sent = body;
        return (status: 201, body: savedReply(['one', 'two']));
      },
    );
    expect(await saver.save(accounts), ImportSaveOutcome.saved);
    expect(calls, ['/v1/manage/totp/batch-begin']);
    expect(sent?['protocol'], 3);
    expect(sent?['batchNonce'], startsWith('v2:'));
    expect(sent?['admissionId'], isA<String>());
    expect((sent?['items'] as List).length, 2);
  });
  test('a source with no separate account name leaves the account empty', () async {
    final sent = <Map<String, dynamic>>[];
    final saver = makeSaver(
      current: () async => true,
      nowMs: () => 1000000,
      post: (path, body) async {
        sent.add(body);
        return (status: 201, body: savedReply(['one', 'two', 'three']));
      },
    );
    final batch = [
      OtpAccount(
        issuer: null,
        accountName: 'Dummy Beta',
        secret: Uint8List(20),
      ),
      OtpAccount(
        issuer: 'Acme',
        accountName: 'bob@example.test',
        secret: Uint8List(20),
      ),
      OtpAccount(issuer: 'Same', accountName: 'Same', secret: Uint8List(20)),
    ];
    expect(await saver.save(batch), ImportSaveOutcome.saved);
    final items = (sent.last['items'] as List).cast<Map<String, dynamic>>();
    expect(items[0]['label'], 'Dummy Beta');
    expect(items[0]['account'], '');
    expect(items[1]['label'], 'Acme');
    expect(items[1]['account'], 'bob@example.test');
    expect(items[2]['label'], 'Same');
    expect(items[2]['account'], '');
  });
  test('over 200 accounts never begins', () async {
    final calls = <String>[];
    final saver = makeSaver(
      current: () async => true,
      nowMs: () => 1000000,
      post: (path, body) async {
        calls.add(path);
        return (status: 201, body: savedReply(['one', 'two']));
      },
    );
    expect(
      await saver.save(List.filled(201, accounts.first)),
      ImportSaveOutcome.notSaved,
    );
    expect(calls, isEmpty);
    expect(await saver.save(accounts), ImportSaveOutcome.saved);
    expect(calls.length, 1);
  });
  test('unknown begin reply preserves nonce and changed selection cannot create another attempt', () async {
    final nonces = <Object?>[];
    final saver = makeSaver(
      current: () async => true,
      nowMs: () => 1000000,
      post: (path, body) async {
        nonces.add(body['batchNonce']);
        throw StateError('lost reply');
      },
    );
    expect(await saver.save(accounts), ImportSaveOutcome.unknown);
    expect(await saver.save([accounts.first]), ImportSaveOutcome.blocked);
    expect(await saver.save(accounts), ImportSaveOutcome.blocked);
    expect(nonces.toSet().length, 1);
  });

  // Scripted server: begin throws (lost reply) or answers [beginStatus]
  // without saving; the outcome endpoint answers [fence].
  BatchImportSaver scripted(
    List<String> calls, {
    bool beginThrows = false,
    int? beginStatus,
    required Map<String, dynamic>? Function(Map<String, dynamic>) fence,
    int fenceStatus = 200,
  }) => makeSaver(
    current: () async => true,
    nowMs: () => 1000000,
    post: (path, body) async {
      calls.add(
        '${path.split('/').last}${body['fence'] == true ? '+fence' : ''}',
      );
      if (path.endsWith('batch-begin')) {
        if (beginThrows) throw StateError('lost reply');
        return (status: beginStatus ?? 500, body: <String, dynamic>{});
      }
      return (status: fenceStatus, body: fence(body));
    },
  );
  test(
    'an answered begin without a commit clears the journal and reports notSaved',
    () async {
      for (final status in [400, 409, 429, 500]) {
        final calls = <String>[];
        final saver = scripted(
          calls,
          beginStatus: status,
          fence: (b) => {'status': 'fenced'},
        );
        expect(await saver.save(accounts), ImportSaveOutcome.notSaved);
        expect(calls, ['batch-begin']);
        expect(await saver.recovery.journal.read(), isNull);
      }
    },
  );
  test('late commit won: fence reports saved, not notSaved', () async {
    final saver = scripted(
      [],
      beginThrows: true,
      fence: (b) => {
        'status': 'saved',
        'entryIds': ['one', 'two'],
      },
    );
    expect(await saver.save(accounts), ImportSaveOutcome.saved);
  });
  test('fence unreachable stays unknown, keeps the nonce, and reconcile later resolves it without a second begin', () async {
    final calls = <String>[], nonces = <Object?>[];
    var up = false;
    final saver = makeSaver(
      current: () async => true,
      nowMs: () => 1000000,
      post: (path, body) async {
        calls.add(path.split('/').last);
        nonces.add(body['batchNonce']);
        if (path.endsWith('batch-begin')) throw StateError('lost reply');
        if (!up) throw StateError('offline');
        return (status: 200, body: <String, dynamic>{'status': 'fenced'});
      },
    );
    expect(await saver.save(accounts), ImportSaveOutcome.unknown);
    expect(await saver.reconcile(), ImportSaveOutcome.unknown);
    up = true;
    expect(await saver.reconcile(), ImportSaveOutcome.notSaved);
    expect(calls.where((c) => c == 'batch-begin').length, 1);
    expect(nonces.toSet().length, 1);
    // A terminal outcome remains until shown and explicitly acknowledged.
    expect(await saver.acknowledgeShown(), true);
    up = false;
    await saver.save(accounts);
    expect(nonces.toSet().length, 2);
  });
  test('malformed or error fence reply stays unknown', () async {
    for (final r in [
      <String, dynamic>{'status': 'none'},
      <String, dynamic>{
        'status': 'saved',
        'entryIds': ['x'],
      },
    ]) {
      final saver = scripted([], beginThrows: true, fence: (b) => r);
      expect(await saver.save(accounts), ImportSaveOutcome.unknown);
    }
    final saver = scripted(
      [],
      beginThrows: true,
      fence: (b) => {'status': 'fenced'},
      fenceStatus: 500,
    );
    expect(await saver.save(accounts), ImportSaveOutcome.unknown);
  });
  test('saved begin reply journals terminal in one request', () async {
    var posts = 0;
    final s = makeSaver(
      current: () async => true,
      post: (path, body) async {
        posts++;
        return (status: 201, body: savedReply(['one', 'two']));
      },
    );
    expect(await s.save(accounts), ImportSaveOutcome.saved);
    expect(posts, 1);
    expect((await s.recovery.journal.read())?.outcome, 'saved');
  });
  test('concurrent entry cannot begin twice and restart journal prevents new begin', () async {
    final gate = Completer<void>();
    var begins = 0;
    final j = Journal();
    Future<({int status, Map<String, dynamic>? body})> post(
      String path,
      Map<String, dynamic> body,
    ) async {
      if (path.endsWith('batch-begin')) {
        begins++;
        await gate.future;
        throw StateError('lost');
      }
      return (status: 503, body: null);
    }

    BatchImportSaver create() => BatchImportSaver(
      post: post,
      current: () async => true,
      nowMs: () => 1000000,
      recovery: ImportRecoveryBarrier(
        journal: j,
        ownerId: 'owner',
        deviceId: 'device',
        current: () async => true,
        fence: (body) => post('/v1/manage/totp/batch-outcome', body),
      ),
    );
    final saver = create(), first = saver.save(accounts);
    await Future<void>.delayed(Duration.zero);
    expect(await saver.save(accounts), ImportSaveOutcome.blocked);
    gate.complete();
    expect(await first, ImportSaveOutcome.unknown);
    expect(await create().save(accounts), ImportSaveOutcome.blocked);
    expect(begins, 1);
    expect(j.value?.outcome, 'pending');
  });
  test('old saved record never reports new selection saved', () async {
    final s = makeSaver(
      current: () async => true,
      nowMs: () => 1000000,
      post: (path, body) async => (status: 201, body: savedReply(['one', 'two'])),
    );
    expect(await s.save(accounts), ImportSaveOutcome.saved);
    expect(await s.save([accounts.first]), ImportSaveOutcome.blocked);
    expect((await s.recovery.journal.read())?.outcome, 'saved');
  });
}
