import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import '../native_auth.dart';
import 'desktop_custody.dart';

/// P-256 key whose 32-byte scalar is held in a [DesktopSecretVault] and
/// signs with pointycastle (RFC 6979 deterministic ECDSA-SHA256, DER).
///
/// The scalar is readable by this process and by anything that can read the
/// vault as this user, so the tier is always [DesktopProtectionTier.osEncrypted].
/// Dart cannot guarantee the scalar is wiped from memory after use; this
/// adapter makes no such claim.
class SecretVaultKeyBackend implements DesktopKeyBackend {
  SecretVaultKeyBackend(
    this.vault,
    this.facility, {
    this.backendId = 'vault-p256',
    Random? random,
  }) : _random = random ?? Random.secure();
  final DesktopSecretVault vault;
  final String facility;
  final String backendId;
  final Random _random;
  static final _curve = ECCurve_secp256r1();

  @override
  String get id => backendId;
  static String _name(String keyId) => 'key/$keyId';

  static Uint8List _pub(BigInt d) {
    final q = _curve.G * d;
    return Uint8List.fromList(q!.getEncoded(false));
  }

  static BigInt _big(Uint8List b) {
    var v = BigInt.zero;
    for (final x in b) {
      v = (v << 8) | BigInt.from(x);
    }
    return v;
  }

  static Uint8List _bytes32(BigInt v) {
    final out = Uint8List(32);
    for (var i = 31; i >= 0; i--) {
      out[i] = (v & BigInt.from(0xff)).toInt();
      v >>= 8;
    }
    return out;
  }

  @override
  Future<CreatedDesktopKey> create(String keyId) async {
    if (await vault.read(_name(keyId)) != null) {
      throw const NativeAuthException('key_exists');
    }
    BigInt d;
    do {
      d = _big(
        Uint8List.fromList(List.generate(32, (_) => _random.nextInt(256))),
      );
    } while (d == BigInt.zero || d >= _curve.n);
    await vault.write(_name(keyId), _bytes32(d));
    return CreatedDesktopKey(
      _pub(d),
      DesktopKeyProtection(DesktopProtectionTier.osEncrypted, facility),
    );
  }

  Future<BigInt?> _load(String keyId) async {
    final raw = await vault.read(_name(keyId));
    if (raw == null) return null;
    if (raw.length != 32) throw const NativeAuthException('key_unavailable');
    return _big(raw);
  }

  @override
  Future<Uint8List?> publicKey(String keyId) async {
    final d = await _load(keyId);
    return d == null ? null : _pub(d);
  }

  @override
  Future<Uint8List> signDer(String keyId, Uint8List message) async {
    final d = await _load(keyId);
    if (d == null) throw const NativeAuthException('key_unavailable');
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true, PrivateKeyParameter<ECPrivateKey>(ECPrivateKey(d, _curve)));
    final s = signer.generateSignature(message) as ECSignature;
    return derEcdsa(s.r, s.s);
  }

  @override
  Future<void> delete(String keyId) => vault.delete(_name(keyId));
}

Uint8List _derInt(BigInt v) {
  var b = <int>[];
  var x = v;
  while (x > BigInt.zero) {
    b.insert(0, (x & BigInt.from(0xff)).toInt());
    x >>= 8;
  }
  if (b.isEmpty) b = [0];
  if (b.first & 0x80 != 0) b.insert(0, 0);
  return Uint8List.fromList([0x02, b.length, ...b]);
}

Uint8List derEcdsa(BigInt r, BigInt s) {
  final body = [..._derInt(r), ..._derInt(s)];
  return Uint8List.fromList([0x30, body.length, ...body]);
}

/// Raw 64 byte r||s to DER (for OS APIs that return the raw form).
Uint8List derFromRaw(Uint8List raw) {
  if (raw.length != 64) throw const FormatException('raw signature');
  BigInt big(List<int> b) =>
      b.fold(BigInt.zero, (a, x) => (a << 8) | BigInt.from(x));
  return derEcdsa(big(raw.sublist(0, 32)), big(raw.sublist(32)));
}

/// Verifies a DER ECDSA-SHA256 signature. Used by tests and the self-test.
bool verifyDer(Uint8List publicKey, Uint8List message, Uint8List der) {
  final curve = ECCurve_secp256r1();
  final raw = _rawFromDer(der);
  final signer = ECDSASigner(SHA256Digest())
    ..init(
      false,
      PublicKeyParameter<ECPublicKey>(
        ECPublicKey(curve.curve.decodePoint(publicKey), curve),
      ),
    );
  return signer.verifySignature(message, ECSignature(raw.$1, raw.$2));
}

(BigInt, BigInt) _rawFromDer(Uint8List der) {
  var at = 2;
  BigInt next() {
    if (der[at++] != 2) throw const FormatException('der');
    final n = der[at++];
    var v = BigInt.zero;
    for (var i = 0; i < n; i++) {
      v = (v << 8) | BigInt.from(der[at++]);
    }
    return v;
  }

  if (der[0] != 0x30) throw const FormatException('der');
  final r = next();
  final s = next();
  return (r, s);
}
