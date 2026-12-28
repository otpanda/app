import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/otpauth_uri.dart';
import 'package:otpanda_client/otpauth.dart';

/// The app has two readers of a setup link - the prefill validator in
/// `otpauth.dart` and the offline importer in `offline_totp/otpauth_uri.dart` -
/// and they share one reading of the query string. They must therefore reach
/// the same verdict on the same link, or a code that a scan accepts would be
/// refused when the vault imports it later (or the other way round). Each case
/// below is checked through both.
void main() {
  const secret = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';
  const base = 'otpauth://totp/Example:alice%40example.test?secret=$secret';

  bool prefillAccepts(String uri) {
    try {
      parseOtpauth(uri);
      return true;
    } on OtpauthException {
      return false;
    }
  }

  bool importAccepts(String uri) {
    try {
      parseOtpauthUri(uri);
      return true;
    } on OtpFormatException {
      return false;
    }
  }

  void agree(String uri, {required bool accepts}) {
    expect(prefillAccepts(uri), accepts, reason: 'prefill: $uri');
    expect(importAccepts(uri), accepts, reason: 'import: $uri');
  }

  test('both readers accept the standard fields', () {
    agree(base, accepts: true);
    agree(
      '$base&issuer=Example&algorithm=SHA256&digits=8&period=60',
      accepts: true,
    );
  });

  test('both readers ignore a vendor extension, duplicates included', () {
    agree(
      '$base&issuer=Example&image=${Uri.encodeComponent('https://example.test/i.png')}&color=blue&lock=true',
      accepts: true,
    );
    agree('$base&issuer=Example&image=a&image=b', accepts: true);
  });

  test('both readers refuse what the format makes ambiguous', () {
    agree('$base&secret=$secret', accepts: false);
    agree('$base&issuer=Example&period=30&period=60', accepts: false);
    agree('$base&issuer=', accepts: false);
    agree('$base&flag', accepts: false);
  });

  test('both readers refuse a counter code however it is spelled', () {
    agree('$base&counter=5', accepts: false);
    agree('$base&COUNTER=5', accepts: false);
    agree('$base&%63ounter=5', accepts: false);
    agree('$base&counter=', accepts: false);
  });

  test('both readers refuse a broken escape anywhere in the query', () {
    agree('$base&image=%zz', accepts: false);
    agree('$base&issuer=%E0%A4%A', accepts: false);
  });

  test('both readers refuse values outside the format', () {
    agree('$base&algorithm=MD5', accepts: false);
    agree('$base&digits=11', accepts: false);
    agree('$base&period=0', accepts: false);
    agree('$base&issuer=Other', accepts: false);
  });
}
