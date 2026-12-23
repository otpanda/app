import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_app_lock.dart';
import 'package:otpanda_client/native/native_navigation.dart';

class Fake implements LocalLockPlatform {
  bool saved = false, allow = true, fail = false;
  int checks = 0, writes = 0;
  Completer<bool>? prompt;
  @override
  Future<bool> enabled() async {
    if (fail) throw StateError('failed');
    return saved;
  }

  @override
  Future<bool> verify() async {
    checks++;
    return prompt?.future ?? allow;
  }

  @override
  Future<void> setEnabled(bool value) async {
    writes++;
    saved = value;
  }
}

/// Both clocks the controller reads, moved by hand. `sleep` moves only the wall
/// clock (device asleep: the monotonic clock stops).
class Clock {
  Duration mono = Duration.zero;
  DateTime wall = DateTime(2026, 11, 29, 12);
  void advance(Duration d) {
    mono += d;
    wall = wall.add(d);
  }

  LocalLockController make(LocalLockPlatform p) =>
      LocalLockController(p, monotonic: () => mono, wallClock: () => wall);
}

void main() {
  testWidgets(
    'actual MaterialApp builder lock blocks hidden dialog and account history Back',
    (t) async {
      final clock = Clock();
      final p = Fake()..saved = true;
      final c = clock.make(p);
      final h = NativeNavigationHistory();
      final observer = LockNavigationObserver(c);
      c.addListener(() => h.blocked = !c.ready || c.locked);
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          navigatorObservers: [observer],
          builder: (context, child) =>
              NativeAppLock(controller: c, child: child!),
          home: NativeNavigation(
            history: h,
            builder: (context, route, navigate) => Scaffold(body: Text(route)),
          ),
        ),
      );
      await t.pump();
      await c.unlock();
      await t.pump();
      h.navigate('settings');
      await t.pump();
      showDialog<void>(
        context: nav.currentContext!,
        builder: (_) => const AlertDialog(content: Text('hidden-dialog')),
      );
      await t.pumpAndSettle();
      p.allow = false; // the automatic prompt on return is declined
      c.background();
      clock.advance(const Duration(seconds: 61));
      c.resume(); // past the grace: locks, so Back stays vetoed
      await t.pump();
      await t.binding.handlePopRoute();
      await t.pump();
      expect(h.route, 'settings');
      expect(nav.currentState!.canPop(), true);
      p.allow = true;
      c.resume();
      await c.unlock();
      await t.pumpAndSettle();
      expect(find.text('hidden-dialog'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(h.route, 'settings');
      p.allow = false; // the automatic prompt on return is declined
      c.background();
      clock.advance(const Duration(seconds: 61));
      c.resume(); // past the grace: locks, so Back stays vetoed
      await t.pump();
      await t.binding.handlePopRoute();
      await t.pump();
      expect(h.route, 'settings');
      p.allow = true;
      c.resume();
      await c.unlock();
      await t.pump();
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(h.route, 'codes');
      await t.pumpWidget(const SizedBox());
      observer.dispose();
      h.dispose();
      c.dispose();
    },
  );

  test(
    'OS prompt may pause app and finish before resumed without deadlock',
    () async {
      final clock = Clock();
      final p = Fake()..saved = true;
      final c = clock.make(p);
      await c.load();
      p.prompt = Completer<bool>();
      final f = c.unlock();
      c.background();
      p.prompt!.complete(true);
      await f;
      expect(c.locked, true);
      c.resume();
      expect(c.locked, false);
      // Unlocked, so leaving and returning inside the grace keeps it open.
      c.background();
      expect(c.locked, false);
      clock.advance(const Duration(seconds: 5));
      c.resume();
      expect(c.locked, false);
    },
  );

  group('one minute grace after leaving', () {
    Future<(Clock, Fake, LocalLockController)> unlocked() async {
      final clock = Clock();
      final p = Fake()..saved = true;
      final c = clock.make(p);
      await c.load();
      await c.unlock();
      expect(c.locked, false);
      expect(p.checks, 1);
      return (clock, p, c);
    }

    test('return inside the grace stays unlocked and never prompts', () async {
      final (clock, p, c) = await unlocked();
      c.background();
      clock.advance(const Duration(seconds: 30));
      c.resume();
      expect(c.locked, false);
      await c.autoUnlock();
      expect(p.checks, 1);
    });

    test('exactly 60 s is still inside, 60 s and a bit locks', () async {
      var (clock, p, c) = await unlocked();
      c.background();
      clock.advance(const Duration(seconds: 60));
      c.resume();
      expect(c.locked, false);
      (clock, p, c) = await unlocked();
      c.background();
      clock.advance(const Duration(seconds: 60, milliseconds: 1));
      c.resume();
      expect(c.locked, true);
      await c.autoUnlock();
      expect(p.checks, 2, reason: 'one new lock entry, one new prompt');
    });

    test('grace runs from leaving, not from each pause event', () async {
      final (clock, _, c) = await unlocked();
      c.background(); // inactive
      clock.advance(const Duration(seconds: 40));
      c.background(); // hidden / paused follow the first event
      clock.advance(const Duration(seconds: 25));
      c.resume();
      expect(c.locked, true, reason: '65 s since the first leave');
    });

    test('each return starts a fresh grace only after a new unlock', () async {
      final (clock, _, c) = await unlocked();
      c.background();
      clock.advance(const Duration(seconds: 50));
      c.resume();
      expect(c.locked, false);
      c.background();
      clock.advance(const Duration(seconds: 50));
      c.resume();
      expect(c.locked, false, reason: 'a second short leave is its own grace');
    });

    test(
      'device sleep: the monotonic clock stops but the wall clock counts',
      () async {
        final (clock, _, c) = await unlocked();
        c.background();
        // The OS suspended Dart: change only the independent wall clock,
        // with no timer pump before the same frame's resume check.
        clock.wall = clock.wall.add(const Duration(minutes: 10));
        expect(c.locked, isFalse);
        expect(c.mayPresent, isFalse, reason: 'expired during suspension');
        c.resume();
        expect(c.locked, true);
        expect(c.mayPresent, isFalse);
      },
    );

    test('a wall clock set backwards fails closed', () async {
      final (clock, _, c) = await unlocked();
      c.background();
      clock.wall = clock.wall.subtract(const Duration(hours: 1));
      c.resume();
      expect(c.locked, true);
    });

    test('session change drops the grace and locks', () async {
      final (clock, p, c) = await unlocked();
      c.background();
      c.sessionChanged();
      expect(c.locked, true);
      clock.advance(const Duration(seconds: 5));
      c.resume();
      expect(c.locked, true);
      await c.autoUnlock();
      expect(p.checks, 2);
    });

    test('a new process (new controller) always starts locked', () async {
      final (clock, p, _) = await unlocked();
      final cold = clock.make(p);
      await cold.load();
      expect(cold.locked, true);
    });

    test('while locked, pausing for the OS prompt grants no grace', () async {
      final clock = Clock();
      final p = Fake()..saved = true;
      final c = clock.make(p);
      await c.load();
      p.allow = false;
      await c.unlock();
      c.background();
      clock.advance(const Duration(seconds: 5));
      c.resume();
      expect(c.locked, true);
    });
  });
  test('async verification completion after dispose is ignored', () async {
    final p = Fake()..saved = true;
    final c = LocalLockController(p);
    await c.load();
    p.prompt = Completer<bool>();
    final f = c.unlock();
    c.dispose();
    p.prompt!.complete(true);
    await f;
  });

  test(
    'off by default, enable and disable each require fresh verification',
    () async {
      final clock = Clock();
      final p = Fake(), c = clock.make(p);
      await c.load();
      expect(c.enabled, false);
      expect(c.locked, false);
      await c.change(true);
      expect(c.enabled, true);
      expect(p.checks, 1);
      c.background();
      expect(c.locked, false, reason: 'inside the one minute grace');
      clock.advance(const Duration(seconds: 61));
      c.resume();
      expect(c.locked, true);
      p.allow = false;
      await c.unlock();
      expect(c.locked, true);
      await c.change(false);
      expect(c.enabled, true);
      expect(p.writes, 1);
      p.allow = true;
      c.foreground = true;
      await c.unlock();
      expect(c.locked, false);
      await c.change(false);
      expect(c.enabled, false);
      expect(p.checks, 5);
    },
  );
  testWidgets('the first frame after session change hides the unlocked child', (
    t,
  ) async {
    final p = Fake()..saved = true;
    final c = LocalLockController(p);
    await t.pumpWidget(
      MaterialApp(
        builder: (_, child) =>
            NativeAppLock(controller: c, autoUnlock: false, child: child!),
        home: const Scaffold(body: Text('bound-private-code')),
      ),
    );
    await t.pump();
    expect(find.text('bound-private-code'), findsNothing);
    await c.unlock();
    await t.pump();
    expect(find.text('bound-private-code'), findsOneWidget);
    c.sessionChanged();
    await t.pump();
    expect(find.text('bound-private-code'), findsNothing);
    expect(find.text('OTPanda is locked'), findsOneWidget);
    expect(p.checks, 1);
    await t.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets(
    'controller replacement keeps content offstage and only prompts the new owner',
    (t) async {
      final old = Fake(),
          next = Fake()
            ..saved = true
            ..allow = false;
      final a = LocalLockController(old), b = LocalLockController(next);
      Widget host(LocalLockController c) => MaterialApp(
        builder: (_, child) => NativeAppLock(controller: c, child: child!),
        home: const Scaffold(body: Text('private-on-replace')),
      );
      await t.pumpWidget(host(a));
      await t.pumpAndSettle();
      expect(find.text('private-on-replace'), findsOneWidget);
      await t.pumpWidget(host(b));
      expect(find.text('private-on-replace'), findsNothing);
      await t.pumpAndSettle();
      expect(find.text('private-on-replace'), findsNothing);
      expect(find.text('Try again'), findsOneWidget);
      expect(old.checks, 0);
      expect(next.checks, 1);
      await t.pumpWidget(const SizedBox());
      a.dispose();
      b.dispose();
    },
  );

  test(
    'cold enabled starts locked; failed settings read fails closed',
    () async {
      final p = Fake()..saved = true;
      final c = LocalLockController(p);
      await c.load();
      expect(c.locked, true);
      final bad = LocalLockController(Fake()..fail = true);
      await bad.load();
      expect(bad.ready, false);
      expect(bad.locked, true);
    },
  );
  testWidgets(
    'enabled cold and lifecycle lock hide sensitive child without disposing it',
    (t) async {
      final clock = Clock();
      final p = Fake()..saved = true;
      final c = clock.make(p);
      final observer = LockNavigationObserver(c);
      addTearDown(observer.dispose);
      await t.pumpWidget(
        MaterialApp(
          navigatorObservers: [observer],
          builder: (context, child) =>
              NativeAppLock(controller: c, child: child!),
          home: const Scaffold(body: Text('private-code')),
        ),
      );
      await t.pump();
      expect(find.text('private-code'), findsNothing);
      // No button press: device unlock starts by itself.
      await t.pumpAndSettle();
      expect(p.checks, 1);
      expect(find.text('private-code'), findsOneWidget);
      // Quick leave and return: still open, no new prompt.
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      clock.advance(const Duration(seconds: 20));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(find.text('private-code'), findsOneWidget);
      expect(p.checks, 1);
      // Away past the minute: hidden on return, one new prompt.
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      clock.advance(const Duration(seconds: 61));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(find.text('private-code'), findsNothing);
      await t.binding.handlePopRoute();
      await t.pump();
      await t.pumpAndSettle();
      expect(p.checks, 2);
    },
  );
}
