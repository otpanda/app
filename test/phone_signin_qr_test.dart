import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/phone_signin_qr.dart';

void main() {
  final code = jsonEncode([
    'otpanda-phone-signin',
    1,
    'abcdefghijkl',
    'otpda_${'A' * 55}',
  ]);
  test('strict versioned phone sign-in rendezvous', () {
    final p = PhoneSigninQr.parse(code)!;
    expect(p.requestId, 'abcdefghijkl');
    expect(p.rendezvous, 'otpda_${'A' * 55}');
    expect(PhoneSigninQr.belongsToFamily(code), isTrue);
  });
  test('family recognition never makes unknown version executable', () {
    final unknown = code.replaceFirst(',1,', ',2,');
    expect(PhoneSigninQr.belongsToFamily(unknown), isTrue);
    expect(PhoneSigninQr.parse(unknown), isNull);
    for (final invalid in [
      'https://example.test/$code',
      '$code trailing',
      '["otpanda-phone-signin"]',
      code.replaceFirst('abcdefghijkl', 'abc'),
      code.replaceFirst('otpda_', 'other_'),
      code.replaceFirst(']', ',"extra"]'),
      'a' * 2049,
    ]) {
      expect(PhoneSigninQr.parse(invalid), isNull);
    }
  });
}
