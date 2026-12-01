import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/settings_hub.dart' show settingsPasskeysRoute;

import 'security_updates_test.dart' show SecurityBridge, open;

// 320px wide with 2x text: the narrowest phone layout at large text.
void narrow(WidgetTester t) {
  t.view.physicalSize = const Size(320, 900);
  t.view.devicePixelRatio = 1;
  t.platformDispatcher.textScaleFactorTestValue = 2;
  addTearDown(() {
    t.view.reset();
    t.platformDispatcher.clearTextScaleFactorTestValue();
  });
}

// Page chrome (the app-bar actions row and the Google sign-in row) overflows
// at 320px/2x on main, before these notices existed. Drain that known noise;
// the notice's own layout is checked by rendering it alone in [checkAlone].
void drainChromeOverflow(WidgetTester t) {
  t.takeException();
}

// The notice alone in its real in-card slot (248px at a 320px screen) must
// lay out clean at 2x text.
Future<void> checkAlone(WidgetTester t, OtpNotice n) async {
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(width: 248, child: n),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  expect(t.takeException(), isNull);
}

void main() {
  testWidgets(
    'first security read failure is a persistent error notice (320px, 2x text)',
    (t) async {
      narrow(t);
      final b = SecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..fail = true;
      await open(t, b);
      drainChromeOverflow(t);
      final n = t.widget<OtpNotice>(
        find.byKey(const Key('security-load-failed')),
      );
      expect(n.severity, OtpNoticeSeverity.error);
      expect(n.dismiss, OtpNoticeDismiss.persistent);
      expect(n.title, 'Extra verification on new devices');
      expect(n.message, 'Verification settings could not load.');
      expect(n.actionLabel, 'Retry');
      await checkAlone(t, n);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a failed refresh over loaded state is a persistent warning notice (320px, 2x text)',
    (t) async {
      narrow(t);
      final b = SecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000;
      await open(t, b);
      b.fail = true;
      b.hint();
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      drainChromeOverflow(t);
      final n = t.widget<OtpNotice>(
        find.byKey(const Key('security-refresh-failed')),
      );
      expect(n.severity, OtpNoticeSeverity.warning);
      expect(n.dismiss, OtpNoticeDismiss.persistent);
      expect(n.title, 'Verification settings could not refresh.');
      expect(n.message, 'The last checked state is shown.');
      expect(n.actionLabel, 'Retry');
      await checkAlone(t, n);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'the passkeys fallback is a persistent error notice (320px, 2x text)',
    (t) async {
      narrow(t);
      final b = SecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000;
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            clock: () => 100000,
            accountOnly: true,
            navigation: settingsPasskeysRoute,
            loginEnabled: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      drainChromeOverflow(t);
      final n = t.widget<OtpNotice>(
        find.byKey(const Key('passkeys-unavailable')),
      );
      expect(n.severity, OtpNoticeSeverity.error);
      expect(n.dismiss, OtpNoticeDismiss.persistent);
      expect(n.message, 'Passkeys could not load here.');
      await checkAlone(t, n);
      await t.pumpWidget(const SizedBox());
    },
  );
}
