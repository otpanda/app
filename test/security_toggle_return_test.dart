import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:otpanda_client/account_security/settings_presentation.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/otp_error.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';

import 'security_updates_test.dart' show ActionSecurityBridge, open;

Future<void> open0(WidgetTester t, ActionSecurityBridge b) async {
  await t.pumpWidget(
    MaterialApp(
      home: BrowserAccountPage(
        bridge: b,
        clock: () => 100000,
        accountOnly: true,
        navigation: 'settings/account-security',
        loginEnabled: true,
      ),
    ),
  );
  await t.pump(const Duration(milliseconds: 100));
}

/// Synthetic lifecycle model of the passkey step-up that turns extra
/// verification on or off. Returning from the passkey prompt resumes the app,
/// and a resume reads the security status while the change is still being
/// committed. A status read that started before the commit must never decide
/// what the switch shows afterwards.
class _Toggle extends ActionSecurityBridge {
  bool server = false;
  int statusReads = 0;
  final holds = <Completer<String>>[];
  bool holdNextStatus = false;
  Completer<void>? commit;
  int toggles = 0;
  bool failCommit = false, failStatus = false, dropCommit = false;
  String heldMode = 'ok';
  void Function()? onStatus;
  @override
  Future<String> security(
    String kind, [
    bool enabled = false,
    String pendingId = '',
  ]) async {
    if (kind == 'status') {
      statusReads++;
      final snapshot = server;
      final body = jsonEncode({
        'enabled': snapshot,
        'pending': <Object>[],
        'changes': <Object>[],
      });
      onStatus?.call();
      if (failStatus) throw StateError('offline');
      if (holdNextStatus) {
        holdNextStatus = false;
        final c = Completer<String>();
        holds.add(c);
        final mode = heldMode;
        // The answer reflects the server as it was when the read started.
        return c.future.then((_) {
          if (mode == 'throws') throw StateError('offline');
          if (mode == 'malformed') return '[]';
          return body;
        });
      }
      return body;
    }
    if (kind == 'toggle') {
      toggles++;
      await commit?.future;
      if (failCommit) throw StateError('refused');
      // A recycled client context can lose the change without an error.
      if (!dropCommit) server = enabled;
      return '{}';
    }
    return super.security(kind, enabled, pendingId);
  }
}

bool _switchOn(WidgetTester t) => t
    .widget<SwitchListTile>(
      find.widgetWithText(SwitchListTile, 'Extra verification on new devices'),
    )
    .value;

Future<void> _confirm(WidgetTester t) async {
  await t.tap(find.byType(SwitchListTile).first);
  await t.pumpAndSettle();
  await t.tap(find.text('Continue'));
  await t.pump();
}

void main() {
  testWidgets('resume read still in flight when the passkey commit lands', (
    t,
  ) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000
      ..commit = Completer<void>();
    await open(t, b);
    expect(_switchOn(t), false);
    await _confirm(t);
    // Returning from the passkey prompt: resume reads status, held in flight.
    b.holdNextStatus = true;
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    expect(b.holds, hasLength(1));
    b.commit!.complete();
    await t.pump();
    b.holds.single.complete("");
    await t.pumpAndSettle();
    expect(b.server, true);
    expect(_switchOn(t), true, reason: 'stale pre-commit read must not win');
  });

  for (final how in ['throws', 'malformed']) {
    testWidgets('pre-commit read that $how still gets a fresh read', (t) async {
      final b = _Toggle()
        ..status = 'restored'
        ..clockNow = 100000
        ..commit = Completer<void>();
      await open(t, b);
      await _confirm(t);
      b.holdNextStatus = true;
      b.heldMode = how;
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      b.commit!.complete();
      await t.pump();
      b.holds.single.complete('');
      await t.pumpAndSettle();
      expect(b.server, true);
      expect(_switchOn(t), true);
      expect(
        find.text('Verification settings could not refresh.'),
        findsNothing,
      );
    });
  }

  testWidgets('loading tile keeps static text; only the state loads', (
    t,
  ) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000
      ..holdNextStatus = true;
    await open0(t, b);
    await t.pump();
    // Static copy is never skeletonized and nothing reserves height for a
    // longer variant: the description is visible while the state loads.
    expect(
      find.textContaining('number match on another eligible signed-in device'),
      findsOneWidget,
    );
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(
      find.widgetWithText(SwitchListTile, 'Extra verification on new devices'),
      findsNothing,
    );
    b.holds.single.complete('');
    await t.pumpAndSettle();
    expect(_switchOn(t), false);
  });

  testWidgets('a recycled read keeps the last known position, disabled', (
    t,
  ) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000;
    await open(t, b);
    expect(_switchOn(t), false);
    final dynamic state = t.state(find.byType(BrowserAccountPage));
    b.holdNextStatus = true;
    final context = t.element(
      find.text('Extra verification on new devices').first,
    );
    ProviderScope.containerOf(context, listen: false)
        .read(settingsSecurity.notifier)
        .discardCurrentStatus();
    state.refreshSecurity();
    await t.pump();
    // The cached position shows disabled, never a spinner or skeleton.
    final sw = t.widget<Switch>(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Extra verification on new devices'),
        matching: find.byType(Switch),
      ),
    );
    expect(sw.value, false);
    expect(sw.onChanged, isNull);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(
      find.textContaining('number match on another eligible signed-in device'),
      findsOneWidget,
    );
    b.holds.single.complete('');
    await t.pumpAndSettle();
    expect(_switchOn(t), false);
  });

  testWidgets('a silently dropped change is called out, not shown as off', (
    t,
  ) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000
      ..dropCommit = true;
    await open(t, b);
    await _confirm(t);
    await t.pumpAndSettle();
    expect(b.toggles, 1);
    expect(b.server, false);
    expect(find.textContaining('did not go through'), findsOneWidget);
    // A dropped change is an error banner, not a calm notice.
    final banner = t.widget<OtpError>(
      find.ancestor(
        of: find.textContaining('did not go through'),
        matching: find.byType(OtpError),
      ),
    );
    expect(banner.notice, isFalse);
    // A later valid read does not dismiss an unrelated change error.
    final reads = b.statusReads;
    b.hint();
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(b.statusReads, greaterThan(reads));
    expect(find.textContaining('did not go through'), findsOneWidget);
  });

  testWidgets('a failing fresh read is reported, not hidden', (t) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000;
    await open(t, b);
    b.failStatus = true;
    await _confirm(t);
    await t.pumpAndSettle();
    // The change committed but the read-back fails: the page says so (existing
    // run() wording) instead of showing an unverified state as current.
    expect(find.textContaining('could not be confirmed'), findsOneWidget);
    expect(
      find.textContaining('Wait for the setting to refresh'),
      findsOneWidget,
    );
    expect(find.textContaining('Use Retry'), findsNothing);
    expect(find.textContaining('Try again'), findsNothing);
    b.failStatus = false;
    final reads = b.statusReads;
    b.hint();
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(b.statusReads, greaterThan(reads));
    expect(
      b.toggles,
      1,
      reason: 'refresh only reads the already accepted change',
    );
    expect(_switchOn(t), isTrue);
    expect(find.textContaining('could not be confirmed'), findsNothing);
    expect(find.textContaining('Wait for the setting to refresh'), findsNothing);
  });

  testWidgets('changes arriving during every read stay bounded (cap 4)', (
    t,
  ) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000;
    await open(t, b);
    final before = b.statusReads;
    b.onStatus = () =>
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump(const Duration(milliseconds: 100));
    await t.pump(const Duration(seconds: 3));
    b.onStatus = null;
    expect(b.statusReads - before, 4);
    // The 4th answer is superseded too. Keep the last checked switch without
    // a refresh warning; user-triggered change failures are covered above.
    expect(_switchOn(t), isFalse);
    expect(find.text('Verification settings could not refresh.'), findsNothing);
  });

  testWidgets(
    'committed change whose read-back stays overtaken: unconfirmed, no retry text',
    (t) async {
      final b = _Toggle()
        ..status = 'restored'
        ..clockNow = 100000;
      await open(t, b);
      b.onStatus = () =>
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _confirm(t);
      await t.pumpAndSettle(const Duration(milliseconds: 100));
      b.onStatus = null;
      expect(b.server, true, reason: 'the change itself was committed');
      expect(find.textContaining('could not be confirmed'), findsOneWidget);
      expect(find.textContaining('Try again'), findsNothing);
      expect(b.toggles, 1, reason: 'never repeated');
    },
  );

  testWidgets('page removed while a stale read is held: nothing thrown', (
    t,
  ) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000
      ..holdNextStatus = true;
    await open0(t, b);
    await t.pumpWidget(const SizedBox());
    b.holds.single.complete('');
    await t.pumpAndSettle();
  });

  testWidgets('no overlap: the switch shows the committed state', (t) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000;
    await open(t, b);
    await _confirm(t);
    await t.pumpAndSettle();
    expect(_switchOn(t), true);
  });

  testWidgets('refused commit leaves the switch unchanged with a message', (
    t,
  ) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000
      ..failCommit = true;
    await open(t, b);
    await _confirm(t);
    await t.pumpAndSettle();
    expect(_switchOn(t), false);
    expect(
      find.text('Could not complete that request. Try again.'),
      findsOneWidget,
    );
  });

  testWidgets('a failed toggle keeps the last known position while re-reading', (
    t,
  ) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000
      ..failCommit = true;
    await open(t, b);
    b.holdNextStatus = true;
    await _confirm(t);
    await t.pump();
    // The failed commit wiped the state but not the cached position: the tile
    // shows it, disabled, until the re-read lands, never a spinner or a gap.
    final sw = t.widget<Switch>(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Extra verification on new devices'),
        matching: find.byType(Switch),
      ),
    );
    expect(sw.value, false);
    expect(sw.onChanged, isNull);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(
      find.text('Could not complete that request. Try again.'),
      findsOneWidget,
    );
    b.failCommit = false;
    b.holds.single.complete('');
    await t.pumpAndSettle();
    expect(_switchOn(t), false);
  });

  testWidgets('identity changes while an old read is held: new identity reads', (
    t,
  ) async {
    final b = _Toggle()
      ..status = 'restored'
      ..clockNow = 100000
      ..failCommit = true;
    await open(t, b);
    // Old identity: a read is in flight (resume), answered later with old data.
    b.holdNextStatus = true;
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    expect(b.holds, hasLength(1));
    // The identity is dropped (a failed action clears the account state).
    await _confirm(t);
    await t.pump();
    final reads = b.statusReads;
    // New identity: its own state is on. Whatever asks for a read next (the
    // account page coming back, a hint) must not join the old flight.
    b.server = true;
    final page = t.state(find.byType(BrowserAccountPage)) as dynamic;
    final fresh = page.loadSecurity() as Future<void>;
    await t.pump();
    expect(b.statusReads, reads + 1, reason: 'must not join the old flight');
    await fresh;
    b.holds.single.complete('');
    await t.pumpAndSettle();
    expect(_switchOn(t), true, reason: 'old answer must not win or clear it');
  });
}
