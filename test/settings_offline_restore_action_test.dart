import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';

import 'settings_hub_test.dart' show CountingBridge;

void main() {
  for (final (platform, showRestore) in [
    (TargetPlatform.android, false),
    (TargetPlatform.linux, true),
  ]) {
    testWidgets('paused Settings retains the offline card on $platform', (
      t,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final bridge = CountingBridge()
        ..status = 'session-paused'
        ..clockNow = 100000;
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: bridge,
            accountOnly: true,
            loginEnabled: true,
            showManualSettingsRestore: platform != TargetPlatform.android,
            clock: () => 100000,
          ),
        ),
      );
      await t.pumpAndSettle();
      final notice = find.byKey(const Key('settings-offline'));
      expect(notice, findsOneWidget);
      expect(find.text("You're offline."), findsOneWidget);
      expect(find.text('Account & security'), findsOneWidget);
      expect(bridge.paths, isEmpty);
      final action = find.text('Continue session');
      expect(action, showRestore ? findsOneWidget : findsNothing);
      if (showRestore) {
        await t.tap(action);
        await t.pumpAndSettle();
        expect(bridge.startedModes, ['restore']);
      } else {
        expect(find.text('Reconnect'), findsNothing);
        expect(bridge.startedModes, isEmpty);
      }
    });
  }
}
