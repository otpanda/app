import 'dart:async';

import 'package:otpanda_client/offline_totp/signout_custody_controller.dart';
import 'package:flutter_test/flutter_test.dart';

// A recording fake of the port. It checks ORDERING of the controller only. It
// is not evidence about native staging, sealing or fencing.
final class _Port implements SignOutCustodyPort {
  _Port(this.captures);
  final List<UnsyncedCapture> captures;
  final log = <String>[];
  Object? failCapture, failResume, failCommit, failIntent, failLogout;
  bool logoutConfirms = true, cleanupIncomplete = false;
  final List<CommitResult> commits = [];
  Completer<void>? gate;

  @override
  Future<UnsyncedCapture> capture() async {
    log.add('capture');
    if (failCapture != null) throw failCapture!;
    return captures.removeAt(0);
  }

  @override
  Future<void> resume(UnsyncedCapture c) async {
    log.add('resume');
    if (failResume != null) throw failResume!;
  }

  @override
  Future<CommitResult> commit(UnsyncedCapture c, KeyDisposition d) async {
    log.add('commit:${d.name}@${c.revision}');
    await gate?.future;
    if (failCommit != null) throw failCommit!;
    if (commits.isNotEmpty) return commits.removeAt(0);
    return CommitResult.committed(cleanupIncomplete: cleanupIncomplete);
  }

  @override
  Future<void> persistLogoutOwed() async {
    log.add('intent');
    if (failIntent != null) throw failIntent!;
  }

  @override
  Future<bool> attemptRemoteLogout() async {
    log.add('remote');
    if (failLogout != null) throw failLogout!;
    return logoutConfirms;
  }
}

UnsyncedCapture cap(int n, [String r = 'r1']) =>
    UnsyncedCapture(count: n, revision: r);

void main() {
  test('no unsynced keys: no prompt, order is capture, commit(none), intent, remote', () async {
    final p = _Port([cap(0)]);
    final c = SignOutController(p);
    await c.start();
    expect(p.log, ['capture', 'commit:none@r1', 'intent', 'remote']);
    expect((c.state as SignOutDone).serverConfirmed, isTrue);
  });

  test('unsynced keys: prompt first, nothing committed and no logout before the answer', () async {
    final p = _Port([cap(2)]);
    final c = SignOutController(p);
    await c.start();
    expect(c.state, isA<SignOutNeedsChoice>());
    expect((c.state as SignOutNeedsChoice).count, 2);
    expect(p.log, ['capture']);
  });

  test('keep: commits keep against the captured revision, then intent, then remote', () async {
    final p = _Port([cap(1, 'rA')]);
    final c = SignOutController(p);
    await c.start();
    await c.choose(KeyDisposition.keep);
    expect(p.log, ['capture', 'commit:keep@rA', 'intent', 'remote']);
    final d = c.state as SignOutDone;
    expect(d.disposition, KeyDisposition.keep);
  });

  test('discard with incomplete cleanup is reported, not hidden', () async {
    final p = _Port([cap(3)])..cleanupIncomplete = true;
    final c = SignOutController(p);
    await c.start();
    await c.choose(KeyDisposition.discard);
    expect((c.state as SignOutDone).cleanupIncomplete, isTrue);
  });

  test(
    'cancel resumes and never commits or logs out; dismissal is cancel',
    () async {
      final p = _Port([cap(1)]);
      final c = SignOutController(p);
      await c.start();
      await c.cancel();
      expect(p.log, ['capture', 'resume']);
      expect(c.state, isA<SignOutCancelled>());
      // Sign-out can be started again from a clean capture.
      p.captures.add(cap(0, 'r2'));
      await c.start();
      expect(c.state, isA<SignOutDone>());
    },
  );

  test('failed resume stays failed, not cancelled', () async {
    final p = _Port([cap(1)])..failResume = StateError('x');
    final c = SignOutController(p);
    await c.start();
    await c.cancel();
    expect((c.state as SignOutFailed).step, 'resume');
  });

  test('revision moved: re-prompt with the new count, apply nothing, then honor the new answer', () async {
    final p = _Port([cap(1, 'r1')])
      ..commits.add(CommitResult.revisionChanged(cap(2, 'r2')));
    final c = SignOutController(p);
    await c.start();
    await c.choose(KeyDisposition.discard);
    final s = c.state as SignOutNeedsChoice;
    expect(s.count, 2);
    expect(s.changed, isTrue);
    expect(p.log, ['capture', 'commit:discard@r1']);
    await c.choose(KeyDisposition.keep);
    expect(p.log.last, 'remote');
    expect(
      p.log,
      contains('commit:keep@r2'),
      reason: 'new revision, new answer',
    );
  });

  test('revisionChanged without a recapture is a failure', () async {
    final p = _Port([cap(1)]);
    p.commits.add(CommitResult.revisionChanged(cap(1)));
    final c = SignOutController(p);
    await c.start();
    await c.choose(KeyDisposition.keep);
    expect(c.state, isA<SignOutNeedsChoice>());
  });

  test('capture failure: failed, no commit, no logout', () async {
    final p = _Port([])..failCapture = StateError('x');
    final c = SignOutController(p);
    await c.start();
    expect((c.state as SignOutFailed).step, 'capture');
    expect(p.log, ['capture']);
  });

  test('commit throws: unknown outcome, failed, no intent and no remote, and a restart recaptures', () async {
    final p = _Port([cap(1), cap(1, 'r2')])..failCommit = StateError('x');
    final c = SignOutController(p);
    await c.start();
    await c.choose(KeyDisposition.discard);
    expect((c.state as SignOutFailed).step, 'commit');
    expect(p.log, ['capture', 'commit:discard@r1']);
    p.failCommit = null;
    await c.start();
    expect(p.log.where((e) => e == 'capture'), hasLength(2));
    expect(c.state, isA<SignOutNeedsChoice>());
  });

  test('intent not durable: no remote attempt, failure reported', () async {
    final p = _Port([cap(0)])..failIntent = StateError('x');
    final c = SignOutController(p);
    await c.start();
    expect((c.state as SignOutFailed).step, 'logoutIntent');
    expect(p.log, isNot(contains('remote')));
  });

  test(
    'remote logout failure or exception: done locally, server not confirmed',
    () async {
      for (final mode in ['false', 'throws']) {
        final p = _Port([cap(0)]);
        if (mode == 'false') p.logoutConfirms = false;
        if (mode == 'throws') p.failLogout = StateError('offline');
        final c = SignOutController(p);
        await c.start();
        final d = c.state as SignOutDone;
        expect(d.serverConfirmed, isFalse, reason: mode);
        expect(p.log.indexOf('intent') < p.log.indexOf('remote'), isTrue);
      }
    },
  );

  test('single flight: a second tap during commit is ignored', () async {
    final p = _Port([cap(1)])..gate = Completer<void>();
    final c = SignOutController(p);
    await c.start();
    final first = c.choose(KeyDisposition.keep);
    await c.choose(KeyDisposition.discard); // ignored while busy
    await c.cancel(); // ignored while busy
    p.gate!.complete();
    await first;
    expect(p.log.where((e) => e.startsWith('commit')), ['commit:keep@r1']);
    expect(p.log, isNot(contains('resume')));
  });

  test('none is not a valid answer to the prompt, and choose before start is ignored', () async {
    final p = _Port([cap(1)]);
    final c = SignOutController(p);
    await c.choose(KeyDisposition.keep);
    expect(p.log, isEmpty);
    await c.start();
    await c.choose(KeyDisposition.none);
    expect(c.state, isA<SignOutNeedsChoice>());
  });

  test('copy: discard warns the keys are lost; only keep, discard and cancel exist', () {
    expect(SignOutCopy.body, contains('lost for good'));
    expect(SignOutCopy.title(1), 'Keep 1 unsynced key?');
    expect(SignOutCopy.title(4), 'Keep 4 unsynced keys?');
    expect(SignOutCopy.body.toLowerCase(), isNot(contains('erase')));
  });
}
