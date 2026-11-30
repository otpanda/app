import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';

import 'security_updates_test.dart' show ActionSecurityBridge;

Widget page(ActionSecurityBridge b, String route) => MaterialApp(
  home: BrowserAccountPage(
    bridge: b,
    clock: () => 100000,
    accountOnly: true,
    workspaceEnabled: true,
    navigation: route,
    loginEnabled: true,
  ),
);

void main() {
  testWidgets(
    'Account & security shows the last known switch at once after a Settings round trip',
    (t) async {
      final b = ActionSecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000;
      await t.pumpWidget(page(b, 'settings/account-security'));
      await t.pumpAndSettle();
      expect(find.byType(Switch), findsWidgets);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await t.pumpWidget(page(b, 'codes'));
      await t.pump();
      await t.pumpWidget(page(b, 'settings/account-security'));
      // First frame after returning: no spinner where the switch belongs.
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(Switch), findsWidgets);
      await t.pump(const Duration(milliseconds: 100));
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await t.pumpAndSettle();
      expect(find.byType(Switch), findsWidgets);
    },
  );
}
