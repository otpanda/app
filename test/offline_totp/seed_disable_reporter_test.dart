import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/seed_disable_reporter.dart';
import 'package:otpanda_client/offline_totp/seed_sync_channel.dart';
import 'package:otpanda_client/session_contract.dart';

void main() {
  final SeedDisableNotice proof = (
    keyId: 'a' * 32,
    installId: 'I' * 43,
    generation: 2,
    signature: 'A' * 86,
  );
  final receipt = {
    'state': 'retired',
    'keyId': proof.keyId,
    'installId': proof.installId,
    'generation': proof.generation,
  };

  test(
    'reconnect consumes the native proof only on an exact receipt',
    () async {
      final posted = <SeedDisableNotice>[];
      final pending = [proof];
      var answer = const SessionResponse(404, '{}');
      final reporter = SeedDisableReporter(
        list: (owner) async => owner == 'owner' ? pending.toList() : [],
        acknowledge: (owner, notice) async {
          expect(owner, 'owner');
          expect(pending.remove(notice), isTrue);
        },
        post: (notice, current) async {
          expect(current(), isTrue);
          posted.add(notice);
          return answer;
        },
      );
      await reporter.drain('owner', () => false);
      expect(posted, isEmpty);
      await reporter.drain('owner', () => true);
      expect(pending, [proof]);
      answer = SessionResponse(
        200,
        jsonEncode({...receipt, 'keyId': 'b' * 32}),
      );
      await reporter.drain('owner', () => true);
      expect(pending, [proof]);
      answer = SessionResponse(200, jsonEncode(receipt));
      await reporter.drain('owner', () => true);
      expect(posted, [proof, proof, proof]);
      expect(pending, isEmpty);
      await reporter.drain('owner', () => true);
      expect(posted, hasLength(3));
    },
  );

  test(
    'manual enrollment waits for an old report and defers later reports',
    () async {
      final firstReport = Completer<SessionResponse>();
      final firstStarted = Completer<void>();
      final enrollmentStarted = Completer<void>();
      final enrollmentDone = Completer<void>();
      final deferredStarted = Completer<void>();
      final step = <String>[];
      int visits = 0;
      final reporter = SeedDisableReporter(
        list: (_) async => [proof],
        acknowledge: (_, _) async => fail('No endpoint receipt was sent'),
        post: (_, _) async {
          if (++visits == 1) {
            step.add('first report started');
            firstStarted.complete();
            final response = await firstReport.future;
            step.add('first report returned');
            return response;
          }
          step.add('deferred report started');
          deferredStarted.complete();
          return const SessionResponse(404, '{}');
        },
      );
      final pending = reporter.drain('owner', () => true);
      await firstStarted.future;
      final manual = reporter.duringExplicitEnrollment('owner', () async {
        step.add('passkey enrollment started');
        enrollmentStarted.complete();
        await enrollmentDone.future;
        step.add('passkey enrollment finished');
        return 'done';
      });
      await reporter.drain('owner', () => true);
      expect(enrollmentStarted.isCompleted, isFalse);
      expect(visits, 1);
      firstReport.complete(const SessionResponse(404, '{}'));
      await pending;
      await enrollmentStarted.future;
      expect(visits, 1);
      enrollmentDone.complete();
      expect(await manual, 'done');
      await deferredStarted.future;
      expect(step, [
        'first report started',
        'first report returned',
        'passkey enrollment started',
        'passkey enrollment finished',
        'deferred report started',
      ]);
    },
  );

  test(
    'readback hint waits for native ack and is fenced by current owner',
    () async {
      final began = Completer<void>(), ack = Completer<void>();
      var current = true, failAck = true;
      final events = <String>[];
      final reporter = SeedDisableReporter(
        list: (_) async => [proof],
        acknowledge: (_, _) async {
          if (failAck) throw StateError('native ack failed');
          if (!began.isCompleted) began.complete();
          await ack.future;
        },
        post: (_, _) async => SessionResponse(200, jsonEncode(receipt)),
        onAcknowledged: events.add,
      );
      await reporter.drain('owner', () => current);
      expect(events, isEmpty);
      failAck = false;
      final pending = reporter.drain('owner', () => current);
      await began.future;
      expect(events, isEmpty);
      current = false;
      ack.complete();
      await pending;
      expect(events, isEmpty);
      await reporter.drain('owner', () => true);
      expect(events, ['owner']);
    },
  );

  test('a receipt arriving after account retirement does not ack', () async {
    var current = true, acknowledgements = 0;
    final reporter = SeedDisableReporter(
      list: (_) async => [proof],
      acknowledge: (owner, notice) async => acknowledgements++,
      post: (notice, settle) async {
        current = false;
        return SessionResponse(200, jsonEncode(receipt));
      },
    );
    await reporter.drain('owner', () => current);
    expect(acknowledgements, 0);
  });
}
