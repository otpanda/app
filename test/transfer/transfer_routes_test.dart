import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/transfer/transfer_routes.dart';

void main() {
  test('protocol3 exact import allowlist, no legacy/export bodies', () {
    expect(
      transferRequestAllowed('/v1/manage/totp/batch-begin', {
        'protocol': 3,
        'admissionId': 'id',
        'batchNonce': 'v2:nonce',
        'items': [],
      }),
      true,
    );
    // The protocol 2 ceremony is gone: no finish shape is ever sent.
    expect(
      transferRequestAllowed('/v1/manage/totp/batch-finish', {
        'protocol': 2,
        'admissionId': 'id',
        'batchNonce': 'v2:nonce',
        'items': [],
        'token': 't',
        'response': {},
      }),
      false,
    );
    expect(
      transferRequestAllowed('/v1/manage/totp/batch-begin', {
        'protocol': 2,
        'batchNonce': 'v2:nonce',
        'items': [],
      }),
      false,
    );
    // Protocol 2 attempts journaled before the upgrade still fence/recover.
    expect(
      transferRequestAllowed('/v1/manage/totp/batch-outcome', {
        'protocol': 2,
        'admissionId': 'id',
        'batchNonce': 'v2:nonce',
        'fence': true,
      }),
      true,
    );
    expect(
      transferRequestAllowed('/v1/manage/totp/batch-outcome', {
        'protocol': 2,
        'admissionId': 'id',
        'batchNonce': 'v2:nonce',
        'fence': true,
      }),
      true,
    );
    expect(
      transferRequestAllowed('/v1/manage/totp/batch-begin', {
        'batchNonce': 'nonce',
        'items': [],
      }),
      false,
    );
    expect(
      transferRequestAllowed('/v1/manage/totp/batch-outcome', {
        'protocol': 2,
        'admissionId': 'id',
        'batchNonce': 'v2:nonce',
        'fence': false,
      }),
      false,
    );
    expect(
      transferRequestAllowed('/v1/manage/totp/export-begin', {
        'ephemeralKey': {},
      }),
      false,
    );
  });
}
