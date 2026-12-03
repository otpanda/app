// Synthetic secrets only (RFC 6238 test key).
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp.dart';

final seed = Uint8List.fromList('12345678901234567890'.codeUnits);
const rfcB32 = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';

OtpAccount acct(int digits, {int period = 30}) => OtpAccount(
  issuer: 'X',
  accountName: 'a',
  secret: seed,
  digits: digits,
  period: period,
);

void main() {
  group('digit counts 6 to 10', () {
    test('Key URI accepts 6 through 10 and refuses 5 and 11', () {
      for (final d in [6, 7, 8, 9, 10]) {
        expect(
          parseOtpauthUri('otpauth://totp/X:a?secret=$rfcB32&digits=$d').digits,
          d,
        );
      }
      for (final d in [4, 5, 11, 12]) {
        expect(
          () => parseOtpauthUri('otpauth://totp/X:a?secret=$rfcB32&digits=$d'),
          throwsA(
            isA<OtpFormatException>().having(
              (e) => e.error,
              'error',
              OtpFormatError.unsupportedDigits,
            ),
          ),
          reason: 'digits=$d must be refused',
        );
      }
    });

    test('model and calculator accept 6 through 10 only', () {
      for (final d in [6, 7, 8, 9, 10]) {
        expect(acct(d).digits, d);
        final code = computeTotp(
          seed: seed,
          algorithm: OtpAlgorithm.sha1,
          digits: d,
          period: 30,
          unixSeconds: 59,
        );
        expect(code.length, d);
        expect(int.tryParse(code), isNotNull);
      }
      for (final d in [5, 11]) {
        expect(() => acct(d), throwsA(anything));
        expect(
          () => computeTotp(
            seed: seed,
            algorithm: OtpAlgorithm.sha1,
            digits: d,
            period: 30,
            unixSeconds: 59,
          ),
          throwsA(isA<RangeError>()),
        );
      }
      // RFC 4226 reference value still exact for 8 digits at T=59.
      expect(
        computeTotp(
          seed: seed,
          algorithm: OtpAlgorithm.sha1,
          digits: 8,
          period: 30,
          unixSeconds: 59,
        ),
        '94287082',
      );
    });

    test('migration round-trip preserves 7, 9 and 10 with the extension', () {
      final accounts = [acct(6), acct(7), acct(8), acct(9), acct(10)];
      final uris = encodeMigrationUris(
        accounts,
        batchId: 7,
        digitsExtension: true,
      );
      final back = parseMigrationUri(uris.single);
      expect(back.accounts.map((a) => a.digits), [6, 7, 8, 9, 10]);
    });

    test('migration without the extension still refuses other counts', () {
      for (final d in [7, 9, 10]) {
        expect(
          () => encodeMigrationUris([acct(d)], batchId: 7),
          throwsA(
            isA<OtpFormatException>().having(
              (e) => e.error,
              'error',
              OtpFormatError.notRepresentable,
            ),
          ),
          reason: 'digits=$d without extension must be refused',
        );
      }
    });

    test(
      'Key URI, Aegis, Bitwarden JSON and CSV round-trips keep 9 and 10 digits',
      () {
        final accounts = [acct(9), acct(10)];
        for (final a in accounts) {
          expect(parseOtpauthUri(encodeOtpauthUri(a)).digits, a.digits);
        }
        var n = 0;
        String uuid() =>
            '00000000-0000-4000-8000-${(n++).toString().padLeft(12, '0')}';
        expect(
          parseAegisPlainVault(encodeAegisPlainVault(accounts, newUuid: uuid))
              .accounts
              .map((a) => a.digits),
          [9, 10],
        );
        expect(
          parseBitwardenJson(encodeBitwardenJson(accounts, newUuid: uuid))
              .accounts
              .map((a) => a.digits),
          [9, 10],
        );
        expect(
          parseBitwardenCsv(encodeBitwardenCsv(accounts)).accounts
              .map((a) => a.digits),
          [9, 10],
        );
      },
    );

    test('display grouping', () {
      expect(spacedCode('123456'), '123 456');
      expect(spacedCode('1234567'), '123 4567');
      expect(spacedCode('12345678'), '1234 5678');
      expect(spacedCode('123456789'), '123 456 789');
      expect(spacedCode('1234567890'), '12345 67890');
    });
  });
}
