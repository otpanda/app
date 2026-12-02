import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/google_migration.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';

// Synthetic payloads only. Real Google exports hold names an OTPanda label
// cannot carry (a second colon, no name): one such entry must be skipped and
// listed, never refuse the whole QR.
List<int> _v(int v) {
  final o = <int>[];
  while (v > 0x7f) {
    o.add((v & 0x7f) | 0x80);
    v >>= 7;
  }
  return o..add(v);
}

List<int> _len(int f, List<int> d) => [
  ..._v(f << 3 | 2),
  ..._v(d.length),
  ...d,
];
List<int> _int(int f, int v) => [..._v(f << 3), ..._v(v)];

List<int> _entry({String? name, String? issuer}) => _len(1, [
  ..._len(1, List.generate(20, (i) => i + 1)),
  if (name != null) ..._len(2, utf8.encode(name)),
  if (issuer != null) ..._len(3, utf8.encode(issuer)),
  ..._int(4, 1),
  ..._int(5, 1),
  ..._int(6, 2),
]);

String _uri(List<List<int>> entries) {
  final b = [
    for (final e in entries) ...e,
    ..._int(2, 1),
    ..._int(3, 1),
    ..._int(4, 0),
    ..._int(5, 9),
  ];
  return 'otpauth-migration://offline?data=${Uri.encodeQueryComponent(base64.encode(Uint8List.fromList(b)))}';
}

void main() {
  versionTests();
  test('an entry with an unkeepable name is skipped, the rest import', () {
    final batch = parseMigrationUri(
      _uri([
        _entry(name: 'Good:alice@example.test', issuer: 'Good'),
        _entry(name: 'Bad:arn:aws:iam::1:user/x', issuer: ''),
        _entry(issuer: 'NoName'),
        _entry(name: 'Plain person'),
      ]),
      skipUnsupported: true,
    );
    expect(batch.accounts.map((a) => a.accountName), [
      'alice@example.test',
      'Plain person',
    ]);
    expect(batch.skipped.map((s) => s.error), [
      OtpFormatError.notRepresentable,
      OtpFormatError.notRepresentable,
    ]);
  });

  test('a name with a single colon and no issuer still splits', () {
    final b = parseMigrationUri(_uri([_entry(name: 'Acme:bob@example.test')]));
    expect(b.accounts.single.issuer, 'Acme');
    expect(b.accounts.single.accountName, 'bob@example.test');
  });
}

void versionTests() {
  // A real Google Authenticator export of two dummy accounts, sent as a safe
  // test vector (no real secrets). Version 2, one QR, extra field 8 per entry.
  test('real Google Authenticator export of two dummy accounts parses', () {
    const uri =
        'otpauth-migration://offline?data=CjQKCpnRJEgDoxmFExgSC0R1bW15IEFscGhhIAEoATACQhM3NDRlZjIxNzk2MjA0NDg5NTI5CjMKCpnRJEgDoxmFExgSCkR1bW15IEJldGEgASgBMAJCE2E1NDUxNzE3OTYyMDQ1MDU5NzMQAhgBIAA%3D';
    final b = parseMigrationUri(uri, skipUnsupported: true);
    expect(b.version, 2);
    expect(b.batchSize, 1);
    expect(b.batchIndex, 0);
    expect(b.accounts.map((a) => a.accountName), ['Dummy Alpha', 'Dummy Beta']);
    expect(b.skipped, isEmpty);
  });

  // Google's current Authenticator writes version 2 and an extra length field
  // (8) on every entry. The export was refused as a whole before.
  test('a version 2 export with an unknown per-entry field imports', () {
    List<int> entry(String name) => _len(1, [
      ..._len(1, List.generate(10, (i) => i + 1)),
      ..._len(2, utf8.encode(name)),
      ..._int(4, 1),
      ..._int(5, 1),
      ..._int(6, 2),
      ..._len(8, List.generate(19, (i) => 65 + i)),
    ]);
    final b = [
      ...entry('one@example.test'),
      ...entry('two@example.test'),
      ..._int(2, 2),
      ..._int(3, 1),
      ..._int(4, 0),
    ];
    final uri =
        'otpauth-migration://offline?data=${Uri.encodeQueryComponent(base64.encode(Uint8List.fromList(b)))}';
    final batch = parseMigrationUri(uri, skipUnsupported: true);
    expect(batch.accounts.length, 2);
    expect(batch.version, 2);
    expect(batch.batchSize, 1);
  });

  test('an unknown container version is refused as such', () {
    final b = [
      ..._len(1, [
        ..._len(1, List.generate(10, (i) => i + 1)),
        ..._len(2, utf8.encode('a')),
        ..._int(6, 2),
      ]),
      ..._int(2, 9),
    ];
    final uri =
        'otpauth-migration://offline?data=${Uri.encodeQueryComponent(base64.encode(Uint8List.fromList(b)))}';
    expect(
      () => parseMigrationUri(uri),
      throwsA(
        isA<OtpFormatException>().having(
          (e) => e.error,
          'error',
          OtpFormatError.unsupportedVersion,
        ),
      ),
    );
  });
}
