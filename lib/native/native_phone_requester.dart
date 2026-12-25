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
    this.platform,
    int Function()? now,
    int Function()? monotonic,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch),
       _mono = monotonic ?? _defaultMono;
  static final Stopwatch _watch = Stopwatch()..start();
  static int _defaultMono() => _watch.elapsedMilliseconds;
  final int Function() _mono;
  final String clientKind;
  final JsonPost post;
  final NativeKeystore key;
  final PhoneRequestCustody custody;
  final NativeSecureStore deviceStore;
  final Future<void> Function(String deviceId, Uint8List publicKey)? adopt;

  /// The platform report sent with the claim. Null sends none (a client that
  /// cannot vouch for one). A report that fails to build is left out: it must
  /// never break a sign-in.
  final Future<Map<String, Object?>> Function()? platform;
  final int Function() now;
  Future<void> _tail = Future<void>.value();

  // Server-time estimate. The phone wall clock is never compared with a server
  // instant. A server instant is anchored once to a monotonic reading and then
  // advanced by the monotonic clock. Memory only: nothing here is persisted, so
  // the custody record keeps its exact key set and wire expiresAt. Two
  // estimates exist on purpose. Signing uses the receipt anchor (never later
  // than the server, because the server rejects a signed `at` in its future).
  // Expiry uses the send anchor (never earlier than the server, so the UI
  // never outlives the server record).
  int? _srv, _srvSent, _srvRecv, _srvWall;
  static const _resyncAfterMs = 60000, _driftToleranceMs = 5000;
  // True only when /time does not exist (older API): wall-clock behaviour.
  bool _legacyApi = false;
  int? _syncFailedAt;

  /// The anchor is trustworthy while the monotonic and wall clocks agree. A
  /// sleep (monotonic pauses) or a wall-clock change breaks that, and then the
  /// anchor is NOT used to guess a server time.
  bool get _anchorUsable {
    if (_srv == null) return false;
    final mono = _mono() - _srvRecv!, wall = now() - _srvWall!;
    return mono >= 0 && (wall - mono).abs() <= _driftToleranceMs;
  }

  bool get _anchorFresh =>
      _anchorUsable && _mono() - _srvRecv! < _resyncAfterMs;

  void _anchor(int server, int sent, int recv) {
    _srv = server;
    _srvSent = sent;
    _srvRecv = recv;
    _srvWall = now();
  }

  bool _validInstant(Object? v) => v is int && v >= 0 && v <= 9007199254740991;
  Future<void> _ensureSync() async {
    if (_legacyApi || _anchorFresh) return;
    // Failed syncs (outage, 429) are not retried for 15 s. A stale but
    // consistent anchor keeps working meanwhile; an inconsistent one (sleep or
    // clock change) is unusable until a sync succeeds.
    if (_syncFailedAt != null && _mono() - _syncFailedAt! < 15000) return;
    final sent = _mono();
    try {
      final r = await post('/auth/phone-signin/time', <String, dynamic>{});
      if (r.status == 200 && _validInstant(r.body?['serverNow'])) {
        _anchor(r.body!['serverNow'], sent, _mono());
        _syncFailedAt = null;
        return;
      }
      if (r.status == 404) {
        _legacyApi = true; // route absent: older API, legacy checks
        return;
      }
    } catch (_) {}
    _syncFailedAt = _mono();
  }

  /// Server-time estimate for a signed `at`. Never guesses: with no usable
  /// anchor (and not a legacy API) the call fails closed, transiently.
  int _signAt() {
    if (_legacyApi) return now();
    if (!_anchorUsable) {
      throw const NativeAuthException('phone_clock_unavailable');
    }
    return _srv! + (_mono() - _srvRecv!);
  }

  int _expiryNow() => _legacyApi
      ? now()
      : _srv! + (_mono() - _srvSent!); // callers check _expiryKnown first
  bool get _expiryKnown => _legacyApi || _anchorUsable;

  /// null = unknown (no usable server-time evidence). Unknown never clears
  /// custody and never throws expired; the signed server call decides.
  Future<bool?> _expired(int expiresAt) async {
    await _ensureSync();
    if (!_expiryKnown) return null;
    return expiresAt <= _expiryNow();
  }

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
    if (r.status == 426) {
      throw const NativeAuthException('phone_update_required');
    }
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
    await _ensureSync();
    final at = _signAt(),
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
  Future<bool> _isLegacyRecord(Map<String, dynamic> p) async {
    try {
      final b = await _post('status', await _signed(p, 'status'));
      return b['instant'] == false;
    } catch (_) {
      return false;
    }
  }

  Future<NativePhoneRequest> start() => _run(() async {
    final old = await _read();
    if (old != null) {
      if (base64UrlNoPad(await custody.pendingPublicKey()) != old['public']) {
        throw const NativeAuthException('phone_key_changed');
      }
      if (await _expired(old['expiresAt']) == true) {
        throw const NativeAuthException('phone_expired');
      }
      // A record persisted by an older app is a legacy number request: a new approver refuses it, so
      // showing its QR would be unusable and the 'update the other app' hint would be wrong. Only this
      // record is discarded, and only on an explicit signed answer that it is not an instant request.
      // Any failure or unknown answer keeps the record untouched.
      if (await _isLegacyRecord(old)) {
        await custody.clear();
      } else {
        return _shown(old);
      }
    }
    final point = await key.beginNewKey();
    if (point.length != 65 || point.first != 4) {
      throw const NativeAuthException('protocol');
    }
    final pkce = PkcePair.generate(), nonce = generateState();
    final sent = _mono();
    final Map<String, dynamic> b;
    try {
      b = await _post('begin', {
        'request_key_jwk': {
          'kty': 'EC',
          'crv': 'P-256',
          'x': base64UrlNoPad(point.sublist(1, 33)),
          'y': base64UrlNoPad(point.sublist(33)),
        },
        'challenge': pkce.challenge,
        'instant': true,
      });
    } on NativeAuthException catch (e) {
      // An API without the instant contract rejects the begin body. Clients on a legacy API (no /time route)
      // get a typed answer so the UI can ask for a server update instead of a generic failure.
      if (e.kind == 'phone_request_refused') {
        await _ensureSync();
        if (_legacyApi) {
          throw const NativeAuthException('phone_server_update_required');
        }
      }
      rethrow;
    }
    final recv = _mono();
    if (b['requestId'] is! String ||
        !_id.hasMatch(b['requestId']) ||
        b['rendezvous'] is! String ||
        !_token.hasMatch(b['rendezvous']) ||
        !_validInstant(b['expiresAt'])) {
      throw const NativeAuthException('protocol');
    }
    if (b.containsKey('serverNow')) {
      // Lifetime is judged against the server's own clock only.
      if (!_validInstant(b['serverNow'])) {
        throw const NativeAuthException('protocol');
      }
      final life = b['expiresAt'] - b['serverNow'];
      if (life <= 0 || life > 600000) {
        throw const NativeAuthException('protocol');
      }
      _anchor(b['serverNow'], sent, recv);
    } else if (b['expiresAt'] <= now() || b['expiresAt'] > now() + 600000) {
      throw const NativeAuthException('protocol'); // API without serverNow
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
  Future<String> status() => _run(() async {
    final p = await _read();
    if (p == null) return 'none';
    if (await _expired(p['expiresAt']) == true) {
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
        // Instant QR sign-in: nothing but status to wait for, no number.
        if (!stopped) changed(state, null);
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
            (_expiryKnown && ticket['expiresAt'] <= _expiryNow())) {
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
    if (p == null || await _expired(p['expiresAt']) == true) {
      throw const NativeAuthException('phone_expired');
    }
    final signed = await _signed(p, 'claim');
    Map<String, Object?>? report;
    try {
      report = await platform?.call();
    } catch (_) {
      report = null;
    }
    final sent = _mono();
    final b = await _post('claim', {
      ...signed,
      'verifier': p['verifier'],
      'claim_nonce': p['nonce'],
      'kind': clientKind,
      // A local metadata lookup failure must not omit the report or invent an
      // OS. Android's client kind establishes its OS; desktop's does not.
      'platform':
          report ??
          {
            'browser': null,
            'os': clientKind == 'android' ? 'android' : null,
            'name': null,
          },
    });
    final recv = _mono();
    if (b['serverNow'] != null && _validInstant(b['serverNow'])) {
      _anchor(b['serverNow'], sent, recv);
    }
    // accessExpiresAt is a server instant. Convert it to a duration on the
    // server clock, then to a local deadline for NativeSession consumers.
    final int accessLife = _validInstant(b['accessExpiresAt']) && _expiryKnown
        ? (b['accessExpiresAt'] as int) - _expiryNow()
        : 0;
    final localAccessExpiry = now() + accessLife;
    if (!['claimed', 'existing'].contains(b['outcome']) ||
        b['kind'] != clientKind ||
        b['deviceId'] is! String ||
        !_id.hasMatch(b['deviceId']) ||
        b['access'] is! String ||
        !_token.hasMatch(b['access']) ||
        accessLife <= 0 ||
        accessLife > 900000) {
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
    return NativeSession(b['deviceId'], b['access'], localAccessExpiry);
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
