import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/ente.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/xchacha.dart';
import 'package:pointycastle/export.dart';

Uint8List _hex(String s) => Uint8List.fromList([
      for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16),
    ]);

Uint8List _argon2id(String password, Uint8List salt, int memoryKiB, int iterations) {
  final generator = Argon2BytesGenerator()
    ..init(
      Argon2Parameters(
        Argon2Parameters.ARGON2_id,
        salt,
        desiredKeyLength: 32,
        iterations: iterations,
        memory: memoryKiB,
        lanes: 1,
        version: Argon2Parameters.ARGON2_VERSION_13,
      ),
    );
  final out = Uint8List(32);
  generator.deriveKey(utf8.encode(password), 0, out, 0);
  return out;
}

/// The sealing side, so the reader can be tested against a container built the
/// way Ente builds one. OTPanda itself never seals in this format.
Uint8List _seal(Uint8List key, Uint8List nonce, Uint8List plain) {
  final subkey = hChaCha20(key, Uint8List.sublistView(nonce, 0, 16));
  final inner = Uint8List(12)..setRange(4, 12, nonce, 16);
  final cipher = ChaCha20Poly1305(ChaCha7539Engine(), Poly1305());
  cipher.init(
    true,
    AEADParameters(KeyParameter(subkey), 128, inner, Uint8List(0)),
  );
  return cipher.process(plain);
}

String _container(String password, String plain, {int memLimit = 8192, int opsLimit = 1, int version = 1}) {
  final salt = _hex('000102030405060708090a0b0c0d0e0f');
  final nonce = _hex('000000090000004a00000000314159270000000000000000');
  final key = _argon2id(password, salt, memLimit ~/ 1024, opsLimit);
  final sealed = _seal(key, nonce, utf8.encode(plain));
  return jsonEncode({
    'version': version,
    'kdfParams': {
      'memLimit': memLimit,
      'opsLimit': opsLimit,
      'salt': base64Encode(salt),
    },
    'encryptedData': base64Encode(sealed),
    'encryptionNonce': base64Encode(nonce),
  });
}

void main() {
  const secret = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';
  final plain = [
    'otpauth://totp/Example:alice%40example.test?secret=$secret&issuer=Example',
    'otpauth://totp/Other:bob%40example.test?secret=$secret&issuer=Other&digits=8&period=60',
  ].join('\n');

  test('HChaCha20 matches the draft test vector', () {
    final key = _hex('000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f');
    final nonce = _hex('000000090000004a0000000031415927');
    expect(
      hChaCha20(key, nonce),
      _hex('82413b4227b27bfed30e42508a877d73a0f9e4d58a74a853c12ec41326d3ecdc'),
    );
  });

  test('an Ente export opens with its password and imports every link', () {
    final outcome = parseEnteEncrypted(_container('correct horse', plain), 'correct horse');
    expect(outcome.accounts, hasLength(2));
    expect(outcome.skipped, isEmpty);
    expect(outcome.accounts.first.issuer, 'Example');
    expect(outcome.accounts.first.accountName, 'alice@example.test');
    expect(outcome.accounts[1].digits, 8);
    expect(outcome.accounts[1].period, 60);
  });

  test('a wrong password is refused, and says nothing about the file', () {
    final file = _container('correct horse', plain);
    expect(
      () => parseEnteEncrypted(file, 'wrong horse'),
      throwsA(
        isA<OtpFormatException>().having((e) => e.error, 'error', OtpFormatError.badPassword),
      ),
    );
  });

  test('a tampered payload is refused the same way a wrong password is', () {
    final file = _container('correct horse', plain);
    final map = jsonDecode(file) as Map;
    final sealed = base64Decode(map['encryptedData'] as String)..[0] ^= 0x01;
    map['encryptedData'] = base64Encode(sealed);
    expect(
      () => parseEnteEncrypted(jsonEncode(map), 'correct horse'),
      throwsA(
        isA<OtpFormatException>().having((e) => e.error, 'error', OtpFormatError.badPassword),
      ),
    );
  });

  test('a version this reader does not know is refused as unsupported', () {
    expect(
      () => parseEnteEncrypted(_container('pw', plain, version: 2), 'pw'),
      throwsA(
        isA<OtpFormatException>()
            .having((e) => e.error, 'error', OtpFormatError.unsupportedVersion),
      ),
    );
  });

  test('a file that would pin the phone deriving a key is refused', () {
    for (final over in [
      _container('pw', plain, memLimit: 2 * 1024 * 1024 * 1024),
      _container('pw', plain, opsLimit: 999),
    ]) {
      expect(
        () => parseEnteEncrypted(over, 'pw'),
        throwsA(
          isA<OtpFormatException>().having((e) => e.error, 'error', OtpFormatError.malformed),
        ),
      );
    }
  });

  test('damaged containers are malformed, never half-imported', () {
    for (final broken in [
      'not json',
      '[]',
      '{"version":"1"}',
      '{"version":1}',
      jsonEncode({'version': 1, 'kdfParams': {'memLimit': 8192, 'opsLimit': 1, 'salt': 'AAAA'}, 'encryptedData': 'AAAA', 'encryptionNonce': 'AAAA'}),
    ]) {
      expect(
        () => parseEnteEncrypted(broken, 'pw'),
        throwsA(isA<OtpFormatException>()),
        reason: broken,
      );
    }
  });
}
