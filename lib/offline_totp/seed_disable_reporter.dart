import 'dart:async';
import 'dart:convert';

import '../session_contract.dart';
import 'seed_sync_channel.dart';

/// Drains only proofs already persisted by native during a local Settings OFF.
/// A lost reply or mismatched receipt retains the proof for the next reconnect.
final class SeedDisableReporter {
  SeedDisableReporter({
    required this.list,
    required this.acknowledge,
    required this.post,
    this.onAcknowledged,
  });
  final Future<List<SeedDisableNotice>> Function(String owner) list;
  final Future<void> Function(String owner, SeedDisableNotice notice)
  acknowledge;
  final Future<SessionResponse> Function(
    SeedDisableNotice notice,
    bool Function() current,
  )
  post;

  /// A readback hint, only after both the exact receipt and native ack.
  /// Never report pending/lost/mismatched receipts as applied.
  final void Function(String owner)? onAcknowledged;
  final _running = <String, Future<void>>{};
  final _manual = <String>{};
  final _deferred = <String, bool Function()>{};

  /// The server pins the predecessor throughout enrollment. Do not dispatch
  /// an old OFF notice in the middle of that ceremony; wait for any existing
  /// attempt to settle, without requiring a receipt or a deployed endpoint.
  Future<T> duringExplicitEnrollment<T>(
    String owner,
    Future<T> Function() enroll,
  ) async {
    if (!_manual.add(owner)) {
      throw StateError('Offline enrollment already active');
    }
    try {
      await _running[owner];
      return await enroll();
    } finally {
      _manual.remove(owner);
      final current = _deferred.remove(owner);
      if (current != null) unawaited(drain(owner, current));
    }
  }

  Future<void> drain(String owner, bool Function() current) {
    if (!current()) return Future.value();
    if (_manual.contains(owner)) {
      _deferred[owner] = current;
      return Future.value();
    }
    return _running.putIfAbsent(
      owner,
      () =>
          Future<void>.microtask(() => _drain(owner, current)).whenComplete(() {
            _running.remove(owner);
          }),
    );
  }

  Future<void> _drain(String owner, bool Function() current) async {
    if (!current()) return;
    try {
      final notices = await list(owner);
      for (final notice in notices) {
        if (!current()) return;
        final reply = await post(notice, current);
        if (!current() ||
            reply.status != 200 ||
            utf8.encode(reply.body).length > 1024) {
          return;
        }
        final body = jsonDecode(reply.body);
        if (body is! Map ||
            body.length != 4 ||
            body['state'] != 'retired' ||
            body['keyId'] != notice.keyId ||
            body['installId'] != notice.installId ||
            body['generation'] is! int ||
            body['generation'] != notice.generation) {
          return;
        }
        await acknowledge(owner, notice);
        if (current()) onAcknowledged?.call(owner);
      }
    } catch (_) {
      // Native keeps the old proof. No guessed ack, no polling or new signature.
    }
  }
}
