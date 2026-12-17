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
