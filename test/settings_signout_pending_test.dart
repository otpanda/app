import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_session_contract.dart';

import 'settings_hub_test.dart' show AccountBridge, pump;

class _PendingBridge extends AccountBridge
    implements UnsyncedWorkBridge, ConfirmedLogoutBridge {
  _PendingBridge(this.unsyncedCount, {this.confirmed = true}) {
    status = 'restored';
    clockNow = 100000;
  }

  @override
  final int unsyncedCount;
  final bool confirmed;
  int attempts = 0;

  @override
  bool get retainsLocalOnLogoutFailure => true;

  @override
  Future<bool> logoutAndWait() async {
    attempts++;
    if (confirmed) logout();
    return confirmed;
  }
}

Future<void> _signOut(WidgetTester t) async {
  final button = find.byKey(const Key('browser-sign-out'));
  if (button.hitTestable().evaluate().isEmpty) {
    await t.scrollUntilVisible(
      button,
      240,
      scrollable: find.byType(Scrollable).first,
    );
  }
  await t.tap(button);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('one pending change warns before logout and can cancel', (
    t,
  ) async {
    final bridge = _PendingBridge(1);
    await pump(t, bridge, navigation: 'settings');
    await _signOut(t);
    expect(find.textContaining('1 change made on this device'), findsOneWidget);
    expect(bridge.attempts, 0);
    await t.tap(find.text('Stay signed in'));
    await t.pumpAndSettle();
    expect(bridge.attempts, 0);
    expect(bridge.status, 'restored');
  });

  testWidgets('multiple pending changes are counted before confirmed logout', (
    t,
  ) async {
    final bridge = _PendingBridge(3);
    await pump(t, bridge, navigation: 'settings');
    await _signOut(t);
    expect(
      find.textContaining('3 changes made on this device'),
      findsOneWidget,
    );
    expect(bridge.attempts, 0);
    await t.tap(find.text('Sign out and lose them'));
    await t.pumpAndSettle();
    expect(bridge.attempts, 1);
    expect(bridge.status, 'idle');
  });

  testWidgets('an empty queue signs out without a pending-work prompt', (
    t,
  ) async {
    final bridge = _PendingBridge(0);
    await pump(t, bridge, navigation: 'settings');
    await _signOut(t);
    expect(find.byType(AlertDialog), findsNothing);
    expect(bridge.attempts, 1);
    expect(bridge.status, 'idle');
  });

  testWidgets('unconfirmed logout leaves the viewer signed in', (t) async {
    final bridge = _PendingBridge(2, confirmed: false);
    await pump(t, bridge, navigation: 'settings');
    await _signOut(t);
    await t.tap(find.text('Sign out and lose them'));
    await t.pumpAndSettle();
    expect(bridge.attempts, 1);
    expect(bridge.status, 'restored');
    expect(find.textContaining('You are still signed in'), findsOneWidget);
  });
}
