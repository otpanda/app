import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';

import '../native_auth.dart';
import 'desktop_custody.dart';
import 'desktop_files.dart';
import 'software_key_backend.dart' show derFromRaw;

// Sources: learn.microsoft.com NCryptCreatePersistedKey / NCryptOpenStorageProvider
// / NCryptSignHash / NCryptExportKey / NCryptGetProperty, and
// CNG Key Storage Providers (MS_PLATFORM_CRYPTO_PROVIDER = TPM, MS_KEY_STORAGE_PROVIDER
// = software). NOT run on Windows from this environment: compile-checked only.

typedef _Open = Int32 Function(Pointer<UintPtr>, Pointer<Utf16>, Uint32);
typedef _OpenD = int Function(Pointer<UintPtr>, Pointer<Utf16>, int);
typedef _Create = Int32 Function(
  UintPtr,
  Pointer<UintPtr>,
  Pointer<Utf16>,
  Pointer<Utf16>,
  Uint32,
  Uint32,
);
typedef _CreateD = int Function(
  int,
  Pointer<UintPtr>,
  Pointer<Utf16>,
  Pointer<Utf16>,
  int,
  int,
);
typedef _OpenKey = Int32 Function(
  UintPtr,
  Pointer<UintPtr>,
  Pointer<Utf16>,
  Uint32,
  Uint32,
);
typedef _OpenKeyD = int Function(
  int,
  Pointer<UintPtr>,
  Pointer<Utf16>,
  int,
  int,
);
typedef _Fin = Int32 Function(UintPtr, Uint32);
typedef _FinD = int Function(int, int);
typedef _Free = Int32 Function(UintPtr);
typedef _FreeD = int Function(int);
typedef _Sign = Int32 Function(
  UintPtr,
  Pointer<Void>,
  Pointer<Uint8>,
  Uint32,
  Pointer<Uint8>,
  Uint32,
  Pointer<Uint32>,
  Uint32,
);
typedef _SignD = int Function(
  int,
  Pointer<Void>,
  Pointer<Uint8>,
  int,
  Pointer<Uint8>,
  int,
  Pointer<Uint32>,
  int,
);
typedef _Export = Int32 Function(
  UintPtr,
  UintPtr,
  Pointer<Utf16>,
  Pointer<Void>,
  Pointer<Uint8>,
  Uint32,
  Pointer<Uint32>,
  Uint32,
);
typedef _ExportD = int Function(
  int,
  int,
  Pointer<Utf16>,
  Pointer<Void>,
  Pointer<Uint8>,
  int,
  Pointer<Uint32>,
  int,
);
typedef _GetProp = Int32 Function(
  UintPtr,
  Pointer<Utf16>,
  Pointer<Uint8>,
  Uint32,
  Pointer<Uint32>,
  Uint32,
);
typedef _GetPropD = int Function(
  int,
  Pointer<Utf16>,
  Pointer<Uint8>,
  int,
  Pointer<Uint32>,
  int,
);

const _nteBadKeyset =
    -2146893802; // 0x80090016 NTE_BAD_KEYSET (container not found)
const _nteNoKey = -2146893811; // 0x8009000D
const _nteExists = -2146893809; // 0x8009000F
const _implHardware = 0x1; // NCRYPT_IMPL_HARDWARE_FLAG

/// CNG-backed P-256 keys. Prefers the Microsoft Platform Crypto Provider (TPM),
/// falls back to the Microsoft Software Key Storage Provider if the TPM
/// provider cannot create a key. Keys are per-user, created non-exportable (the
/// CNG default: no export policy is set), under immutable names. The tier is
/// taken from the provider's own NCRYPT_IMPL_TYPE_PROPERTY for the key, and a
/// private-key export attempt must fail before the key is reported protected.
class CngKeyBackend implements DesktopKeyBackend {
  CngKeyBackend() {
    final n = DynamicLibrary.open('ncrypt.dll');
    _open = n.lookupFunction<_Open, _OpenD>('NCryptOpenStorageProvider');
    _create = n.lookupFunction<_Create, _CreateD>('NCryptCreatePersistedKey');
    _openKey = n.lookupFunction<_OpenKey, _OpenKeyD>('NCryptOpenKey');
    _finalize = n.lookupFunction<_Fin, _FinD>('NCryptFinalizeKey');
    _free = n.lookupFunction<_Free, _FreeD>('NCryptFreeObject');
    _delete = n.lookupFunction<_Fin, _FinD>('NCryptDeleteKey');
    _sign = n.lookupFunction<_Sign, _SignD>('NCryptSignHash');
    _export = n.lookupFunction<_Export, _ExportD>('NCryptExportKey');
    _prop = n.lookupFunction<_GetProp, _GetPropD>('NCryptGetProperty');
  }
  late final _OpenD _open;
  late final _CreateD _create;
  late final _OpenKeyD _openKey;
  late final _FinD _finalize, _delete;
  late final _FreeD _free;
  late final _SignD _sign;
  late final _ExportD _export;
  late final _GetPropD _prop;

  static const _platform = 'Microsoft Platform Crypto Provider';
  static const _software = 'Microsoft Software Key Storage Provider';

  @override
  String get id => 'cng-p256';

  static String _name(String keyId) => 'app.otpanda.desktop.$keyId';

  void _ok(int status, String what) {
    if (status != 0) {
      throw NativeAuthException(
        'cng_${what}_${status.toUnsigned(32).toRadixString(16)}',
      );
    }
  }

  int _provider(String name) {
    final h = calloc<UintPtr>();
    final n = name.toNativeUtf16();
    try {
      _ok(_open(h, n, 0), 'open_provider');
      return h.value;
    } finally {
      calloc.free(h);
      calloc.free(n);
    }
  }

  @override
  Future<CreatedDesktopKey> create(String keyId) async {
    NativeAuthException? tpmFailure;
    for (final provider in [_platform, _software]) {
      int prov = 0, key = 0;
      try {
        prov = _provider(provider);
        key = _createIn(prov, keyId);
        final pub = _publicOf(key);
        _requirePrivateNotExportable(key);
        final impl = _implType(key);
        final hw = provider == _platform && (impl & _implHardware) != 0;
        return CreatedDesktopKey(
          pub,
          DesktopKeyProtection(
            hw
                ? DesktopProtectionTier.hardware
                : DesktopProtectionTier.osProtected,
            hw
                ? '$provider (TPM, reported by key property)'
                : '$provider (non-exportable, software)',
          ),
        );
      } on NativeAuthException catch (e) {
        // A half-made key under this immutable id must not linger.
        if (key != 0) {
          _delete(key, 0);
          key = 0;
        }
        if (provider == _platform && e.kind != 'key_exists') {
          tpmFailure = e;
          continue;
        }
        rethrow;
      } finally {
        if (key != 0) _free(key);
        if (prov != 0) _free(prov);
      }
    }
    throw tpmFailure ?? const NativeAuthException('unavailable');
  }

  int _createIn(int prov, String keyId) {
    final h = calloc<UintPtr>();
    final alg = 'ECDSA_P256'.toNativeUtf16();
    final name = _name(keyId).toNativeUtf16();
    try {
      final r = _create(prov, h, alg, name, 0, 0); // 0 flags: no overwrite
      if (r == _nteExists) throw const NativeAuthException('key_exists');
      _ok(r, 'create');
      final key = h.value;
      final f = _finalize(key, 0);
      if (f != 0) {
        _delete(key, 0);
        _ok(f, 'finalize');
      }
      return key;
    } finally {
      calloc.free(h);
      calloc.free(alg);
      calloc.free(name);
    }
  }

  Uint8List _publicOf(int key) {
    final type = 'ECCPUBLICBLOB'.toNativeUtf16();
    final len = calloc<Uint32>();
    try {
      _ok(_export(key, 0, type, nullptr, nullptr, 0, len, 0), 'export_pub_len');
      final buf = calloc<Uint8>(len.value);
      try {
        _ok(
          _export(key, 0, type, nullptr, buf, len.value, len, 0),
          'export_pub',
        );
        final b = buf.asTypedList(len.value);
        // BCRYPT_ECCKEY_BLOB: magic(4) cbKey(4)=32, then X, Y.
        final magic = ByteData.sublistView(Uint8List.fromList(b), 0, 8);
        if (magic.getUint32(0, Endian.little) != 0x31534345 ||
            magic.getUint32(4, Endian.little) != 32 ||
            b.length != 72) {
          throw const NativeAuthException('protocol');
        }
        return Uint8List.fromList([4, ...b.sublist(8, 72)]);
      } finally {
        calloc.free(buf);
      }
    } finally {
      calloc.free(type);
      calloc.free(len);
    }
  }

  /// Protection claim needs proof: the OS must refuse to export the private key.
  void _requirePrivateNotExportable(int key) {
    final type = 'ECCPRIVATEBLOB'.toNativeUtf16();
    final len = calloc<Uint32>();
    try {
      final r = _export(key, 0, type, nullptr, nullptr, 0, len, 0);
      if (r == 0) throw const NativeAuthException('key_exportable');
    } finally {
      calloc.free(type);
      calloc.free(len);
    }
  }

  int _implType(int key) {
    final p = 'Impl Type'.toNativeUtf16();
    final out = calloc<Uint32>();
    final n = calloc<Uint32>();
    try {
      final r = _prop(key, p, out.cast(), 4, n, 0);
      return r == 0 ? out.value : 0;
    } finally {
      calloc.free(p);
      calloc.free(out);
      calloc.free(n);
    }
  }

  /// Opens [keyId] in whichever provider holds it, or null if neither does.
  (int, int)? _find(String keyId) {
    for (final provider in [_platform, _software]) {
      int prov = 0;
      try {
        prov = _provider(provider);
      } on NativeAuthException {
        continue;
      }
      final h = calloc<UintPtr>();
      final name = _name(keyId).toNativeUtf16();
      try {
        final r = _openKey(prov, h, name, 0, 0);
        if (r == 0) return (prov, h.value);
        if (r != _nteNoKey && r != _nteBadKeyset) {
          // Provider could not answer: that is "unknown", not "absent".
          _free(prov);
          throw NativeAuthException(
            'cng_open_key_${r.toUnsigned(32).toRadixString(16)}',
          );
        }
      } finally {
        calloc.free(h);
        calloc.free(name);
      }
      _free(prov);
    }
    return null;
  }

  @override
  Future<Uint8List?> publicKey(String keyId) async {
    final f = _find(keyId);
    if (f == null) return null;
    try {
      return _publicOf(f.$2);
    } finally {
      _free(f.$2);
      _free(f.$1);
    }
  }

  @override
  Future<Uint8List> signDer(String keyId, Uint8List message) async {
    final f = _find(keyId);
    if (f == null) throw const NativeAuthException('key_unavailable');
    final hash = Uint8List.fromList(sha256.convert(message).bytes);
    final hp = calloc<Uint8>(32);
    final sig = calloc<Uint8>(64);
    final n = calloc<Uint32>();
    try {
      hp.asTypedList(32).setAll(0, hash);
      _ok(_sign(f.$2, nullptr, hp, 32, sig, 64, n, 0), 'sign');
      if (n.value != 64) throw const NativeAuthException('protocol');
      return derFromRaw(Uint8List.fromList(sig.asTypedList(64)));
    } finally {
      calloc.free(hp);
      calloc.free(sig);
      calloc.free(n);
      _free(f.$2);
      _free(f.$1);
    }
  }

  @override
  Future<void> delete(String keyId) async {
    final f = _find(keyId);
    if (f == null) return;
    // NCryptDeleteKey also frees the key handle on success.
    final r = _delete(f.$2, 0);
    _free(f.$1);
    if (r != 0) {
      _free(f.$2);
      _ok(r, 'delete');
    }
  }
}

base class _Blob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

typedef _Protect = Int32 Function(
  Pointer<_Blob>,
  Pointer<Utf16>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  Uint32,
  Pointer<_Blob>,
);
typedef _ProtectD = int Function(
  Pointer<_Blob>,
  Pointer<Utf16>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  int,
  Pointer<_Blob>,
);
typedef _Unprotect = Int32 Function(
  Pointer<_Blob>,
  Pointer<Pointer<Utf16>>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  Uint32,
  Pointer<_Blob>,
);
typedef _UnprotectD = int Function(
  Pointer<_Blob>,
  Pointer<Pointer<Utf16>>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  int,
  Pointer<_Blob>,
);
typedef _LocalFree = Pointer<Void> Function(Pointer<Void>);

/// Small secrets encrypted with DPAPI (CryptProtectData, current user scope)
/// and stored as files. Windows has no per-item secret store API that needs no
/// prompt, so ciphertext files are the store; plaintext is never written.
class DpapiVault implements DesktopSecretVault {
  DpapiVault(this.dir) {
    final c = DynamicLibrary.open('crypt32.dll');
    _protect = c.lookupFunction<_Protect, _ProtectD>('CryptProtectData');
    _unprotect = c.lookupFunction<_Unprotect, _UnprotectD>(
      'CryptUnprotectData',
    );
    _localFree = DynamicLibrary.open('kernel32.dll')
        .lookupFunction<_LocalFree, _LocalFree>('LocalFree');
  }
  final Directory dir;
  late final _ProtectD _protect;
  late final _UnprotectD _unprotect;
  late final _LocalFree _localFree;

  File _file(String name) => File('${dir.path}\\${encodeForName(name)}.dpapi');

  Uint8List _run(Uint8List input, bool protect) {
    final inBlob = calloc<_Blob>();
    final outBlob = calloc<_Blob>();
    final buf = calloc<Uint8>(input.isEmpty ? 1 : input.length);
    try {
      buf.asTypedList(input.length).setAll(0, input);
      inBlob.ref
        ..cbData = input.length
        ..pbData = buf;
      // CRYPTPROTECT_UI_FORBIDDEN (0x1): never show a prompt.
      final ok = protect
          ? _protect(inBlob, nullptr, nullptr, nullptr, nullptr, 1, outBlob)
          : _unprotect(inBlob, nullptr, nullptr, nullptr, nullptr, 1, outBlob);
      if (ok == 0) throw const NativeAuthException('dpapi_failed');
      final out = Uint8List.fromList(
        outBlob.ref.pbData.asTypedList(outBlob.ref.cbData),
      );
      _localFree(outBlob.ref.pbData.cast());
      return out;
    } finally {
      calloc.free(buf);
      calloc.free(inBlob);
      calloc.free(outBlob);
    }
  }

  @override
  Future<Uint8List?> read(String name) async {
    final f = _file(name);
    if (!await f.exists()) return null;
    return _run(await f.readAsBytes(), false);
  }

  @override
  Future<void> write(String name, Uint8List value) =>
      writeFileAtomic(_file(name), _run(value, true));

  @override
  Future<void> delete(String name) async {
    final f = _file(name);
    if (await f.exists()) await f.delete();
  }
}
