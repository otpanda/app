import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/auth_entry.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/otp_notice.dart';

import 'browser_account_test.dart' show Bridge;

Widget entry(String status, String message, {double width = 360}) =>
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: Size(width, 800),
          textScaler: const TextScaler.linear(2),
        ),
        child: Scaffold(
          body: AuthEntry(
            bridge: Bridge(),
            status: status,
            message: message,
            busy: false,
            run: (f) => f(),
          ),
        ),
      ),
    );

class _Check implements BrowserSessionBridge, AuthEntryBridge {
  _Check(this.result);
  final String result;
  @override
  String get email => 'a@example.test';
  @override
  String get pendingLabel => 'ABC123';
  @override
  Future<String> protectionContinue(String action) async => result;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  final cases = <(String, OtpNoticeSeverity, String)>[
    ('legacy-account', OtpNoticeSeverity.info, 'earlier OTPanda account'),
    ('existing-account', OtpNoticeSeverity.info, 'Your account is ready'),
    ('logout-incomplete', OtpNoticeSeverity.warning, 'Sign-out could not be'),
    ('unsupported', OtpNoticeSeverity.info, 'Open OTPanda in your browser'),
    ('code-invalid', OtpNoticeSeverity.error, 'That code could not be'),
    ('email-invalid', OtpNoticeSeverity.error, 'Check your email address'),
    ('check-clock-or-restart', OtpNoticeSeverity.error, 'device date and time'),
    ('retry', OtpNoticeSeverity.error, 'Sign-in did not finish'),
  ];
  for (final c in cases) {
    for (final width in [320.0, 400.0]) {
      testWidgets(
        '${c.$1} at ${width.toInt()}px, 2x text: ${c.$2.name} notice',
        (t) async {
          await t.pumpWidget(entry(c.$1, '', width: width));
          await t.pumpAndSettle();
          final f = find.byKey(const ValueKey('auth-status-notice'));
          await t.scrollUntilVisible(
            f,
            200,
            scrollable: find.byType(Scrollable).first,
          );
          final n = t.widget<OtpNotice>(f);
          expect(n.severity, c.$2);
          expect(n.message, contains(c.$3));
          expect(t.takeException(), isNull);
        },
      );
    }
  }
  testWidgets('the sign-in failure message is an error notice', (t) async {
    await t.pumpWidget(entry('idle', 'Browser access expired. Sign in again.'));
    await t.pumpAndSettle();
    final n = t.widget<OtpNotice>(find.byKey(const ValueKey('auth-message')));
    expect(n.severity, OtpNoticeSeverity.error);
    expect(n.message, 'Browser access expired. Sign in again.');
    final none = entry('idle', '');
    await t.pumpWidget(none);
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('auth-message')), findsNothing);
  });

  for (final (result, severity, text) in [
    ('waiting', OtpNoticeSeverity.info, 'Waiting for approval'),
    ('retry', OtpNoticeSeverity.error, 'Could not check just now'),
  ]) {
    testWidgets('check result $result shows a ${severity.name} notice', (
      t,
    ) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AuthEntry(
              bridge: _Check(result),
              status: 'extra-verification',
              message: '',
              busy: false,
              run: (f) => f(),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final button = find.text('I approved on another device');
      await t.scrollUntilVisible(
        button,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await t.tap(button);
      await t.pumpAndSettle();
      final n = t.widget<OtpNotice>(find.byKey(const ValueKey('auth-error')));
      expect(n.severity, severity);
      expect(n.message, startsWith(text));
    });
  }
}
