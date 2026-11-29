import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../native_auth.dart';
import 'desktop_custody.dart';

// Security.framework / CoreFoundation through dart:ffi (no Swift plugin, so the
// generated macos runner is untouched). NOT run on macOS from this environment:
// compile-checked only. Apple documents errSecMissingEntitlement (-34018) when a
// Secure Enclave key is filed without the restricted keychain-access-groups
// entitlement (developer.apple.com/documentation/security/errsecmissingentitlement);
// an unsigned or ad hoc build therefore falls back to a software key and is
// labelled that way.

typedef _P = Pointer<Void>;
typedef _Rel = Void Function(_P);
typedef _RelD = void Function(_P);
typedef _DictNew = _P Function(_P, IntPtr, _P, _P);
typedef _DictNewD = _P Function(_P, int, _P, _P);
typedef _DictSet = Void Function(_P, _P, _P);
typedef _DictSetD = void Function(_P, _P, _P);
typedef _DictGet = _P Function(_P, _P);
typedef _DictGetD = _P Function(_P, _P);
typedef _StrNew = _P Function(_P, Pointer<Utf8>, Uint32);
typedef _StrNewD = _P Function(_P, Pointer<Utf8>, int);
typedef _DataNew = _P Function(_P, Pointer<Uint8>, IntPtr);
typedef _DataNewD = _P Function(_P, Pointer<Uint8>, int);
typedef _DataLen = IntPtr Function(_P);
typedef _DataLenD = int Function(_P);
typedef _DataPtr = Pointer<Uint8> Function(_P);
typedef _NumNew = _P Function(_P, IntPtr, Pointer<Int32>);
typedef _NumNewD = _P Function(_P, int, Pointer<Int32>);
typedef _Equal = Uint8 Function(_P, _P);
typedef _EqualD = int Function(_P, _P);
typedef _RandKey = _P Function(_P, Pointer<_P>);
typedef _Copy1 = _P Function(_P);
typedef _CopyExt = _P Function(_P, Pointer<_P>);
typedef _Sig = _P Function(_P, _P, _P, Pointer<_P>);
typedef _ItemMatch = Int32 Function(_P, Pointer<_P>);
typedef _ItemMatchD = int Function(_P, Pointer<_P>);
typedef _ItemAdd = Int32 Function(_P, Pointer<_P>);
typedef _ItemAddD = int Function(_P, Pointer<_P>);
typedef _ItemDel = Int32 Function(_P);
typedef _ItemDelD = int Function(_P);
typedef _ItemUpd = Int32 Function(_P, _P);
typedef _ItemUpdD = int Function(_P, _P);

const _errNotFound = -25300;
const _errDuplicate = -25299;
const _utf8 = 0x08000100;
const _int32Type = 3; // kCFNumberSInt32Type

class _Cf {
  _Cf() {
    final cf = DynamicLibrary.open(
      '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
    );
    sec = DynamicLibrary.open(
      '/System/Library/Frameworks/Security.framework/Security',
    );
    release = cf.lookupFunction<_Rel, _RelD>('CFRelease');
    dictNew = cf.lookupFunction<_DictNew, _DictNewD>(
      'CFDictionaryCreateMutable',
    );
    dictSet = cf.lookupFunction<_DictSet, _DictSetD>('CFDictionarySetValue');
    dictGet = cf.lookupFunction<_DictGet, _DictGetD>('CFDictionaryGetValue');
    strNew = cf.lookupFunction<_StrNew, _StrNewD>('CFStringCreateWithCString');
    dataNew = cf.lookupFunction<_DataNew, _DataNewD>('CFDataCreate');
    dataLen = cf.lookupFunction<_DataLen, _DataLenD>('CFDataGetLength');
    dataPtr = cf.lookupFunction<_DataPtr, _DataPtr>('CFDataGetBytePtr');
    numNew = cf.lookupFunction<_NumNew, _NumNewD>('CFNumberCreate');
    equal = cf.lookupFunction<_Equal, _EqualD>('CFEqual');
    keyCb = cf.lookup<Void>('kCFTypeDictionaryKeyCallBacks').cast();
    valCb = cf.lookup<Void>('kCFTypeDictionaryValueCallBacks').cast();
    yes = cf.lookup<_P>('kCFBooleanTrue').value;
    no = cf.lookup<_P>('kCFBooleanFalse').value;
  }
  late final DynamicLibrary sec;
  late final _RelD release;
  late final _DictNewD dictNew;
  late final _DictSetD dictSet;
  late final _DictGetD dictGet;
  late final _StrNewD strNew;
  late final _DataNewD dataNew;
  late final _DataLenD dataLen;
  late final _DataPtr dataPtr;
  late final _NumNewD numNew;
  late final _EqualD equal;
  late final _P keyCb, valCb, yes, no;

  _P k(String name) => sec.lookup<_P>(name).value;

  /// Owns every CF object made through it; [free] releases them all.
  final _owned = <_P>[];
  _P own(_P p) {
    if (p == nullptr) throw const NativeAuthException('keychain_failed');
    _owned.add(p);
    return p;
  }

  _P dict() => own(dictNew(nullptr, 0, keyCb, valCb));
  _P str(String s) {
    final c = s.toNativeUtf8();
    try {
      return own(strNew(nullptr, c, _utf8));
    } finally {
      calloc.free(c);
    }
  }

  _P data(List<int> b) {
    final p = calloc<Uint8>(b.isEmpty ? 1 : b.length);
    try {
      p.asTypedList(b.length).setAll(0, b);
      return own(dataNew(nullptr, p, b.length));
    } finally {
      calloc.free(p);
    }
  }

  _P num32(int v) {
    final p = calloc<Int32>()..value = v;
    try {
      return own(numNew(nullptr, _int32Type, p));
    } finally {
      calloc.free(p);
    }
  }

  Uint8List bytes(_P d) =>
      Uint8List.fromList(dataPtr(d).asTypedList(dataLen(d)));

  void free() {
    for (final p in _owned.reversed) {
      release(p);
    }
    _owned.clear();
  }
}

/// SecKey P-256 keys in the user's keychain, non-extractable, found by an
/// application tag that embeds the immutable key id. A Secure Enclave key is
/// attempted first; it is reported as hardware only if the key's own attributes
/// say its token is the Secure Enclave.
class MacSecKeyBackend implements DesktopKeyBackend {
  MacSecKeyBackend({this.tryEnclave = true});
  final bool tryEnclave;

  @override
  String get id => 'seckey-p256';

  static Uint8List _tag(String keyId) =>
      Uint8List.fromList('app.otpanda.desktop.$keyId'.codeUnits);

  _P _base(_Cf cf, String keyId) {
    final q = cf.dict();
    cf.dictSet(q, cf.k('kSecClass'), cf.k('kSecClassKey'));
    cf.dictSet(
      q,
      cf.k('kSecAttrKeyType'),
      cf.k('kSecAttrKeyTypeECSECPrimeRandom'),
    );
    cf.dictSet(q, cf.k('kSecAttrApplicationTag'), cf.data(_tag(keyId)));
    return q;
  }

  _P? _lookup(_Cf cf, String keyId) {
    final q = _base(cf, keyId);
    cf.dictSet(q, cf.k('kSecReturnRef'), cf.yes);
    final fn = cf.sec.lookupFunction<_ItemMatch, _ItemMatchD>(
      'SecItemCopyMatching',
    );
    final out = calloc<_P>();
    try {
      final r = fn(q, out);
      if (r == _errNotFound) return null;
      if (r != 0) {
        throw NativeAuthException(
          'keychain_lookup_${r.toUnsigned(32).toRadixString(16)}',
        );
      }
      return cf.own(out.value);
    } finally {
      calloc.free(out);
    }
  }

  _P _makeKey(_Cf cf, String keyId, bool enclave) {
    final priv = cf.dict();
    cf.dictSet(priv, cf.k('kSecAttrIsPermanent'), cf.yes);
    // Documented attribute: the private key may not be exported.
    cf.dictSet(priv, cf.k('kSecAttrIsExtractable'), cf.no);
    cf.dictSet(priv, cf.k('kSecAttrApplicationTag'), cf.data(_tag(keyId)));
    final attrs = cf.dict();
    cf.dictSet(
      attrs,
      cf.k('kSecAttrKeyType'),
      cf.k('kSecAttrKeyTypeECSECPrimeRandom'),
    );
    cf.dictSet(attrs, cf.k('kSecAttrKeySizeInBits'), cf.num32(256));
    cf.dictSet(attrs, cf.k('kSecPrivateKeyAttrs'), priv);
    if (enclave) {
      cf.dictSet(
        attrs,
        cf.k('kSecAttrTokenID'),
        cf.k('kSecAttrTokenIDSecureEnclave'),
      );
    }
    final fn = cf.sec.lookupFunction<_RandKey, _RandKey>(
      'SecKeyCreateRandomKey',
    );
    final err = calloc<_P>();
    try {
      final k = fn(attrs, err);
      if (k == nullptr) {
        throw const NativeAuthException('keychain_create_failed');
      }
      return cf.own(k);
    } finally {
      calloc.free(err);
    }
  }

  /// The label needs proof: the OS must refuse to export the private key.
  /// Unproven here (not run on macOS); CI must show this passing.
  void _requirePrivateNotExportable(_Cf cf, _P key) {
    final extFn = cf.sec.lookupFunction<_CopyExt, _CopyExt>(
      'SecKeyCopyExternalRepresentation',
    );
    final err = calloc<_P>();
    try {
      final d = extFn(key, err);
      if (d != nullptr) {
        cf.own(d);
        throw const NativeAuthException('key_exportable');
      }
    } finally {
      calloc.free(err);
    }
  }

  Uint8List _public(_Cf cf, _P key) {
    final pubFn = cf.sec.lookupFunction<_Copy1, _Copy1>('SecKeyCopyPublicKey');
    final extFn = cf.sec.lookupFunction<_CopyExt, _CopyExt>(
      'SecKeyCopyExternalRepresentation',
    );
    final pub = cf.own(pubFn(key));
    final err = calloc<_P>();
    try {
      final d = extFn(pub, err);
      if (d == nullptr) throw const NativeAuthException('keychain_failed');
      final b = cf.bytes(cf.own(d));
      if (b.length != 65 || b.first != 4) {
        throw const NativeAuthException('protocol');
      }
      return b;
    } finally {
      calloc.free(err);
    }
  }

  bool _isEnclave(_Cf cf, _P key) {
    final fn = cf.sec.lookupFunction<_Copy1, _Copy1>('SecKeyCopyAttributes');
    final a = fn(key);
    if (a == nullptr) return false;
    cf.own(a);
    final tok = cf.dictGet(a, cf.k('kSecAttrTokenID'));
    return tok != nullptr &&
        cf.equal(tok, cf.k('kSecAttrTokenIDSecureEnclave')) != 0;
  }

  @override
  Future<CreatedDesktopKey> create(String keyId) async {
    final cf = _Cf();
    try {
      if (_lookup(cf, keyId) != null) {
        throw const NativeAuthException('key_exists');
      }
      _P? key;
      if (tryEnclave) {
        try {
          key = _makeKey(cf, keyId, true);
        } on NativeAuthException {
          key = null; // e.g. -34018 without the entitlement: use a software key
        }
      }
      key ??= _makeKey(cf, keyId, false);
      try {
        _requirePrivateNotExportable(cf, key);
      } on NativeAuthException {
        await delete(keyId); // never leave a key whose protection is unproven
        rethrow;
      }
      final hw = _isEnclave(cf, key);
      return CreatedDesktopKey(
        _public(cf, key),
        DesktopKeyProtection(
          hw
              ? DesktopProtectionTier.hardware
              : DesktopProtectionTier.osProtected,
          hw
              ? 'Secure Enclave key (token attribute)'
              : 'macOS Keychain SecKey (non-exportable, software)',
        ),
      );
    } finally {
      cf.free();
    }
  }

  @override
  Future<Uint8List?> publicKey(String keyId) async {
    final cf = _Cf();
    try {
      final k = _lookup(cf, keyId);
      return k == null ? null : _public(cf, k);
    } finally {
      cf.free();
    }
  }

  @override
  Future<Uint8List> signDer(String keyId, Uint8List message) async {
    final cf = _Cf();
    try {
      final k = _lookup(cf, keyId);
      if (k == null) throw const NativeAuthException('key_unavailable');
      final fn = cf.sec.lookupFunction<_Sig, _Sig>('SecKeyCreateSignature');
      final err = calloc<_P>();
      try {
        final s = fn(
          k,
          cf.k('kSecKeyAlgorithmECDSASignatureMessageX962SHA256'),
          cf.data(message),
          err,
        );
        if (s == nullptr) {
          throw const NativeAuthException('keychain_sign_failed');
        }
        return cf.bytes(cf.own(s)); // X9.62 DER
      } finally {
        calloc.free(err);
      }
    } finally {
      cf.free();
    }
  }

  @override
  Future<void> delete(String keyId) async {
    final cf = _Cf();
    try {
      final q = _base(cf, keyId);
      final fn = cf.sec.lookupFunction<_ItemDel, _ItemDelD>('SecItemDelete');
      final r = fn(q);
      if (r != 0 && r != _errNotFound) {
        throw NativeAuthException(
          'keychain_delete_${r.toUnsigned(32).toRadixString(16)}',
        );
      }
    } finally {
      cf.free();
    }
  }
}

/// Generic-password items in the user's keychain for small secrets.
class MacKeychainVault implements DesktopSecretVault {
  MacKeychainVault({this.service = 'app.otpanda.desktop'});
  final String service;

  _P _q(_Cf cf, String name) {
    final q = cf.dict();
    cf.dictSet(q, cf.k('kSecClass'), cf.k('kSecClassGenericPassword'));
    cf.dictSet(q, cf.k('kSecAttrService'), cf.str(service));
    cf.dictSet(q, cf.k('kSecAttrAccount'), cf.str(name));
    return q;
  }

  @override
  Future<Uint8List?> read(String name) async {
    final cf = _Cf();
    try {
      final q = _q(cf, name);
      cf.dictSet(q, cf.k('kSecReturnData'), cf.yes);
      cf.dictSet(q, cf.k('kSecMatchLimit'), cf.k('kSecMatchLimitOne'));
      final fn = cf.sec.lookupFunction<_ItemMatch, _ItemMatchD>(
        'SecItemCopyMatching',
      );
      final out = calloc<_P>();
      try {
        final r = fn(q, out);
        if (r == _errNotFound) return null;
        if (r != 0) throw const NativeAuthException('keychain_unavailable');
        return cf.bytes(cf.own(out.value));
      } finally {
        calloc.free(out);
      }
    } finally {
      cf.free();
    }
  }

  @override
  Future<void> write(String name, Uint8List value) async {
    final cf = _Cf();
    try {
      final add = _q(cf, name);
      cf.dictSet(add, cf.k('kSecValueData'), cf.data(value));
      final addFn = cf.sec.lookupFunction<_ItemAdd, _ItemAddD>('SecItemAdd');
      var r = addFn(add, nullptr);
      if (r == _errDuplicate) {
        final upd = cf.dict();
        cf.dictSet(upd, cf.k('kSecValueData'), cf.data(value));
        final updFn = cf.sec.lookupFunction<_ItemUpd, _ItemUpdD>(
          'SecItemUpdate',
        );
        r = updFn(_q(cf, name), upd);
      }
      if (r != 0) throw const NativeAuthException('keychain_unavailable');
    } finally {
      cf.free();
    }
  }

  @override
  Future<void> delete(String name) async {
    final cf = _Cf();
    try {
      final fn = cf.sec.lookupFunction<_ItemDel, _ItemDelD>('SecItemDelete');
      final r = fn(_q(cf, name));
      if (r != 0 && r != _errNotFound) {
        throw const NativeAuthException('keychain_unavailable');
      }
    } finally {
      cf.free();
    }
  }
}
