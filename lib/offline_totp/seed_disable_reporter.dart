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
  });
  final Future<List<SeedDisableNotice>> Function(String owner) list;
  final Future<void> Function(String owner, SeedDisableNotice notice)
  acknowledge;
  final Future<SessionResponse> Function(
    SeedDisableNotice notice,
    bool Function() current,
  )
  post;
  final _running = <String>{};

  Future<void> drain(String owner, bool Function() current) async {
    if (!current() || !_running.add(owner)) return;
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
      }
    } catch (_) {
      // Native keeps the old proof. No guessed ack, no polling or new signature.
    } finally {
      _running.remove(owner);
    }
  }
}
