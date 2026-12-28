import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import 'import_outcome.dart';
import 'otp_account.dart';
import 'otpauth_uri.dart';
import 'xchacha.dart';

/// Ente Auth's encrypted export, version 1 (ente.com/help/auth/migration/export).
///
/// The file is JSON: `version`, `kdfParams` with `memLimit`, `opsLimit` and a
/// base64 `salt`, a base64 `encryptedData` with the Poly1305 tag appended, and
/// a base64 24-byte `encryptionNonce`. The key is Argon2id13 over the export
/// password, exactly as Ente derives it (`crypto_pwhash` with the interactive
/// limits: salt 16 bytes, key 32 bytes, memLimit in bytes, opsLimit
/// iterations, one lane), and the payload is sealed with XChaCha20-Poly1305.
/// What comes out is a newline-separated list of otpauth links, which is the
/// format OTPanda already reads.
///
/// The password is the export password, which Ente states is not the account
/// password. It is used here and nowhere else: it is not stored, logged or
/// returned, and no label or secret reaches an error.
const maxEnteFileLength = 8 << 20;

/// The work a file may ask for. A real export uses 64 MiB and 3 iterations;
/// these bounds accept that with room and refuse a file that would otherwise
/// pin a phone deriving a key for minutes.
const _minMemoryBytes = 8 * 1024, _maxMemoryBytes = 512 * 1024 * 1024;
const _maxIterations = 16;

ImportOutcome parseEnteEncrypted(String text, String password) {
  if (text.length > maxEnteFileLength) {
    throw const OtpFormatException(OtpFormatError.tooLarge);
  }
  Object? root;
  try {
    root = jsonDecode(text);
  } catch (_) {
    throw const OtpFormatException(OtpFormatError.malformed);
  }
  if (root is! Map) throw const OtpFormatException(OtpFormatError.malformed);
  final version = root['version'];
  if (version is! int) throw const OtpFormatException(OtpFormatError.malformed);
  if (version != 1) {
    throw const OtpFormatException(OtpFormatError.unsupportedVersion);
  }
  final kdf = root['kdfParams'];
  if (kdf is! Map) throw const OtpFormatException(OtpFormatError.malformed);
  final memLimit = kdf['memLimit'], opsLimit = kdf['opsLimit'];
  final saltText = kdf['salt'];
  final dataText = root['encryptedData'], nonceText = root['encryptionNonce'];
  if (memLimit is! int ||
      opsLimit is! int ||
      saltText is! String ||
      dataText is! String ||
      nonceText is! String) {
    throw const OtpFormatException(OtpFormatError.malformed);
  }
  if (memLimit < _minMemoryBytes ||
      memLimit > _maxMemoryBytes ||
      opsLimit < 1 ||
      opsLimit > _maxIterations) {
    throw const OtpFormatException(OtpFormatError.malformed);
  }
  final salt = _base64(saltText), nonce = _base64(nonceText), data = _base64(dataText);
  // Salt, nonce and tag sizes are fixed by the construction; anything else is a
  // damaged file rather than one to try.
  if (salt.length != 16 || nonce.length != 24 || data.length < 17) {
    throw const OtpFormatException(OtpFormatError.malformed);
  }
  final key = _argon2id(password, salt, memLimit ~/ 1024, opsLimit);
  Uint8List plain;
  try {
    plain = xChaCha20Poly1305Open(key: key, nonce: nonce, sealed: data);
  } on InvalidCipherTextException {
    // A wrong password and a tampered file are the same thing here, and saying
    // which would tell an attacker that the file is genuine.
    throw const OtpFormatException(OtpFormatError.badPassword);
  }
  final String decoded;
  try {
    decoded = utf8.decode(plain);
  } on FormatException {
    throw const OtpFormatException(OtpFormatError.malformed);
  }
  return parseOtpauthList(decoded);
}

Uint8List _base64(String value) {
  final normalized = value.replaceAll('-', '+').replaceAll('_', '/');
  final padded = normalized.padRight((normalized.length + 3) & ~3, '=');
  try {
    return base64Decode(padded);
  } on FormatException {
    throw const OtpFormatException(OtpFormatError.malformed);
  }
}

/// Argon2id13 with the parameters Ente's exporter writes: `memory` is in KiB
/// here, while `memLimit` in the file is in bytes.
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
