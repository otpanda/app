import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/session_contract.dart';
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

// First account read is a good overview; later reads return the wrong shape,
// which the page treats as a failed refresh over stale state.
class StaleBridge extends SecurityBridge {
  bool staleReads = false;
  @override
  Future<SessionResponse> read(String path) async {
    if (path == '/v1/manage/account') {
      return SessionResponse(
        200,
        staleReads
            ? jsonEncode({'records': []})
            : jsonEncode({
                'email': 'fixture@example.test',
                'passkeys': 1,
                'google': true,
                'recoveryDevices': 0,
              }),
      );
    }
    return super.read(path);
  }
}

class _ContinuitySecurityBridge extends SecurityBridge
    implements SessionContinuityBridge {
  @override
  int get accessExpiresAt => 160000;

  @override
  Future<void> maintain() async {}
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
      expect(t.takeException(), isNull);
      final n = t.widget<OtpNotice>(
        find.byKey(const Key('security-load-failed')),
      );
      expect(n.severity, OtpNoticeSeverity.error);
      expect(n.dismiss, OtpNoticeDismiss.manual);
      expect(n.title, 'Extra verification on new devices');
      expect(n.message, 'Verification settings could not load.');
      expect(n.actionLabel, 'Retry');
      await checkAlone(t, n);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a failed refresh quietly retains a loaded verification switch (320px, 2x text)',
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
      expect(t.takeException(), isNull);
      expect(find.byKey(const Key('security-refresh-failed')), findsNothing);
      expect(
        find.text('Verification settings could not refresh.'),
        findsNothing,
      );
      final toggle = t.widget<SwitchListTile>(
        find.widgetWithText(
          SwitchListTile,
          'Extra verification on new devices',
        ),
      );
      expect(toggle.value, isTrue);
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
      expect(t.takeException(), isNull);
      final n = t.widget<OtpNotice>(
        find.byKey(const Key('passkeys-unavailable')),
      );
      expect(n.severity, OtpNoticeSeverity.error);
      expect(n.dismiss, OtpNoticeDismiss.manual);
      expect(n.message, 'Passkeys could not load here.');
      await checkAlone(t, n);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a stale overview is a persistent warning notice (320px, 2x text)',
    (t) async {
      narrow(t);
      final b = StaleBridge()
        ..status = 'restored'
        ..clockNow = 100000;
      await open(t, b);
      expect(find.byKey(const Key('overview-stale')), findsNothing);
      b.staleReads = true;
      b.hint();
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      final n = t.widget<OtpNotice>(find.byKey(const Key('overview-stale')));
      expect(n.severity, OtpNoticeSeverity.warning);
      expect(n.dismiss, OtpNoticeDismiss.manual);
      expect(n.message, 'Could not refresh. What is shown may be out of date.');
      await checkAlone(t, n);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Retry starts a new read; while it runs Retry is disabled and inert',
    (t) async {
      narrow(t);
      final b = SecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..fail = true;
      await open(t, b);
      expect(t.takeException(), isNull);
      final notice = find.byKey(const Key('security-load-failed'));
      await t.ensureVisible(find.text('Retry'));
      await t.pumpAndSettle();
      final before = b.checks;
      b.fail = false;
      b.held = Completer<String>();
      await t.tap(find.text('Retry'));
      await t.pump();
      expect(b.checks, before + 1);
      final button = t.widget<TextButton>(
        find.descendant(of: notice, matching: find.byType(TextButton)),
      );
      expect(
        button.onPressed,
        isNull,
        reason: 'Retry shows disabled during the read',
      );
      await t.tap(find.text('Retry'));
      await t.pump();
      expect(b.checks, before + 1, reason: 'a disabled Retry reads nothing');
      b.held!.complete(
        jsonEncode({'enabled': true, 'pending': [], 'changes': []}),
      );
      await t.pumpAndSettle();
      expect(notice, findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('offline retains the last checked switch and disables it', (
    t,
  ) async {
    final b = _ContinuitySecurityBridge()
      ..status = 'restored'
      ..clockNow = 100000;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          clock: () => 100000,
          accountOnly: true,
          navigation: 'settings/account-security',
          loginEnabled: true,
          cachedOrganizationRead: (_) async => null,
        ),
      ),
    );
    await t.pumpAndSettle();
    final row = find.widgetWithText(
      SwitchListTile,
      'Extra verification on new devices',
    );
    expect(t.widget<SwitchListTile>(row).value, isTrue);
    expect(t.widget<SwitchListTile>(row).onChanged, isNotNull);
    b.fail = true;
    b.status = 'session-paused';
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('settings-offline')), findsOneWidget);
    expect(t.widget<SwitchListTile>(row).value, isTrue);
    expect(t.widget<SwitchListTile>(row).onChanged, isNull);
    expect(find.byKey(const Key('security-refresh-failed')), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
