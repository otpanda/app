import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_app_lock.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_local_lock_session.dart';

class _Platform implements LocalLockPlatform {
  @override
  Future<bool> enabled() async => true;
  @override
  Future<bool> verify() async => true;
  @override
  Future<void> setEnabled(bool value) async {}
}

class _Counting extends _Platform {
  int verifies = 0;
  Completer<bool>? hold;
  @override
  Future<bool> verify() async {
    verifies++;
    return hold?.future ?? true;
  }
}

void main() {
  test(
    'rotating access does not relock; device change and signout do',
    () async {
      final c = LocalLockController(_Platform());
      final boundary = NativeLocalLockSessionBoundary();
      void observe(NativeSession? s, {bool signedOut = false}) {
        if (boundary.update(s?.deviceId, signedOut: signedOut)) {
          c.sessionChanged();
        }
      }

      await c.load();
      await c.unlock();
      observe(const NativeSession('device1', 'old-access', 1000));
      final generation = c.lockGeneration;
      expect(c.locked, false);
      observe(null); // Unknown/offline transients are not a sign-out.
      expect(c.locked, false);
      expect(c.lockGeneration, generation);
      observe(const NativeSession('device1', 'renewed-access', 2000));
      expect(c.locked, false);
      expect(c.lockGeneration, generation);
      observe(const NativeSession('device2', 'new-device-access', 2000));
      expect(c.locked, true);
      expect(c.lockGeneration, isNot(generation));
      await c.unlock();
      observe(null, signedOut: true);
      expect(c.locked, true);
      c.dispose();
    },
  );

  test(
    'cold start: session restoring after the unlock does not prompt again',
    () async {
      final p = _Counting();
      final c = LocalLockController(p);
      final boundary = NativeLocalLockSessionBoundary();
      void observe(String? id, {bool signedOut = false}) {
        if (boundary.update(id, signedOut: signedOut)) c.sessionChanged();
      }

      await c.load();
      await c.autoUnlock();
      expect(c.locked, false);
      observe('device1'); // session restore lands after the biometric prompt
      expect(c.locked, false);
      await c.autoUnlock();
      expect(p.verifies, 1);
      c.dispose();
    },
  );

  test(
    'cold start: session restoring while the prompt is open keeps its result',
    () async {
      final p = _Counting()..hold = Completer<bool>();
      final c = LocalLockController(p);
      final boundary = NativeLocalLockSessionBoundary();
      await c.load();
      final f = c.autoUnlock();
      await Future<void>.delayed(Duration.zero);
      if (boundary.update('device1')) c.sessionChanged(); // restore mid-prompt
      p.hold!.complete(true);
      await f;
      await c.autoUnlock();
      expect(c.locked, false);
      expect(p.verifies, 1);
      c.dispose();
    },
  );

  test(
    'a real sign-in after sign-out does not add a second prompt either',
    () async {
      final p = _Counting();
      final c = LocalLockController(p);
      final boundary = NativeLocalLockSessionBoundary();
      await c.load();
      expect(boundary.update('device1'), false);
      expect(boundary.update(null, signedOut: true), true);
      c.sessionChanged();
      await c.autoUnlock();
      expect(boundary.update('device2'), false);
      await c.autoUnlock();
      expect(p.verifies, 1);
      c.dispose();
    },
  );
}
