import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_phone_approver.dart';
import 'package:otpanda_client/native/native_passkey.dart';
import 'package:otpanda_client/phone_signin_qr.dart';
import 'package:otpanda_client/session_contract.dart';

class Pass implements PasskeyAssertionSource {
  final pending = Completer<String?>();
  @override
  bool get available => true;
  @override
  Future<String?> get(String value) => pending.future;
}

void main() {
  test('identity change during passkey prompt never sends decision', () async {
    var epoch = 1;
    final pass = Pass(), paths = <String>[];
    final approver = NativePhoneApprover(
      identity: () => epoch,
      bearer: () async => 'bearer',
      passkeys: pass,
      request: (method, path, {body, query, required bearer}) async {
        paths.add(path);
        return SessionResponse(
          200,
          jsonEncode({
            'kind': 'passkey',
            'token': 'otpda_${'A' * 55}',
            'options': {
              'rpId': 'otpanda.github.io',
              'userVerification': 'required',
              'challenge': 'A' * 43,
              'timeout': 120000,
              'allowCredentials': [],
            },
          }),
        );
      },
    );
    final future = approver.decide(
      PhoneSigninQr('abcdefghijkl', 'otpda_${'A' * 55}'),
      '123456',
    );
    await Future<void>.delayed(Duration.zero);
    epoch = 2;
    pass.pending.complete('{}');
    await expectLater(future, throwsStateError);
    expect(paths, ['/auth/phone-signin/challenge']);
  });
  test(
    'deny needs no passkey prompt and sends explicit terminal deny',
    () async {
      final pass = Pass();
      Map<String, dynamic>? sent;
      final approver = NativePhoneApprover(
        identity: () => 1,
        bearer: () async => 'bearer',
        passkeys: pass,
        request: (method, path, {body, query, required bearer}) async {
          sent = jsonDecode(body!) as Map<String, dynamic>;
          expect(path, '/auth/phone-signin/decide');
          return const SessionResponse(200, '{"status":"denied"}');
        },
      );
      await approver.decide(
        PhoneSigninQr('abcdefghijkl', 'otpda_${'A' * 55}'),
        null,
      );
      expect(sent!['deny'], true);
      expect(sent!['proof'], null);
    },
  );
}
