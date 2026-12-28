import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_sync_mount.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/pending_add_store.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
import 'package:otpanda_client/offline_totp/workspace_bootstrap.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';
import 'package:otpanda_client/session_contract.dart';

import '../offline_totp/fake_seed_custody.dart';

void main() {
  Future<(NativeOfflineWorkspaceRuntime, NativeWorkspaceSyncMount)> openMount({
    required WorkspaceMetadataRequest request,
    bool withPendingAdd = false,
    bool Function()? unlocked,
    List<Duration>? retryDelays,
    bool Function()? foreground,
    Future<WorkspaceMetadataReply> Function(String path)? bootstrap,
  }) async {
    final dir = Directory.systemTemp.createTempSync('entry-delete-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    final mount = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: request,
      upload: (path, body) async => (status: 200, body: null),
      retryDelays: retryDelays,
      bootstrap: bootstrap,
      captureForegroundAuthority: foreground == null ? null : () => foreground,
    )..onOrganizationRollback = (_) {};
    addTearDown(mount.dispose);
    addTearDown(runtime.dispose);
    await runtime.open(
      keys: FakeSecretStore(),
      custody: FakeSeedCustody(),
      namespace: 'workspace',
      path: '${dir.path}/db',
      owner: 'owner',
      install: 'A' * 43,
      epoch: 0,
      admittedFreshWorkspace: true,
      stillLocallyUnlocked: unlocked ?? () => true,
    );
    runtime.publishAuthenticated(
      NativeWorkspaceSnapshot(
        ownerId: 'owner',
        installId: 'A' * 43,
        epoch: 0,
        savedAtMs: 59000,
        entries: [
          ManagedEntry('own', 'Mail', 'me', true, true, null, null, null),
          if (withPendingAdd)
            ManagedEntry('local-fixturefixturefixture', 'Added offline', 'me', true, true),
        ],
        codes: [],
        sources: [],
        unassigned: [],
      ),
    );
    runtime.syncStore!.applyBootstrap(
      WorkspaceBootstrap.parse(
        jsonEncode({
          'revision': 'r1',
          'serverTime': 1,
          'complete': true,
          'tags': [],
          'entries': [
            {
              'entry': 'own',
              'role': 'owner',
              'incarnation': 'inc1',
              'winners': [],
            },
          ],
        }),
        viewerId: 'owner',
      ),
    );
    if (withPendingAdd) {
      runtime.pendingAdds!.addBatch([
        PendingAdd.fromAccount(
          OtpAccount(
            issuer: 'Fixture',
            accountName: 'Added offline',
            secret: Uint8List.fromList(List.filled(20, 5)),
          ),
          localId: 'local-fixturefixturefixture',
          batchNonce: 'v2:BBBBBBBBBBBBBBBBBBBBBB',
          admissionId: 'AAAAAAAAAAAAAAAAAAAAAA',
          createdAtMs: 10,
        ),
      ]);
    }
    return (runtime, mount);
  }

  Future<void> settle() async {
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  // #473: a deletion made while the server is unreachable hides the entry at
  // once, is recorded against the incarnation it was queued for, and is
  // confirmed on reconnect without a second look at the entry.
  test('an offline delete hides the entry and drains on reconnect', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var confirmed = 0;
    mount.deleteRemote = (entryId) async {
      confirmed++;
      expect(entryId, 'own');
      return (status: 200, ok: true);
    };
    expect(mount.queueDelete('own'), isTrue);
    expect(runtime.snapshot!.entries, isEmpty);
    final queued = runtime.entryDeletes!.pending();
    expect(queued, hasLength(1));
    expect(queued.single.entryId, 'own');
    expect(queued.single.incarnation, 'inc1');
    await settle();
    mount.connectionRestored();
    await settle();
    expect(confirmed, 1);
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  test('a 404 also confirms, because the owner delete is not idempotent', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.deleteRemote = (_) async => (status: 404, ok: false);
    expect(mount.queueDelete('own'), isTrue);
    await settle();
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  // app#722 review: a single 400 can be an edge that truncated the body, so one
  // refusal never throws the intent away. The record counts the run, and only a
  // full run drops it.
  test('a refused delete is dropped only after three refusals in a row', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      retryDelays: const [Duration(milliseconds: 5)],
    );
    final dropped = <String>[];
    mount.onDeleteDropped = dropped.add;
    var attempts = 0;
    mount.deleteRemote = (_) async {
      attempts++;
      return (status: 400, ok: false);
    };
    expect(mount.queueDelete('own'), isTrue);
    for (var i = 0; i < 400 && dropped.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (dropped.isEmpty) {
        expect(runtime.entryDeletes!.pending(), hasLength(1),
            reason: 'the intent survives until the run is complete');
        expect(runtime.entryDeletes!.pending().single.refusals, lessThan(3));
      }
    }
    expect(dropped, ['own'], reason: 'the owner is told');
    expect(attempts, 3, reason: 'the run is what drops it, not one reply');
    expect(runtime.entryDeletes!.pending(), isEmpty);
    final after = attempts;
    await settle();
    expect(attempts, after, reason: 'a dropped delete is not retried');
  });

  // The run has to be consecutive: a transient reply in between means the
  // server has not refused the request three times in a row.
  test('a transient reply breaks the refusal run', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      retryDelays: const [Duration(milliseconds: 5)],
    );
    final dropped = <String>[];
    mount.onDeleteDropped = dropped.add;
    var attempts = 0;
    mount.deleteRemote = (_) async {
      attempts++;
      return attempts == 3
          ? (status: 503, ok: false)
          : (status: 400, ok: false);
    };
    expect(mount.queueDelete('own'), isTrue);
    for (var i = 0; i < 600 && dropped.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(dropped, ['own']);
    expect(attempts, 6, reason: 'two refusals, one transient reply, then three');
  });

  test('a retryable failure keeps the record for the next pass', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var reply = (status: 429, ok: false);
    mount.deleteRemote = (_) async => reply;
    expect(mount.queueDelete('own'), isTrue);
    await settle();
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending(), hasLength(1));

    reply = (status: 200, ok: true);
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  // app#721: the api answers 401 session_inactive when the token outlived its
  // device session, instead of the 404 that means "no such entry". A 401 must
  // never be read as a confirmation, or a queued delete is dropped while the
  // entry is still live on the server.
  test('an inactive session keeps the queued delete and the queued restore', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    final dropped = <String>[];
    mount.onDeleteDropped = dropped.add;
    mount.deleteRemote = (_) async => (status: 401, ok: false);
    expect(mount.queueDelete('own'), isTrue);
    await settle();
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending(), hasLength(1), reason: 'not confirmed, so it retries');
    expect(dropped, isEmpty);
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('own')));

    // The owner asks for it back while the session is still inactive.
    mount.restoreRemote = (_) async => (status: 401, ok: false);
    expect(mount.restoreQueuedDelete('own'), isTrue);
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending().single.restoreRequested, isTrue);
  });

  // A recreated key must never be deleted by an intent queued for the old one.
  test('a changed incarnation drops the record and brings the entry back', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    expect(mount.queueDelete('own'), isTrue);
    expect(runtime.snapshot!.entries, isEmpty);
    runtime.syncStore!.applyBootstrap(
      WorkspaceBootstrap.parse(
        jsonEncode({
          'revision': 'r2',
          'serverTime': 2,
          'complete': true,
          'tags': [],
          'entries': [
            {
              'entry': 'own',
              'role': 'owner',
              'incarnation': 'inc2',
              'winners': [],
            },
          ],
        }),
        viewerId: 'owner',
      ),
    );
    var sent = 0;
    mount.deleteRemote = (_) async {
      sent++;
      return (status: 200, ok: true);
    };
    mount.connectionRestored();
    await settle();
    expect(sent, 0, reason: 'a stale intent never reaches the server');
    expect(runtime.entryDeletes!.pending(), isEmpty);
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('own'));
  });

  // A refusal is a lost offline change, not a silent deletion.
  test('a refused delete warns and the entry returns', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      retryDelays: const [Duration(milliseconds: 5)],
    );
    final dropped = <String>[];
    mount.onDeleteDropped = dropped.add;
    mount.deleteRemote = (_) async => (status: 400, ok: false);
    expect(mount.queueDelete('own'), isTrue);
    expect(runtime.snapshot!.entries, isEmpty);
    for (var i = 0; i < 400 && dropped.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(dropped, ['own']);
    expect(runtime.entryDeletes!.pending(), isEmpty);
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('own'));
  });

  // A 200 without the confirmation body is not a confirmed deletion.
  test('a 200 without ok:true keeps the record', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.deleteRemote = (_) async => (status: 200, ok: false);
    expect(mount.queueDelete('own'), isTrue);
    await settle();
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending(), hasLength(1));
  });

  // An entry added offline never reached the server, so deleting it drops the
  // pending add instead of queueing a delete for an id the server never had.
  test('deleting an entry added offline drops the pending add', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      withPendingAdd: true,
    );
    expect(runtime.pendingAddIds, contains('local-fixturefixturefixture'));
    var sent = 0;
    mount.deleteRemote = (_) async {
      sent++;
      return (status: 200, ok: true);
    };
    expect(mount.queueDelete('local-fixturefixturefixture'), isTrue);
    expect(runtime.pendingAddIds, isNot(contains('local-fixturefixturefixture')));
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('local-fixturefixturefixture')));
    expect(runtime.entryDeletes!.pending(), isEmpty);
    mount.connectionRestored();
    await settle();
    expect(sent, 0, reason: 'nothing to delete on the server');
  });

  // #715 / #718 review: restoring a queued delete is a local, durable act. The
  // record is kept until the drain resolves it, so a crash between the restore
  // and the sync cannot lose the entry or leave a delete in flight.
  test('restoring a queued delete brings the entry back and keeps the record', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.deleteRemote = (_) async => (status: 200, ok: true);
    expect(mount.queueDelete('own'), isTrue);
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('own')));
    expect(mount.restoreQueuedDelete('own'), isTrue);
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('own'));
    final record = runtime.entryDeletes!.pending().single;
    expect(record.restoreRequested, isTrue);
    // A second restore is the same request, not a failure.
    expect(mount.restoreQueuedDelete('own'), isTrue);
    expect(runtime.entryDeletes!.pending().single.restoreRequested, isTrue);
  });

  test('a restore of a delete that never reached the server is dropped without sending', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var deletes = 0, restores = 0;
    mount.deleteRemote = (_) async {
      deletes++;
      return (status: 200, ok: true);
    };
    // The server says the entry is live (restored:false) - nothing was deleted.
    mount.restoreRemote = (_) async {
      restores++;
      return (status: 200, ok: true);
    };
    expect(mount.queueDelete('own'), isTrue);
    expect(mount.restoreQueuedDelete('own'), isTrue);
    mount.connectionRestored();
    await settle();
    expect(deletes, 0, reason: 'the queued delete was cancelled before it was sent');
    expect(restores, 1);
    expect(runtime.entryDeletes!.pending(), isEmpty);
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('own'));
  });

  test('a restore whose undo fails is retried on the next pass, not stranded', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var restores = 0;
    mount.deleteRemote = (_) async => (status: 200, ok: true);
    mount.restoreRemote = (_) async {
      restores++;
      // Unreachable the first time, confirmed the second.
      return restores == 1 ? (status: 0, ok: false) : (status: 200, ok: true);
    };
    expect(mount.queueDelete('own'), isTrue);
    expect(mount.restoreQueuedDelete('own'), isTrue);
    mount.connectionRestored();
    await settle();
    expect(restores, 1);
    expect(runtime.entryDeletes!.pending(), hasLength(1), reason: 'the undo has not been confirmed yet');
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('own'));
    mount.connectionRestored();
    await settle();
    expect(restores, 2);
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  test('an undo the server cannot find anything for still clears the record', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.deleteRemote = (_) async => (status: 200, ok: true);
    mount.restoreRemote = (_) async => (status: 404, ok: false);
    expect(mount.queueDelete('own'), isTrue);
    expect(mount.restoreQueuedDelete('own'), isTrue);
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending(), isEmpty);
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('own'));
  });

  test('deleting again after a restore stays deleted', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var deletes = 0, restores = 0;
    mount.deleteRemote = (_) async {
      deletes++;
      return (status: 200, ok: true);
    };
    mount.restoreRemote = (_) async {
      restores++;
      return (status: 200, ok: true);
    };
    expect(mount.queueDelete('own'), isTrue);
    expect(mount.restoreQueuedDelete('own'), isTrue);
    // The owner changes their mind back before anything was sent.
    expect(mount.queueDelete('own'), isTrue);
    expect(runtime.entryDeletes!.pending().single.restoreRequested, isFalse);
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('own')));
    mount.connectionRestored();
    await settle();
    expect(deletes, 1, reason: 'the delete stands and is sent');
    expect(restores, 0, reason: 'the restore was cancelled, so nothing is undone');
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  test('a delete confirmed while a restore lands is undone on the server', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var restores = 0;
    mount.deleteRemote = (_) async {
      // The owner restores while this delete is in flight.
      mount.restoreQueuedDelete('own');
      return (status: 200, ok: true);
    };
    mount.restoreRemote = (_) async {
      restores++;
      return (status: 200, ok: true);
    };
    expect(mount.queueDelete('own'), isTrue);
    mount.connectionRestored();
    await settle();
    expect(restores, 1, reason: 'the confirmed delete is undone');
    expect(runtime.entryDeletes!.pending(), isEmpty);
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('own'));
  });

  // #718 review: the undo is a network call, so the owner can delete the entry
  // again while it is in flight. That new delete must survive the undo and be
  // sent, instead of being dropped by the record clearing underneath it.
  test('a delete made while the undo is in flight is not dropped', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var deletes = 0, restores = 0;
    mount.deleteRemote = (_) async {
      deletes++;
      return (status: 200, ok: true);
    };
    mount.restoreRemote = (_) async {
      restores++;
      if (restores == 1) {
        // The owner changes their mind back while the undo is in flight.
        expect(mount.queueDelete('own'), isTrue);
      }
      return (status: 200, ok: true);
    };
    expect(mount.queueDelete('own'), isTrue);
    expect(mount.restoreQueuedDelete('own'), isTrue);
    mount.connectionRestored();
    await settle();
    expect(restores, 1);
    expect(runtime.entryDeletes!.pending(), hasLength(1),
        reason: 'the delete made during the undo must survive');
    expect(runtime.entryDeletes!.pending().single.restoreRequested, isFalse);
    mount.connectionRestored();
    await settle();
    expect(deletes, 1, reason: 'it is sent on the next pass');
    expect(runtime.entryDeletes!.pending(), isEmpty);
    // Once the delete is confirmed the record is gone, so nothing hides the
    // entry in the stored snapshot any more. It leaves the list when the next
    // authenticated read replaces the snapshot, which is the server's answer -
    // asserting it here would be asserting a local rule the app does not have.
  });

  // #715: a delete queued offline has to survive the app being closed and drain
  // on the next admission, not only on a reconnect in the same session.
  test('a queued delete survives a restart and drains on the next admission', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    expect(mount.queueDelete('own'), isTrue);
    expect(runtime.entryDeletes!.pending(), hasLength(1));
    mount.dispose();

    // A fresh mount over the same workspace, which is what an app start builds.
    final reopened = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      upload: (path, body) async => (status: 200, body: null),
    )..onOrganizationRollback = (_) {};
    addTearDown(reopened.dispose);
    var sent = 0;
    reopened.deleteRemote = (_) async {
      sent++;
      return (status: 200, ok: true);
    };
    reopened.connectionRestored();
    await settle();
    expect(sent, 1, reason: 'the queued delete drains after a restart');
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  // #715: the admission can run before the offline queue is ready (the workspace
  // is still opening). That pass returns early, so a later trigger has to pick
  // the queued delete up - otherwise it sits there until the next reconnect.
  test('a queued delete is sent once the queue is ready, even if admission came first', () async {
    // Open unlocked: the workspace has to be publishable to queue the delete in
    // the first place. It goes unavailable afterwards, which is the state an
    // admission can meet before the offline queue is ready.
    var unlocked = true;
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      unlocked: () => unlocked,
    );
    // Queue with the queue available, then make it unavailable as a locked or
    // not-yet-ready workspace would be.
    expect(mount.queueDelete('own'), isTrue);
    unlocked = false;
    var sent = 0;
    mount.deleteRemote = (_) async {
      sent++;
      return (status: 200, ok: true);
    };
    mount.connectionRestored();
    await settle();
    expect(sent, 0, reason: 'nothing can be sent while the queue is not ready');

    unlocked = true;
    // The queue cannot even be read while the workspace is unavailable, so the
    // record is checked once it is back - it must still be there.
    expect(runtime.entryDeletes!.pending(), hasLength(1), reason: 'the record is not lost');
    mount.connectionRestored();
    await settle();
    expect(sent, 1, reason: 'the next admission after the queue is ready sends it');
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  // #719: a pass that cannot send anything must keep trying on its own. The
  // real case: a delete attempted while the session was paused got 503, kept its
  // record, and nothing ever asked again while the app stayed open.
  test('a delete the server cannot take is retried without another trigger', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      retryDelays: const [Duration(milliseconds: 5)],
    );
    var attempts = 0;
    mount.deleteRemote = (_) async {
      attempts++;
      return attempts < 3
          ? (status: 503, ok: false)
          : (status: 200, ok: true);
    };
    expect(mount.queueDelete('own'), isTrue);
    // Nothing calls connectionRestored() or nudge() from here: only the mount's
    // own retry can make this happen.
    for (var i = 0; i < 200; i++) {
      if (runtime.entryDeletes!.pending().isEmpty) break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(attempts, greaterThanOrEqualTo(3));
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  // #720 review: a pass in flight when the app goes away must not re-arm the
  // retry after the mount stopped, or the chain keeps running in the background.
  test('a pass that finishes after the app went away does not restart the retry', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      retryDelays: const [Duration(milliseconds: 5)],
    );
    var attempts = 0;
    final gate = Completer<void>();
    mount.deleteRemote = (_) async {
      attempts++;
      await gate.future;
      return (status: 503, ok: false);
    };
    expect(mount.queueDelete('own'), isTrue);
    for (var i = 0; i < 200 && attempts == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(attempts, 1, reason: 'the first pass is in flight');
    // The app goes away while that pass is still inside deleteRemote.
    mount.foregroundAway();
    gate.complete();
    final afterBackground = attempts;
    for (var i = 0; i < 60; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(attempts, afterBackground, reason: 'nothing is retried in the background');
  });

  // #720 review: the retry is foreground-only. It must not arm while the app is
  // away, and it must pick the work back up when the app returns.
  test('the retry waits while the app is not in the foreground', () async {
    var foreground = true;
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      retryDelays: const [Duration(milliseconds: 5)],
      foreground: () => foreground,
    );
    var attempts = 0;
    mount.deleteRemote = (_) async {
      attempts++;
      return (status: 503, ok: false);
    };
    expect(mount.queueDelete('own'), isTrue);
    for (var i = 0; i < 200 && attempts == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(attempts, greaterThanOrEqualTo(1));

    foreground = false;
    final whileAway = attempts;
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(attempts, whileAway, reason: 'no retry while the app is away');

    foreground = true;
    mount.connectionRestored();
    for (var i = 0; i < 200 && attempts == whileAway; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(attempts, greaterThan(whileAway), reason: 'back in the foreground it tries again');
  });

  // Dec 7 decision: a change the server will never accept is dropped and the
  // owner is told, instead of retrying it forever with no signal. A 403 is an
  // edge block, so it takes a run like a 400 (app#722 review).
  for (final status in [400, 403]) {
    test('a run of $status refusals drops the delete and warns', () async {
      final (runtime, mount) = await openMount(
        request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
        retryDelays: const [Duration(milliseconds: 5)],
      );
      final dropped = <String>[];
      mount.onDeleteDropped = dropped.add;
      var attempts = 0;
      mount.deleteRemote = (_) async {
        attempts++;
        return (status: status, ok: false);
      };
      expect(mount.queueDelete('own'), isTrue);
      for (var i = 0; i < 400 && dropped.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(dropped, ['own'], reason: 'the owner is told');
      expect(attempts, 3, reason: 'three in a row, not one');
      expect(runtime.entryDeletes!.pending(), isEmpty, reason: 'the record is gone');
      expect(runtime.snapshot!.entries.map((e) => e.id), contains('own'),
          reason: 'the entry comes back visibly');
      final afterDrop = attempts;
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(attempts, afterDrop, reason: 'a dropped delete is not retried');
    });
  }

  // app#722 review: 409 is what the route returns for a zero-change delete of a
  // still-live entry - the caller lost a race - so a retry is exactly what
  // resolves it. It is never a permanent refusal, and neither is 422, which the
  // route never produces.
  for (final status in [409, 422]) {
    test('a $status reply keeps the record and is retried', () async {
      final (runtime, mount) = await openMount(
        request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
        retryDelays: const [Duration(milliseconds: 5)],
      );
      final dropped = <String>[];
      mount.onDeleteDropped = dropped.add;
      var attempts = 0;
      mount.deleteRemote = (_) async {
        attempts++;
        return (status: status, ok: false);
      };
      expect(mount.queueDelete('own'), isTrue);
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(attempts, greaterThan(2), reason: 'it keeps trying');
      expect(dropped, isEmpty, reason: 'a lost race is not a permanent refusal');
      expect(runtime.entryDeletes!.pending(), hasLength(1));
      expect(runtime.entryDeletes!.pending().single.refusals, 0);
    });
  }

  // app#722 review: one policy for the restore path too, with its own warning.
  test('a restore refused three times in a row is dropped and the owner is told', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      retryDelays: const [Duration(milliseconds: 5)],
    );
    final dropped = <String>[];
    mount.onRestoreDropped = dropped.add;
    var attempts = 0;
    mount.deleteRemote = (_) async => (status: 200, ok: true);
    mount.restoreRemote = (_) async {
      attempts++;
      return (status: 400, ok: false);
    };
    expect(mount.queueDelete('own'), isTrue);
    expect(mount.restoreQueuedDelete('own'), isTrue);
    for (var i = 0; i < 400 && dropped.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(dropped, ['own'], reason: 'the owner hears the restore did not land');
    expect(attempts, 3, reason: 'the same run as a delete');
    expect(runtime.entryDeletes!.pending(), isEmpty);
  });

  test('a restore refused with a 409 keeps retrying instead of dropping', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      retryDelays: const [Duration(milliseconds: 5)],
    );
    final dropped = <String>[];
    mount.onRestoreDropped = dropped.add;
    var attempts = 0;
    mount.deleteRemote = (_) async => (status: 200, ok: true);
    mount.restoreRemote = (_) async {
      attempts++;
      return (status: 409, ok: false);
    };
    expect(mount.queueDelete('own'), isTrue);
    expect(mount.restoreQueuedDelete('own'), isTrue);
    for (var i = 0; i < 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(attempts, greaterThan(2));
    expect(dropped, isEmpty);
    expect(runtime.entryDeletes!.pending().single.restoreRequested, isTrue);
  });

  // #723 review: the record being cleared is not enough. The stored snapshot
  // still lists the entry, and the rebuild that follows a confirmation can fail
  // on a flaky link, so the entry must leave the snapshot itself.
  test('a confirmed queued delete does not come back when the rebuild fails', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      bootstrap: (_) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.deleteRemote = (_) async => (status: 200, ok: true);
    expect(mount.queueDelete('own'), isTrue);
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('own')));
    await settle();
    mount.connectionRestored();
    await settle();
    expect(runtime.entryDeletes!.pending(), isEmpty);
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('own')),
        reason: 'the stored snapshot dropped it with the record');
  });

  // The same for a delete the app sent while online: the server took it, so it
  // is gone locally before the rebuild is even attempted.
  test('a confirmed online delete drops the entry before the rebuild', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      bootstrap: (_) async => const WorkspaceMetadataReply(503, '{}'),
    );
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('own'));
    await mount.confirmEntryDeleted('own');
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('own')),
        reason: 'a rebuild that cannot run must not bring it back');
  });

  // #724 review: a read that began before a local removal describes a moment
  // when the server still had the entry. Adopting it would flash the entry back
  // right after the delete was confirmed.
  test('a read that began before a confirmed delete does not bring the entry back', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    final gate = Completer<void>();
    mount.liveSnapshot = () async {
      await gate.future;
      return NativeWorkspaceSnapshot(
        ownerId: 'owner',
        installId: 'A' * 43,
        epoch: 0,
        savedAtMs: 60000,
        entries: [ManagedEntry('own', 'Mail', 'me', true, true, null, null, null)],
        codes: const [],
        sources: const [],
        unassigned: const [],
      );
    };
    final pending = mount.refreshFromServer();
    await Future<void>.delayed(Duration.zero);
    mount.forgetDeletedEntry('own');
    gate.complete();
    expect(await pending, isFalse, reason: 'the read predates the removal');
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('own')));
  });

  // #724 review: a rebuild that found nothing new must not rewrite the snapshot.
  test('a rebuild with nothing new leaves the held snapshot alone', () async {
    var reads = 0;
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.liveSnapshot = () async => NativeWorkspaceSnapshot(
      ownerId: 'owner',
      installId: 'A' * 43,
      epoch: 0,
      savedAtMs: 60000 + reads++,
      entries: [ManagedEntry('own', 'Mail', 'me', true, true, null, null, null)],
      codes: const [],
      sources: const [],
      unassigned: const [],
    );
    expect(await mount.refreshFromServer(), isTrue);
    final first = runtime.syncStore!.edits.database.read('snapshot', 'ui')!['savedAt'];
    expect(await mount.refreshFromServer(), isTrue);
    final second = runtime.syncStore!.edits.database.read('snapshot', 'ui')!['savedAt'];
    expect(second, first, reason: 'the same list was not written again');
  });

  // app#725: a read the Codes view already made is adopted here, so a hint costs
  // one read. One captured before a local removal is not adopted over it.
  test('a live read is adopted unless it predates a removal', () async {
    LiveWorkspaceRead read({int removals = 0}) => (
      ownerId: 'owner',
      installId: 'A' * 43,
      epoch: 0,
      savedAtMs: 60000,
      entries: [
        ManagedEntry('own', 'Mail', 'me', true, true, null, null, null),
        ManagedEntry('extra', 'Other', 'me', true, true, null, null, null),
      ],
      codes: const [],
      sources: const [],
      unassigned: const [],
      removals: removals,
    );
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.adoptLiveRead(read());
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('extra'));

    mount.forgetDeletedEntry('extra');
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('extra')));
    mount.adoptLiveRead(read(removals: 0));
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('extra')),
        reason: 'the read began before the removal');

    mount.adoptLiveRead(read(removals: mount.localRemovals));
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('extra'),
        reason: 'a read taken after it is adopted');
  });

  // app#729 review: the owner alone does not identify a workspace. The same
  // owner admitted again (a sign out and back in, or a rotated key) is a new
  // session, and a read taken before that must not land in it.
  test('a live read from another scope is ignored', () async {
    LiveWorkspaceRead read({String? ownerId, String? installId, int? epoch}) =>
        (
          ownerId: ownerId ?? 'owner',
          installId: installId ?? 'A' * 43,
          epoch: epoch ?? 0,
          savedAtMs: 60000,
          entries: [
            ManagedEntry('own', 'Mail', 'me', true, true, null, null, null),
            ManagedEntry('extra', 'Other', 'me', true, true, null, null, null),
          ],
          codes: const [],
          sources: const [],
          unassigned: const [],
          removals: 0,
        );
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.adoptLiveRead(read(ownerId: 'someone-else'));
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('extra')),
        reason: 'another owner');
    mount.adoptLiveRead(read(installId: 'B' * 43));
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('extra')),
        reason: 'the same owner admitted again on another install');
    mount.adoptLiveRead(read(epoch: 1));
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('extra')),
        reason: 'a later admission of the same install');
    mount.adoptLiveRead(read());
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('extra'),
        reason: 'the current scope is adopted');
  });

  // #724 review: the unchanged check has to look at the row the store holds, not
  // the view - that view hides an entry with a queued delete, so a queued delete
  // would make every rebuild look like a change.
  test('a queued delete does not make an unchanged rebuild rewrite the snapshot', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.deleteRemote = (_) async => (status: 503, ok: false);
    mount.liveSnapshot = () async => NativeWorkspaceSnapshot(
      ownerId: 'owner',
      installId: 'A' * 43,
      epoch: 0,
      savedAtMs: 60000,
      entries: [ManagedEntry('own', 'Mail', 'me', true, true, null, null, null)],
      codes: const [],
      sources: const [],
      unassigned: const [],
    );
    expect(mount.queueDelete('own'), isTrue);
    expect(await mount.refreshFromServer(), isTrue);
    final first = runtime.syncStore!.edits.database.read('snapshot', 'ui')!['savedAt'];
    expect(await mount.refreshFromServer(), isTrue);
    expect(runtime.syncStore!.edits.database.read('snapshot', 'ui')!['savedAt'], first,
        reason: 'the same list was not written again while a delete waits');
  });

  // #724 review: two live reads must not overlap, or an older answer lands last.
  test('overlapping live refreshes share one read', () async {
    var reads = 0;
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.liveSnapshot = () async {
      reads++;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      return NativeWorkspaceSnapshot(
        ownerId: 'owner',
        installId: 'A' * 43,
        epoch: 0,
        savedAtMs: 60000,
        entries: [ManagedEntry('own', 'Mail', 'me', true, true, null, null, null)],
        codes: const [],
        sources: const [],
        unassigned: const [],
      );
    };
    final results = await Future.wait([
      mount.refreshFromServer(),
      mount.refreshFromServer(),
    ]);
    expect(reads, 1, reason: 'the second caller shares the read in flight');
    expect(results, [true, true]);
  });

  // #723 review: two rebuilds must not read at once, or an older answer can
  // land after a newer one.
  test('refreshes read the server one at a time', () async {
    var reads = 0, inFlight = 0, peak = 0;
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      bootstrap: (_) async {
        reads++;
        inFlight++;
        if (inFlight > peak) peak = inFlight;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        inFlight--;
        return WorkspaceMetadataReply(
          200,
          jsonEncode({
            'revision': 'r1',
            'complete': true,
            'entries': [
              {
                'entry': 'own',
                'role': 'owner',
                'incarnation': 'inc1',
                'winners': <Object?>[],
              },
            ],
          }),
        );
      },
    );
    final results = await Future.wait([
      mount.refreshFromServer(),
      mount.refreshFromServer(),
    ]);
    expect(reads, 1, reason: 'the second caller shares the read in flight');
    expect(peak, 1, reason: 'never two at once');
    expect(results, [true, true]);
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('own'));
  });

  // #723: the snapshot is rebuilt from the live read, which is the only source
  // that carries entry fields and shared entries. A delete, a restore and a key
  // shared from another account all reach the list with no resume.
  test('a live rebuild adds, drops and restores entries in the list', () async {
    ManagedEntry entry(String id, {bool manage = true}) =>
        ManagedEntry(id, 'Label $id', 'me', manage, manage, null, null, null);
    var server = [entry('own')];
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    mount.liveSnapshot = () async => NativeWorkspaceSnapshot(
      ownerId: 'owner',
      installId: 'A' * 43,
      epoch: 0,
      savedAtMs: 59000,
      entries: server,
      codes: const [],
      sources: const [],
      unassigned: const [],
    );
    server = [];
    expect(await mount.refreshFromServer(), isTrue);
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('own')),
        reason: 'a delete on the server leaves the list');

    server = [entry('own'), entry('shared', manage: false)];
    expect(await mount.refreshFromServer(), isTrue);
    expect(runtime.snapshot!.entries.map((e) => e.id), containsAll(['own', 'shared']),
        reason: 'a restore and a share both arrive, no resume');

    server = [entry('shared', manage: false)];
    expect(await mount.refreshFromServer(), isTrue);
    expect(runtime.snapshot!.entries.map((e) => e.id), isNot(contains('own')));
    expect(runtime.snapshot!.entries.map((e) => e.id), contains('shared'));
  });

  // A rebuild must not lose what only this device has: a key added offline that
  // the server does not know yet, or a delete that is still queued.
  test('a live rebuild keeps an offline add and a queued delete', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      withPendingAdd: true,
    );
    mount.deleteRemote = (_) async => (status: 503, ok: false);
    mount.liveSnapshot = () async => NativeWorkspaceSnapshot(
      ownerId: 'owner',
      installId: 'A' * 43,
      epoch: 0,
      savedAtMs: 59000,
      entries: [ManagedEntry('own', 'Mail', 'me', true, true, null, null, null)],
      codes: const [],
      sources: const [],
      unassigned: const [],
    );
    expect(mount.queueDelete('own'), isTrue);
    expect(await mount.refreshFromServer(), isTrue);
    final ids = runtime.snapshot!.entries.map((e) => e.id);
    expect(ids, contains('local-fixturefixturefixture'),
        reason: 'a key added offline is not on the server yet, so the rebuild keeps it');
    expect(ids, isNot(contains('own')),
        reason: 'a queued delete still hides its entry');
  });

  // app#719: a queue that cannot be read back is not an empty queue. Saying
  // "nothing to do" would stop the only retries that can ever drain it, and the
  // change would be dropped without a word.
  test('an unreadable queue is surfaced, retried, and never treated as empty', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var surfaced = 0;
    mount.onQueueUnreadable = () => surfaced++;
    mount.deleteRemote = (_) async => (status: 200, ok: true);
    // A record whose stored key is not its own entry id cannot be read back.
    final deleteDb = runtime.entryDeletes!.database;
    deleteDb.transaction(() => deleteDb.put('entryDelete', 'wrong-key', {
      'entryId': 'own',
      'incarnation': 'inc',
      'editedAtMs': 1,
      'deviceId': 'A' * 43,
      'operationId': 'op',
      'restoreRequested': false,
      'refusals': 0,
    }));
    expect(mount.queueUnreadable, isFalse);
    mount.nudge();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(mount.queueUnreadable, isTrue, reason: 'the pass could not read it');
    expect(surfaced, 1, reason: 'the owner hears it, and nothing was dropped');
    expect(
      () => runtime.entryDeletes!.pending(),
      throwsFormatException,
      reason: 'the record is still there, unreadable, not deleted',
    );
    // Readable again: the next pass reads it and clears the state.
    deleteDb.transaction(() => deleteDb.remove('entryDelete', 'wrong-key'));
    mount.nudge();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(mount.queueUnreadable, isFalse, reason: 'a readable queue clears it');
  });

  // app#719: the edit journal is the other queue that can fail to read back. It
  // must surface, keep the record and keep retrying, not read as empty.
  test('an unreadable edit journal is surfaced, retried and kept', () async {
    final (runtime, mount) = await openMount(
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    var surfaced = 0;
    mount.onQueueUnreadable = () => surfaced++;
    // A stored edit whose key is not its own entry/incarnation/field.
    final editDb = runtime.syncStore!.edits.database;
    editDb.transaction(() => editDb.put('edit', 'wrong-key', {
      'pending': true,
      'edit': {
        'owner': 'owner',
        'entry': 'own',
        'incarnation': runtime.syncStore!.incarnations()['own'] ?? 'inc',
        'field': 'label',
        'value': 'Renamed offline',
        'editedAt': 1,
        'device': 'A' * 43,
        'operation': 'op',
      },
    }));
    expect(mount.queueUnreadable, isFalse);
    mount.nudge();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(mount.queueUnreadable, isTrue, reason: 'the journal could not be read');
    expect(surfaced, 1, reason: 'told once, not once per pass');
    expect(
      runtime.syncStore!.edits.database.records('edit').containsKey('wrong-key'),
      isTrue,
      reason: 'the record is kept, not dropped',
    );
    expect(() => runtime.pendingChangeCountStrict, throwsFormatException,
        reason: 'and it still counts as pending work, so the retries continue');
    editDb.transaction(() => editDb.remove('edit', 'wrong-key'));
    mount.nudge();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(mount.queueUnreadable, isFalse, reason: 'a readable journal clears it');
  });
}
