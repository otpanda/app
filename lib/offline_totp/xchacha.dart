import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// XChaCha20-Poly1305 (draft-irtf-cfrg-xchacha), built from PointyCastle's
/// ChaCha20-Poly1305: a 24-byte nonce is split into a 16-byte HChaCha20 input
/// and an 8-byte suffix, and the subkey it derives is used with a 12-byte
/// nonce whose first four bytes are zero.
///
/// Only opening is provided. OTPanda reads a file another app sealed; it never
/// produces one in this format, so there is no reason to ship the inverse and
/// risk it being used to make something look like an Ente export.
const _mask = 0xFFFFFFFF;

int _rotl(int value, int count) =>
    ((value << count) | (value >> (32 - count))) & _mask;

/// HChaCha20 block function: 20 rounds over the key and a 16-byte nonce, then
/// the first and last rows of the state in little endian. Section 2.2 of the
/// draft, with its test vector covered in `test/offline_totp/ente_test.dart`.
Uint8List hChaCha20(Uint8List key, Uint8List nonce) {
  if (key.length != 32) throw ArgumentError('HChaCha20 needs a 32-byte key');
  if (nonce.length != 16) throw ArgumentError('HChaCha20 needs a 16-byte nonce');
  final s = List<int>.filled(16, 0);
  s[0] = 0x61707865;
  s[1] = 0x3320646e;
  s[2] = 0x79622d32;
  s[3] = 0x6b206574;
  for (var i = 0; i < 8; i++) {
    s[4 + i] = key[4 * i] |
        (key[4 * i + 1] << 8) |
        (key[4 * i + 2] << 16) |
        (key[4 * i + 3] << 24);
  }
  for (var i = 0; i < 4; i++) {
    s[12 + i] = nonce[4 * i] |
        (nonce[4 * i + 1] << 8) |
        (nonce[4 * i + 2] << 16) |
        (nonce[4 * i + 3] << 24);
  }
  void quarter(int a, int b, int c, int d) {
    s[a] = (s[a] + s[b]) & _mask;
    s[d] = _rotl(s[d] ^ s[a], 16);
    s[c] = (s[c] + s[d]) & _mask;
    s[b] = _rotl(s[b] ^ s[c], 12);
    s[a] = (s[a] + s[b]) & _mask;
    s[d] = _rotl(s[d] ^ s[a], 8);
    s[c] = (s[c] + s[d]) & _mask;
    s[b] = _rotl(s[b] ^ s[c], 7);
  }

  for (var i = 0; i < 10; i++) {
    quarter(0, 4, 8, 12);
    quarter(1, 5, 9, 13);
    quarter(2, 6, 10, 14);
    quarter(3, 7, 11, 15);
    quarter(0, 5, 10, 15);
    quarter(1, 6, 11, 12);
    quarter(2, 7, 8, 13);
    quarter(3, 4, 9, 14);
  }

  // The first and last rows, and no addition of the input state: that is the
  // whole difference from a ChaCha20 block.
  final words = [s[0], s[1], s[2], s[3], s[12], s[13], s[14], s[15]];
  final out = Uint8List(32);
  for (var i = 0; i < 8; i++) {
    out[4 * i] = words[i] & 0xff;
    out[4 * i + 1] = (words[i] >> 8) & 0xff;
    out[4 * i + 2] = (words[i] >> 16) & 0xff;
    out[4 * i + 3] = (words[i] >> 24) & 0xff;
  }
  return out;
}

/// Opens a sealed message: `sealed` is the ciphertext with its 16-byte tag
/// appended, as libsodium's AEAD functions produce. Throws
/// [InvalidCipherTextException] when the tag does not verify, which is also
/// what a wrong key looks like.
Uint8List xChaCha20Poly1305Open({
  required Uint8List key,
  required Uint8List nonce,
  required Uint8List sealed,
  Uint8List? aad,
}) {
  if (key.length != 32) throw ArgumentError('XChaCha20 needs a 32-byte key');
  if (nonce.length != 24) throw ArgumentError('XChaCha20 needs a 24-byte nonce');
  if (sealed.length < 16) {
    throw ArgumentError('A sealed message carries a 16-byte tag');
  }
  final subkey = hChaCha20(key, Uint8List.sublistView(nonce, 0, 16));
  final inner = Uint8List(12);
  inner.setRange(4, 12, nonce, 16);
  final cipher = ChaCha20Poly1305(ChaCha7539Engine(), Poly1305());
  cipher.init(
    false,
    AEADParameters(KeyParameter(subkey), 128, inner, aad ?? Uint8List(0)),
  );
  return cipher.process(sealed);
}
