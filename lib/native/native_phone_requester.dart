import 'dart:async';
import 'dart:convert';

import 'native_realtime.dart';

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
    this.clientKind = 'android',
    this.adopt,
    int Function()? now,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch);
  final String clientKind;
  final JsonPost post;
  final NativeKeystore key;
  final PhoneRequestCustody custody;
  final NativeSecureStore deviceStore;
  final Future<void> Function(String deviceId, Uint8List publicKey)? adopt;
  final int Function() now;
  Future<void> _tail = Future<void>.value();
  static final _id = RegExp(r'^[A-Za-z0-9_-]{12}$'),
      _token = RegExp(r'^otpda_[A-Za-z0-9_-]{55}$'),
      _nonce = RegExp(r'^[A-Za-z0-9_-]{43}$');
  Future<T> _run<T>(Future<T> Function() fn) {
    final result = _tail.then((_) => fn());
    _tail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return result;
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
      if (base64UrlNoPad(await custody.pendingPublicKey()) != old['public']) {
        throw const NativeAuthException('phone_key_changed');
      }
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
    if (p['expiresAt'] <= now()) {
      await custody.clear();
      return 'expired';
    }
    final b = await _post('status', await _signed(p, 'status'));
    if (!['pending', 'approved', 'denied', 'expired'].contains(b['status']) ||
        b['expiresAt'] != p['expiresAt']) {
      throw const NativeAuthException('protocol');
    }
    if (b['status'] == 'denied' || b['status'] == 'expired') {
      await custody.clear();
    }
    return b['status'];
  });

  /// Foreground-only request-key watch. Rechecks signed status before ticket
  /// mint and after every close/error, so a disconnected decision is final.
  void Function() watch({
    required RealtimeConnector connect,
    required void Function(String, NativePhoneRequest?) changed,
  }) {
    var stopped = false, terminal = false, failures = 0;
    Timer? timer;
    RealtimeSocket? socket;
    StreamSubscription<String>? subscription;
    Future<void>? checking;
    Future<String> check() async {
      if (stopped || terminal) return 'stopped';
      final state = await status();
      if (stopped) return 'stopped';
      if (state != 'pending') {
        terminal = true;
        timer?.cancel();
        socket?.close();
        changed(state == 'none' ? 'expired' : state, null);
      } else {
        NativePhoneRequest? value;
        try {
          value = await answer();
        } catch (_) {}
        if (!stopped) changed(state, value);
      }
      return state;
    }

    late Future<void> Function() open;
    void retry() {
      if (stopped || terminal) return;
      timer?.cancel();
      timer = Timer(
        Duration(seconds: 1 << failures.clamp(0, 5)),
        () => unawaited(open()),
      );
      failures++;
    }

    Future<void> hint() async {
      if (checking != null) return checking;
      final work = () async {
        try {
          await check();
        } catch (_) {
          if (!stopped && !terminal) changed('unavailable', null);
        }
      }();
      checking = work;
      try {
        await work;
      } finally {
        if (identical(checking, work)) checking = null;
      }
    }

    open = () async {
      if (stopped || terminal) return;
      try {
        if (await check() != 'pending' || stopped) return;
        final ticket = await _run(() async {
          final p = await _read();
          if (p == null) throw const NativeAuthException('phone_expired');
          return _post('wait-ticket', await _signed(p, 'ticket'));
        });
        if (ticket['ticket'] is! String ||
            !RegExp(r'^ps1\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{43}$')
                .hasMatch(ticket['ticket']) ||
            ticket['expiresAt'] is! int ||
            ticket['expiresAt'] <= now()) {
          throw const FormatException();
        }
        if (stopped || terminal) return;
        final ws = await connect(['otpanda.v1', ticket['ticket']]);
        if (stopped || terminal) {
          ws.close();
          return;
        }
        if (ws.protocol != 'otpanda.v1') {
          ws.close();
          throw const FormatException();
        }
        socket = ws;
        failures = 0;
        subscription = ws.messages.listen(
          (value) {
            if (value == '{"v":1,"t":"changed"}') unawaited(hint());
          },
          onDone: () async {
            try {
              if (await check() == 'pending') retry();
            } catch (_) {
              if (!stopped && !terminal) changed('unavailable', null);
              retry();
            }
          },
          onError: (_) {
            if (!stopped && !terminal) changed('unavailable', null);
          },
        );
        await hint();
      } catch (_) {
        try {
          if (await check() != 'pending') return;
        } catch (_) {
          if (!stopped && !terminal) changed('unavailable', null);
        }
        retry();
      }
    };
    unawaited(open());
    return () {
      stopped = true;
      timer?.cancel();
      unawaited(subscription?.cancel());
      socket?.close();
    };
  }

  Future<NativeSession> claim() => _run(() async {
    if (!const {'android', 'desktop'}.contains(clientKind)) {
      throw const NativeAuthException('protocol');
    }
    final p = await _read();
    if (p == null || p['expiresAt'] <= now()) {
      throw const NativeAuthException('phone_expired');
    }
    final b = await _post('claim', {
      ...await _signed(p, 'claim'),
      'verifier': p['verifier'],
      'claim_nonce': p['nonce'],
      'kind': clientKind,
    });
    if (!['claimed', 'existing'].contains(b['outcome']) ||
        b['kind'] != clientKind ||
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
      await adopt!(
        b['deviceId'],
        Uint8List.fromList(base64Url.decode(base64Url.normalize(p['public']))),
      );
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
