import 'dart:convert';

import 'package:flutter/services.dart';

import 'native_auth.dart';
import 'native_handoff.dart';
import 'native_signing.dart';

/// Android's pending key and encrypted no-backup record. Never accepts a
/// plaintext fallback. Desktop must supply an equivalent OS-backed adapter.
abstract interface class PhoneRequestCustody {
  Future<String?> read();
  Future<void> write(String value);
  Future<void> clear();
  Future<Uint8List> pendingPublicKey();
}

class ChannelPhoneRequestCustody implements PhoneRequestCustody {
  const ChannelPhoneRequestCustody([
    this.channel = const MethodChannel('app.otpanda/native'),
  ]);
  final MethodChannel channel;
  @override
  Future<String?> read() => channel.invokeMethod<String>('phonePendingRead');
  @override
  Future<void> write(String value) =>
      channel.invokeMethod<void>('phonePendingWrite', {'value': value});
  @override
  Future<void> clear() => channel.invokeMethod<void>('phonePendingClear');
  @override
  Future<Uint8List> pendingPublicKey() async =>
      (await channel.invokeMethod<Uint8List>('phonePendingKey'))!;
}

class NativePhoneRequest {
  const NativePhoneRequest(
    this.requestId,
    this.rendezvous,
    this.number,
    this.expiresAt,
  );
  final String requestId, rendezvous;
  final String? number;
  final int expiresAt;
  String get qr =>
      jsonEncode(['otpanda-phone-signin', 1, requestId, rendezvous]);
}

/// Not mounted. An interrupted claim retains the EXACT verifier and nonce.
/// Access is returned to the existing root/session owner, never persisted here.
class NativePhoneRequester {
  NativePhoneRequester({
    required this.post,
    required this.key,
    required this.custody,
    required this.deviceStore,
    this.adopt,
    int Function()? now,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch);
  final JsonPost post;
  final NativeKeystore key;
  final PhoneRequestCustody custody;
  final NativeSecureStore deviceStore;
  final Future<void> Function(String deviceId, Uint8List publicKey)? adopt;
  final int Function() now;
  bool _busy = false;
  static final _id = RegExp(r'^[A-Za-z0-9_-]{12}$'),
      _token = RegExp(r'^otpda_[A-Za-z0-9_-]{55}$'),
      _nonce = RegExp(r'^[A-Za-z0-9_-]{43}$');
  Future<T> _run<T>(Future<T> Function() fn) async {
    if (_busy) throw const NativeAuthException('busy');
    _busy = true;
    try {
      return await fn();
    } finally {
      _busy = false;
    }
  }

  Future<Map<String, dynamic>?> _read() async {
    final raw = await custody.read();
    if (raw == null) return null;
    final v = jsonDecode(raw);
    if (v is! Map<String, dynamic> ||
        v['v'] != 1 ||
        v['id'] is! String ||
        !_id.hasMatch(v['id']) ||
        v['rendezvous'] is! String ||
        !_token.hasMatch(v['rendezvous']) ||
        v['verifier'] is! String ||
        !_nonce.hasMatch(v['verifier']) ||
        v['nonce'] is! String ||
        !_nonce.hasMatch(v['nonce']) ||
        v['expiresAt'] is! int ||
        (v['number'] != null &&
            (v['number'] is! String ||
                !RegExp(r'^\d{6}$').hasMatch(v['number']))) ||
        v['public'] is! String) {
      throw const NativeAuthException('phone_pending_unreadable');
    }
    return v;
  }

  NativePhoneRequest _shown(Map<String, dynamic> p) =>
      NativePhoneRequest(p['id'], p['rendezvous'], p['number'], p['expiresAt']);
  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> b,
  ) async {
    final r = await post('/auth/phone-signin/$path', b);
    if (r.status != 200 || r.body == null) {
      throw const NativeAuthException('phone_request_refused');
    }
    return r.body!;
  }

  Future<Map<String, dynamic>> _signed(
    Map<String, dynamic> p,
    String purpose,
  ) async {
    final point = await custody.pendingPublicKey();
    if (base64UrlNoPad(point) != p['public']) {
      throw const NativeAuthException('phone_key_changed');
    }
    final at = now(),
        bytes = Uint8List.fromList(
          utf8.encode(
            jsonEncode(['otpanda-phone-signin-v1', purpose, p['id'], at]),
          ),
        );
    return {
      'request_id': p['id'],
      'at': at,
      'signature': base64UrlNoPad(
        ecdsaDerToRaw(await key.signDer(bytes, pending: true)),
      ),
    };
  }

  /// Explicit restart discards only this request's record. It never deletes or
  /// promotes any pending key, which another sign-in may now own.
  Future<void> restart() => _run(() async {
    await custody.clear();
  });
  Future<NativePhoneRequest> start() => _run(() async {
    final old = await _read();
    if (old != null) {
      if (old['expiresAt'] <= now()) {
        throw const NativeAuthException('phone_expired');
      }
      return _shown(old);
    }
    final point = await key.beginNewKey();
    if (point.length != 65 || point.first != 4) {
      throw const NativeAuthException('protocol');
    }
    final pkce = PkcePair.generate(), nonce = generateState();
    final b = await _post('begin', {
      'request_key_jwk': {
        'kty': 'EC',
        'crv': 'P-256',
        'x': base64UrlNoPad(point.sublist(1, 33)),
        'y': base64UrlNoPad(point.sublist(33)),
      },
      'challenge': pkce.challenge,
    });
    if (b['requestId'] is! String ||
        !_id.hasMatch(b['requestId']) ||
        b['rendezvous'] is! String ||
        !_token.hasMatch(b['rendezvous']) ||
        b['expiresAt'] is! int ||
        b['expiresAt'] <= now() ||
        b['expiresAt'] > now() + 600000) {
      throw const NativeAuthException('protocol');
    }
    final p = <String, dynamic>{
      'v': 1,
      'id': b['requestId'],
      'rendezvous': b['rendezvous'],
      'number': null,
      'expiresAt': b['expiresAt'],
      'verifier': pkce.verifier,
      'nonce': nonce,
      'public': base64UrlNoPad(point),
    };
    await custody.write(jsonEncode(p));
    return _shown(p);
  });
  Future<NativePhoneRequest> answer() => _run(() async {
    final p = await _read();
    if (p == null) throw const NativeAuthException('phone_expired');
    final b = await _post('answer', await _signed(p, 'answer'));
    if (b['number'] is! String ||
        !RegExp(r'^\d{6}$').hasMatch(b['number']) ||
        b['expiresAt'] != p['expiresAt']) {
      throw const NativeAuthException('protocol');
    }
    p['number'] = b['number'];
    await custody.write(jsonEncode(p));
    return _shown(p);
  });
  Future<String> status() => _run(() async {
    final p = await _read();
    if (p == null) return 'none';
    if (p['expiresAt'] <= now()) return 'expired';
    final b = await _post('status', await _signed(p, 'status'));
    if (!['pending', 'approved', 'denied', 'expired'].contains(b['status']) ||
        b['expiresAt'] != p['expiresAt']) {
      throw const NativeAuthException('protocol');
    }
    return b['status'];
  });
  Future<NativeSession> claim() => _run(() async {
    final p = await _read();
    if (p == null || p['expiresAt'] <= now()) {
      throw const NativeAuthException('phone_expired');
    }
    final b = await _post('claim', {
      ...await _signed(p, 'claim'),
      'verifier': p['verifier'],
      'claim_nonce': p['nonce'],
      'kind': 'android',
    });
    if (!['claimed', 'existing'].contains(b['outcome']) ||
        b['kind'] != 'android' ||
        b['deviceId'] is! String ||
        !_id.hasMatch(b['deviceId']) ||
        b['access'] is! String ||
        !_token.hasMatch(b['access']) ||
        b['accessExpiresAt'] is! int ||
        b['accessExpiresAt'] <= now() ||
        b['accessExpiresAt'] > now() + 900000) {
      throw const NativeAuthException('protocol');
    }
    // Same ordering as NativeAuth: ID first, pending key promotion second.
    // Record cleanup last. A crash leaves material for native renew recovery.
    if (adopt != null) {
      await adopt!(b['deviceId'], await custody.pendingPublicKey());
    } else {
      await deviceStore.writeDeviceId(b['deviceId']);
      await key.commitNewKey();
      await custody.clear();
    }
    return NativeSession(b['deviceId'], b['access'], b['accessExpiresAt']);
  });
}

/// A phone request never shares the pending key slots of Google, browser or
/// passkey sign-in. Only the expected phone public key can be adopted.
class AndroidPhoneRequestKey implements NativeKeystore {
  const AndroidPhoneRequestKey([
    this.channel = const MethodChannel('app.otpanda/native'),
  ]);
  final MethodChannel channel;
  @override
  Future<Uint8List> beginNewKey() async =>
      (await channel.invokeMethod<Uint8List>('phoneRequestBegin'))!;
  @override
  Future<Uint8List> signDer(Uint8List message, {bool pending = false}) async {
    if (!pending) throw const NativeAuthException('phone_key_purpose');
    return (await channel.invokeMethod<Uint8List>('phoneRequestSign', {
      'message': message,
    }))!;
  }

  Future<void> adopt(String id, Uint8List publicKey) => channel
      .invokeMethod<void>('phoneRequestAdopt', {'id': id, 'public': publicKey});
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
