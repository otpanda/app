import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../native_auth.dart';
import '../native_phone_requester.dart';
import '../native_signing.dart';

/// What actually protects a desktop key. Reported only from attributes the OS
/// returned for the created key, never from the OS name or an assumption.
enum DesktopProtectionTier {
  /// The OS reports the key lives in hardware (TPM, Secure Enclave).
  hardware,

  /// An OS key store holds a key the OS will not export (software tier).
  osProtected,

  /// The key scalar is held by the OS secret store and can be read back by the
  /// same user session while it is unlocked (Linux Secret Service).
  osEncrypted,
}

class DesktopKeyProtection {
  const DesktopKeyProtection(this.tier, this.facility);
  final DesktopProtectionTier tier;

  /// Human readable name of the facility that gave this tier, from the OS.
  final String facility;
  Map<String, Object> toJson() => {'tier': tier.name, 'facility': facility};
  static DesktopKeyProtection fromJson(Object? v) {
    if (v is! Map ||
        v.length != 2 ||
        v['facility'] is! String ||
        (v['facility'] as String).length > 200) {
      throw const NativeAuthException('custody_unreadable');
    }
    final tier = DesktopProtectionTier.values
        .where((t) => t.name == v['tier'])
        .firstOrNull;
    if (tier == null) throw const NativeAuthException('custody_unreadable');
    return DesktopKeyProtection(tier, v['facility'] as String);
  }

  @override
  bool operator ==(Object other) =>
      other is DesktopKeyProtection &&
      other.tier == tier &&
      other.facility == facility;
  @override
  int get hashCode => Object.hash(tier, facility);
  @override
  String toString() => 'DesktopKeyProtection(${tier.name}, $facility)';
}

class CreatedDesktopKey {
  const CreatedDesktopKey(this.publicKey, this.protection);
  final Uint8List publicKey; // 65 bytes, 0x04 || X || Y
  final DesktopKeyProtection protection;
}

/// One OS key facility. Key ids are immutable: a key is created under a fresh
/// id, never renamed, never overwritten. [delete] is idempotent.
abstract interface class DesktopKeyBackend {
  /// Stable name recorded in the custody manifest; keys made by one backend
  /// are never opened through another.
  String get id;
  Future<CreatedDesktopKey> create(String keyId);
  Future<Uint8List?> publicKey(String keyId);
  Future<Uint8List> signDer(String keyId, Uint8List message);
  Future<void> delete(String keyId);
}

/// OS-encrypted storage for small secrets (the phone request record).
abstract interface class DesktopSecretVault {
  Future<Uint8List?> read(String name);
  Future<void> write(String name, Uint8List value);
  Future<void> delete(String name);
}

/// Durable compare-and-set cell. [transact] runs [f] with the current text
/// (null if never written) under an exclusive cross-process lock; a returned
/// non-null `next` is written atomically before [transact] completes.
abstract interface class DesktopStateCell {
  /// Flushes the current committed state and its directory entry to stable
  /// storage and says whether the OS confirmed it. False means durability is
  /// NOT established; callers must not delete anything the state still needs.
  Future<bool> sync();

  Future<R> transact<R>(
    FutureOr<({String? next, R result})> Function(String? current) f,
  );
}

class _Key {
  const _Key(this.keyId, this.publicKey, this.protection);
  final String keyId;
  final Uint8List publicKey;
  final DesktopKeyProtection protection;
  Map<String, Object> get json => {
    'keyId': keyId,
    'public': base64UrlNoPad(publicKey),
    'protection': protection.toJson(),
  };
  static _Key? decode(Object? v) {
    if (v == null) return null;
    if (v is! Map ||
        v.length != 3 ||
        v['keyId'] is! String ||
        !_idRe.hasMatch(v['keyId'] as String) ||
        v['public'] is! String) {
      throw const NativeAuthException('custody_unreadable');
    }
    final p = base64UrlDecodeNoPad(v['public'] as String);
    if (p.length != 65 || p.first != 4) {
      throw const NativeAuthException('custody_unreadable');
    }
    return _Key(
      v['keyId'] as String,
      p,
      DesktopKeyProtection.fromJson(v['protection']),
    );
  }
}

final _idRe = RegExp(r'^[a-f0-9]{32}$');
final _deviceRe = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

/// The whole durable ownership state. Holds no secret: key ids, public points,
/// the device id, and cleanup work. Unknown shape is an error, never "empty".
class _Manifest {
  const _Manifest({
    this.rev = 0,
    this.backend,
    this.deviceId,
    this.active,
    this.phone,
    this.general,
    this.phoneBase,
    this.creating = const {},
    this.garbage = const [],
  });
  final int rev;
  final String? backend, deviceId;
  final _Key? active, phone, general;

  /// Identity the phone request began under: [deviceId] and active key id
  /// (either may be null). adoptPhone refuses if either has changed.
  final ({String? deviceId, String? activeKeyId})? phoneBase;

  /// slot -> key id whose creation started and was never installed.
  final Map<String, String> creating;

  /// 'k:&lt;keyId&gt;' backend keys and 'r:&lt;keyId&gt;' phone records to delete.
  final List<String> garbage;

  static const empty = _Manifest();

  _Manifest copy({
    String? backend,
    Object? deviceId = _keep,
    Object? active = _keep,
    Object? phone = _keep,
    Object? general = _keep,
    Object? phoneBase = _keep,
    Map<String, String>? creating,
    List<String>? garbage,
  }) => _Manifest(
    rev: rev + 1,
    backend: backend ?? this.backend,
    deviceId: identical(deviceId, _keep) ? this.deviceId : deviceId as String?,
    active: identical(active, _keep) ? this.active : active as _Key?,
    phone: identical(phone, _keep) ? this.phone : phone as _Key?,
    general: identical(general, _keep) ? this.general : general as _Key?,
    phoneBase: identical(phoneBase, _keep)
        ? this.phoneBase
        : phoneBase as ({String? deviceId, String? activeKeyId})?,
    creating: creating ?? this.creating,
    garbage: garbage ?? this.garbage,
  );

  String encode() => jsonEncode({
    'v': 1,
    'rev': rev,
    'backend': backend,
    'deviceId': deviceId,
    'active': active?.json,
    'phone': phone?.json,
    'general': general?.json,
    'phoneBase': phoneBase == null
        ? null
        : {
            'deviceId': phoneBase!.deviceId,
            'activeKeyId': phoneBase!.activeKeyId,
          },
    'creating': creating,
    'garbage': garbage,
  });

  static _Manifest decode(String? raw) {
    if (raw == null) return empty;
    try {
      final v = jsonDecode(raw);
      if (v is! Map ||
          v['v'] != 1 ||
          v.length != 10 ||
          v['rev'] is! int ||
          v['creating'] is! Map ||
          v['garbage'] is! List) {
        throw const NativeAuthException('custody_unreadable');
      }
      final creating = <String, String>{};
      (v['creating'] as Map).forEach((k, x) {
        if (!{'active', 'phone', 'general'}.contains(k) ||
            x is! String ||
            !_idRe.hasMatch(x)) {
          throw const NativeAuthException('custody_unreadable');
        }
        creating[k as String] = x;
      });
      final garbage = <String>[];
      for (final g in v['garbage'] as List) {
        if (g is! String || !RegExp(r'^[kr]:[a-f0-9]{32}$').hasMatch(g)) {
          throw const NativeAuthException('custody_unreadable');
        }
        garbage.add(g);
      }
      final device = v['deviceId'];
      if (device != null &&
          (device is! String || !_deviceRe.hasMatch(device))) {
        throw const NativeAuthException('custody_unreadable');
      }
      final backend = v['backend'];
      if (backend != null && (backend is! String || backend.length > 40)) {
        throw const NativeAuthException('custody_unreadable');
      }
      ({String? deviceId, String? activeKeyId})? base;
      final pb = v['phoneBase'];
      if (pb != null) {
        if (pb is! Map ||
            pb.length != 2 ||
            (pb['deviceId'] != null &&
                (pb['deviceId'] is! String ||
                    !_deviceRe.hasMatch(pb['deviceId']))) ||
            (pb['activeKeyId'] != null &&
                (pb['activeKeyId'] is! String ||
                    !_idRe.hasMatch(pb['activeKeyId'])))) {
          throw const NativeAuthException('custody_unreadable');
        }
        base = (
          deviceId: pb['deviceId'] as String?,
          activeKeyId: pb['activeKeyId'] as String?,
        );
      }
      return _Manifest(
        rev: v['rev'] as int,
        phoneBase: base,
        backend: backend as String?,
        deviceId: device as String?,
        active: _Key.decode(v['active']),
        phone: _Key.decode(v['phone']),
        general: _Key.decode(v['general']),
        creating: creating,
        garbage: garbage,
      );
    } on NativeAuthException {
      rethrow;
    } catch (_) {
      throw const NativeAuthException('custody_unreadable');
    }
  }
}

const Object _keep = Object();

/// Added capability the primary composes the phone requester from.
abstract interface class DesktopPhoneCustody {
  /// Phone request record, held only in OS-encrypted storage, bound to the
  /// current phone pending key.
  PhoneRequestCustody get phoneCustody;

  /// Phone request key slot. Same shape as the Android phone key: only
  /// beginNewKey and pending signing are allowed.
  NativeKeystore get phoneKey;

  /// Atomically makes the pending phone key the active identity key for [id],
  /// after checking its public point is [expectedPublic]. Replays of the exact
  /// same adoption succeed; any other identity is refused.
  Future<void> adoptPhone(String id, Uint8List expectedPublic);

  /// Protection of the key a sign-in would use now (phone pending key, else
  /// the active key). Throws if no key exists yet.
  Future<DesktopKeyProtection> protection();
}

/// Desktop key and device custody. All durable state transitions go through one
/// manifest cell. Keys are created under fresh ids and never renamed; a key is
/// deleted only after the manifest that stops referencing it is committed.
class DesktopCustody implements DesktopPhoneCustody {
  DesktopCustody({
    required this.backend,
    required this.vault,
    required this.state,
    Random? random,
  }) : _random = random ?? Random.secure() {
    keystore = _ActiveKeystore(this);
    phoneKey = _PhoneKey(this);
    phoneCustody = _PhoneRecord(this);
    store = _DeviceStore(this);
  }

  final DesktopKeyBackend backend;
  final DesktopSecretVault vault;
  final DesktopStateCell state;
  final Random _random;

  late final NativeKeystore keystore;
  @override
  late final NativeKeystore phoneKey;
  @override
  late final PhoneRequestCustody phoneCustody;
  late final NativeSecureStore store;

  Future<void> _tail = Future<void>.value();

  /// In-process serialisation; the state cell serialises across processes.
  Future<T> _run<T>(Future<T> Function() f) {
    final r = _tail.then((_) => f());
    _tail = r.then<void>((_) {}, onError: (_) {});
    return r;
  }

  String _newId() => List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  Future<T> _tx<T>(
    T Function(_Manifest m, void Function(_Manifest next) set) f,
  ) => state.transact<T>((raw) {
    final m = _Manifest.decode(raw);
    _Manifest? next;
    final r = f(m, (n) => next = n);
    return (next: next?.encode(), result: r);
  });

  Future<_Manifest> _read() => state.transact<_Manifest>(
    (raw) => (next: null, result: _Manifest.decode(raw)),
  );

  /// Deletes what the committed manifest says is garbage, then records it done.
  /// Safe to repeat: each delete is idempotent and the list shrinks only after.
  Future<void> _collect() async {
    final m = await _read();
    if (m.garbage.isEmpty) return;
    // A rolled-back manifest could still name these keys. Delete only once the
    // manifest that retired them is confirmed on stable storage; otherwise keep
    // everything and retry at the next operation.
    if (!await state.sync()) return;
    for (final g in m.garbage) {
      final id = g.substring(2);
      if (g.startsWith('k:')) {
        await backend.delete(id);
      } else {
        await vault.delete(_recordName(id));
      }
    }
    final done = List<String>.of(m.garbage);
    await _tx<void>((cur, set) {
      final left = cur.garbage.where((g) => !done.contains(g)).toList();
      if (left.length != cur.garbage.length) set(cur.copy(garbage: left));
    });
  }

  static String _recordName(String keyId) => 'phone/$keyId';

  void _checkBackend(_Manifest m) {
    if (m.backend != null && m.backend != backend.id) {
      throw const NativeAuthException('custody_backend_mismatch');
    }
  }

  /// Creates a key for [slot]. Step 1 durably records the intent (an earlier
  /// unfinished attempt for the slot becomes garbage: it was never exposed).
  /// Step 2 creates the OS key. Step 3 installs it, atomically retiring
  /// whatever [retire] says. If another process raced step 1, step 3 refuses
  /// and the key made here is deleted.
  Future<_Key> _create(
    String slot,
    List<String> Function(_Manifest m) retire,
    _Manifest Function(_Manifest m, _Key k) install,
  ) async {
    final keyId = _newId();
    await _tx<void>((m, set) {
      _checkBackend(m);
      final creating = Map<String, String>.of(m.creating);
      final stale = creating[slot];
      creating[slot] = keyId;
      set(
        m.copy(
          backend: backend.id,
          creating: creating,
          garbage: [if (stale != null) 'k:$stale', ...m.garbage],
        ),
      );
    });
    final made = await backend.create(keyId);
    if (made.publicKey.length != 65 || made.publicKey.first != 4) {
      await backend.delete(keyId);
      throw const NativeAuthException('protocol');
    }
    final key = _Key(keyId, made.publicKey, made.protection);
    final ok = await _tx<bool>((m, set) {
      if (m.creating[slot] != keyId) return false;
      final creating = Map<String, String>.of(m.creating)..remove(slot);
      final next = install(m, key);
      set(
        next.copy(creating: creating, garbage: [...retire(m), ...next.garbage]),
      );
      return true;
    });
    if (!ok) {
      await backend.delete(keyId);
      throw const NativeAuthException('unavailable');
    }
    await _collect();
    return key;
  }

  Future<void> _verifyPresent(_Key k) async {
    final p = await backend.publicKey(k.keyId);
    if (p == null || !_same(p, k.publicKey)) {
      // Never recreate or replace: the OS lost or changed the key.
      throw const NativeAuthException('key_unavailable');
    }
  }

  static bool _same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }

  // ---- active identity key -------------------------------------------------

  Future<Uint8List> _ensure() => _run(() async {
    await _collect();
    final m = await _read();
    _checkBackend(m);
    final a = m.active;
    if (a != null) {
      await _verifyPresent(a);
      return a.publicKey;
    }
    final k = await _create(
      'active',
      (_) => const [],
      (m, k) => m.copy(active: k),
    );
    return k.publicKey;
  });

  Future<Uint8List> _beginGeneral() => _run(() async {
    await _collect();
    final k = await _create(
      'general',
      (m) => [if (m.general != null) 'k:${m.general!.keyId}'],
      (m, k) => m.copy(general: k),
    );
    return k.publicKey;
  });

  Future<void> _commitGeneral() => _run(() async {
    await _tx<void>((m, set) {
      final g = m.general;
      if (g == null) throw const NativeAuthException('no_pending_key');
      set(
        m.copy(
          active: g,
          general: null,
          garbage: [if (m.active != null) 'k:${m.active!.keyId}', ...m.garbage],
        ),
      );
    });
    await _collect();
  });

  Future<void> _discardGeneral() => _run(() async {
    await _tx<void>((m, set) {
      final g = m.general;
      if (g == null) return;
      set(m.copy(general: null, garbage: ['k:${g.keyId}', ...m.garbage]));
    });
    await _collect();
  });

  Future<Uint8List> _sign(bool pending, Uint8List message) => _run(() async {
    final m = await _read();
    _checkBackend(m);
    final k = pending ? m.general : m.active;
    if (k == null) throw const NativeAuthException('key_unavailable');
    await _verifyPresent(k);
    return backend.signDer(k.keyId, message);
  });

  Future<void> _deleteActive() => _run(() async {
    await _tx<void>((m, set) {
      final a = m.active;
      if (a == null) return;
      set(m.copy(active: null, garbage: ['k:${a.keyId}', ...m.garbage]));
    });
    await _collect();
  });

  // ---- phone request slot --------------------------------------------------

  Future<Uint8List> _beginPhone() => _run(() async {
    await _collect();
    final m = await _read();
    _checkBackend(m);
    final old = m.phone;
    if (old != null && await vault.read(_recordName(old.keyId)) != null) {
      // A request record owns this key. Never replace it.
      throw const NativeAuthException('phone_request_in_progress');
    }
    final k = await _create(
      'phone',
      (m) => [if (m.phone != null) 'k:${m.phone!.keyId}'],
      (m, k) => m.copy(
        phone: k,
        phoneBase: (deviceId: m.deviceId, activeKeyId: m.active?.keyId),
      ),
    );
    return k.publicKey;
  });

  Future<Uint8List> _signPhone(Uint8List message) => _run(() async {
    final m = await _read();
    _checkBackend(m);
    final k = m.phone;
    if (k == null) throw const NativeAuthException('phone_key_missing');
    await _verifyPresent(k);
    return backend.signDer(k.keyId, message);
  });

  Future<_Key> _phoneSlot() async {
    final m = await _read();
    _checkBackend(m);
    final k = m.phone;
    if (k == null) throw const NativeAuthException('phone_key_missing');
    return k;
  }

  @override
  Future<void> adoptPhone(String id, Uint8List expectedPublic) => _run(
    () async {
      if (!_deviceRe.hasMatch(id)) {
        throw const NativeAuthException('protocol');
      }
      await _tx<void>((m, set) {
        _checkBackend(m);
        final p = m.phone;
        if (p != null && _same(p.publicKey, expectedPublic)) {
          // The identity may not move while the request is pending: another
          // sign-in, device id write or key change would be overwritten.
          final b = m.phoneBase;
          if (b == null ||
              b.deviceId != m.deviceId ||
              b.activeKeyId != m.active?.keyId) {
            throw const NativeAuthException('phone_identity_changed');
          }
          set(
            m.copy(
              deviceId: id,
              active: p,
              phone: null,
              phoneBase: null,
              garbage: [
                if (m.active != null && m.active!.keyId != p.keyId)
                  'k:${m.active!.keyId}',
                'r:${p.keyId}',
                ...m.garbage,
              ],
            ),
          );
          return;
        }
        final a = m.active;
        if (a != null && _same(a.publicKey, expectedPublic)) {
          if (m.deviceId == id) return; // exact replay of a committed adoption
          throw const NativeAuthException('phone_identity_changed');
        }
        throw const NativeAuthException('phone_key_changed');
      });
      await _collect();
    },
  );

  @override
  Future<DesktopKeyProtection> protection() => _run(() async {
    final m = await _read();
    final k = m.phone ?? m.active ?? m.general;
    if (k == null) throw const NativeAuthException('key_unavailable');
    return k.protection;
  });

  // ---- device id -----------------------------------------------------------

  Future<String?> _readDevice() async => (await _read()).deviceId;
  Future<void> _writeDevice(String id) => _run(() async {
    if (!_deviceRe.hasMatch(id)) throw const NativeAuthException('protocol');
    await _tx<void>((m, set) {
      if (m.deviceId != id) set(m.copy(deviceId: id));
    });
  });
  Future<void> _clearDevice() => _run(() async {
    await _tx<void>((m, set) {
      if (m.deviceId != null) set(m.copy(deviceId: null));
    });
  });
}

class _ActiveKeystore implements NativeKeystore {
  _ActiveKeystore(this.c);
  final DesktopCustody c;
  @override
  Future<Uint8List> ensureKey() => c._ensure();
  @override
  Future<Uint8List> beginNewKey() => c._beginGeneral();
  @override
  Future<void> commitNewKey() => c._commitGeneral();
  @override
  Future<void> discardNewKey() => c._discardGeneral();
  @override
  Future<bool> hasPendingKey() async => (await c._read()).general != null;
  @override
  Future<Uint8List> signDer(Uint8List message, {bool pending = false}) =>
      c._sign(pending, message);
  @override
  Future<void> deleteKey() => c._deleteActive();
}

class _PhoneKey implements NativeKeystore {
  _PhoneKey(this.c);
  final DesktopCustody c;
  @override
  Future<Uint8List> beginNewKey() => c._beginPhone();
  @override
  Future<Uint8List> signDer(Uint8List message, {bool pending = false}) async {
    if (!pending) throw const NativeAuthException('phone_key_purpose');
    return c._signPhone(message);
  }

  @override
  Future<void> commitNewKey() async =>
      throw const NativeAuthException('phone_atomic_adopt_required');
  @override
  Future<void> discardNewKey() async =>
      throw const NativeAuthException('phone_key_purpose');
  @override
  Future<void> deleteKey() async =>
      throw const NativeAuthException('phone_key_purpose');
  @override
  Future<Uint8List> ensureKey() async =>
      throw const NativeAuthException('phone_key_purpose');
  @override
  Future<bool> hasPendingKey() async =>
      throw const NativeAuthException('phone_key_purpose');
}

class _PhoneRecord implements PhoneRequestCustody {
  _PhoneRecord(this.c);
  final DesktopCustody c;
  @override
  Future<String?> read() => c._run(() async {
    final m = await c._read();
    c._checkBackend(m);
    final k = m.phone;
    if (k == null) return null;
    final raw = await c.vault.read(DesktopCustody._recordName(k.keyId));
    return raw == null ? null : utf8.decode(raw);
  });
  @override
  Future<void> write(String value) => c._run(() async {
    final k = await c._phoneSlot();
    await c.vault.write(
      DesktopCustody._recordName(k.keyId),
      Uint8List.fromList(utf8.encode(value)),
    );
  });

  /// Removes only the record. The pending key is neither deleted nor promoted.
  @override
  Future<void> clear() => c._run(() async {
    final m = await c._read();
    final k = m.phone;
    if (k == null) return;
    await c.vault.delete(DesktopCustody._recordName(k.keyId));
  });
  @override
  Future<Uint8List> pendingPublicKey() => c._run(() async {
    final k = await c._phoneSlot();
    await c._verifyPresent(k);
    return k.publicKey;
  });
}

class _DeviceStore implements NativeSecureStore {
  _DeviceStore(this.c);
  final DesktopCustody c;
  @override
  Future<String?> readDeviceId() => c._readDevice();
  @override
  Future<void> writeDeviceId(String id) => c._writeDevice(id);
  @override
  Future<void> clear() => c._clearDevice();
}
