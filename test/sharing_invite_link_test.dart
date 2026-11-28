import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/sharing_invite_link.dart';

void main() {
  const token =
      'AbC123_-XyZ0123456789abcdefABCDEF_-__'; // 35 chars, valid alphabet
  const link = 'https://otpanda.github.io/app/#/invite/$token';

  test('canonical builder round-trips through the parser', () {
    expect(parseSharingInvite(sharingInviteLink(token).toString()), token);
  });

  test('accepts the canonical fragment link verbatim', () {
    expect(parseSharingInvite(link), token);
  });

  test('accepts surrounding whitespace', () {
    expect(parseSharingInvite('  $link\n'), token);
  });

  test('accepts shortest and longest valid tokens', () {
    final short = 'a' * 32;
    final long = 'a' * 512;
    expect(
      parseSharingInvite('https://otpanda.github.io/app/#/invite/$short'),
      short,
    );
    expect(
      parseSharingInvite('https://otpanda.github.io/app/#/invite/$long'),
      long,
    );
  });

  test('rejects tokens that are too short, too long or malformed', () {
    expect(
      parseSharingInvite('https://otpanda.github.io/app/#/invite/${'a' * 31}'),
      isNull,
    );
    expect(
      parseSharingInvite('https://otpanda.github.io/app/#/invite/${'a' * 513}'),
      isNull,
    );
    expect(
      parseSharingInvite('https://otpanda.github.io/app/#/invite/${'a' * 31}!'),
      isNull,
    );
    expect(
      parseSharingInvite('https://otpanda.github.io/app/#/invite/'),
      isNull,
    );
  });

  test('rejects non-fragment and foreign forms', () {
    expect(
      parseSharingInvite(
        'https://otpanda.github.io/app/invite/$token',
      ), // path form
      isNull,
    );
    expect(
      parseSharingInvite(
        'https://otpanda.github.io/app/?invite=$token',
      ), // query form
      isNull,
    );
    expect(
      parseSharingInvite(
        'https://evil.example/app/#/invite/$token',
      ), // foreign host
      isNull,
    );
    expect(
      parseSharingInvite(
        'http://otpanda.github.io/app/#/invite/$token',
      ), // http
      isNull,
    );
  });

  test('rejects otpauth payloads so scanner routing is unchanged', () {
    expect(
      parseSharingInvite(
        'otpauth://totp/Example:a@b.c?secret=JBSWY3DPEHPK3PXP&issuer=Example',
      ),
      isNull,
    );
  });

  test('rejects junk and empty input', () {
    expect(parseSharingInvite(''), isNull);
    expect(parseSharingInvite('hello world'), isNull);
    expect(parseSharingInvite('#/invite/$token'), isNull);
  });
}
