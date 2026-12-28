import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/otpauth_uri.dart';

void main() {
  const secret = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';
  const base = 'otpauth://totp/Example:alice%40example.test?secret=$secret';

  test('a vendor extension in the link is ignored, not fatal', () {
    // Sites and apps add their own fields - an icon address, a colour, a lock
    // flag. The code they describe is still perfectly usable, so an unknown
    // parameter no longer costs someone the account.
    final account = parseOtpauthUri(
      '$base&issuer=Example&image=${Uri.encodeComponent('https://example.test/icon.png')}&color=blue&lock=true',
    );
    expect(account.accountName, 'alice@example.test');
    expect(account.issuer, 'Example');
    expect(account.digits, 6);
    expect(account.period, 30);
    // A duplicate of a vendor extension is as harmless as one of it.
    expect(
      parseOtpauthUri('$base&issuer=Example&image=a&image=b').accountName,
      'alice@example.test',
    );
  });

  test('a duplicate of a parameter we use is still malformed', () {
    // Two secrets or two periods are ambiguous rather than merely extra, and
    // guessing which one the site meant would produce wrong codes.
    expect(
      () => parseOtpauthUri('$base&secret=$secret'),
      throwsA(
        isA<OtpFormatException>()
            .having((e) => e.error, 'error', OtpFormatError.malformed),
      ),
    );
  });

  test('a counter-based code is refused as its own kind', () {
    // Refused whatever the link claims to be: a time-based code for a
    // counter-based account is simply wrong, and the screen says so instead of
    // showing the generic import failure.
    for (final uri in [
      '$base&issuer=Example&counter=5',
      '$base&issuer=Example&COUNTER=5',
      '$base&issuer=Example&counter=',
      '$base&issuer=Example&%63ounter=5',
      'otpauth://hotp/alice?secret=$secret&counter=1',
    ]) {
      expect(
        () => parseOtpauthUri(uri),
        throwsA(
          isA<OtpFormatException>()
              .having((e) => e.error, 'error', OtpFormatError.unsupportedType),
        ),
        reason: uri,
      );
    }
  });
}
