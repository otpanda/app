import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/extension_autofill_feedback.dart';
import 'package:otpanda_client/otp_notice.dart';

Widget dialog(AutofillFeedback f, {VoidCallback? onDismiss}) => MaterialApp(
  home: Scaffold(
    body: AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      title: const Text('Automatic code autofill'),
      content: SizedBox(
        width: 320,
        child: SingleChildScrollView(
          child: AutofillFeedbackNotice(
            feedback: f,
            onDismiss: onDismiss ?? () {},
          ),
        ),
      ),
    ),
  ),
);

void main() {
  group('severity follows what happened', () {
    test('browser answers to the permission request', () {
      AutofillFeedback a(String r) => AutofillFeedback.forAllow(r);
      expect(a('granted').severity, OtpNoticeSeverity.success);
      expect(a('declined').severity, OtpNoticeSeverity.info);
      expect(a('none').severity, OtpNoticeSeverity.info);
      expect(a('needs-gesture').severity, OtpNoticeSeverity.warning);
      expect(a('refresh').severity, OtpNoticeSeverity.warning);
      expect(a('boom').severity, OtpNoticeSeverity.error);
      expect(a('boom').message, AutofillFeedback.changeFailed.message);
    });

    test('removing access', () {
      for (final ok in [true, 'removed', 'none']) {
        expect(AutofillFeedback.forRevoke(ok), same(AutofillFeedback.removed));
      }
      for (final bad in [false, null, 'denied', 0]) {
        expect(
          AutofillFeedback.forRevoke(bad),
          same(AutofillFeedback.removeFailed),
        );
      }
      expect(AutofillFeedback.removed.severity, OtpNoticeSeverity.success);
      expect(AutofillFeedback.removeFailed.severity, OtpNoticeSeverity.error);
    });

    test('load problems are errors, truncation is information', () {
      expect(AutofillFeedback.loadFailed.severity, OtpNoticeSeverity.error);
      expect(AutofillFeedback.unavailable.severity, OtpNoticeSeverity.error);
      final t = AutofillFeedback.truncated(500, 812);
      expect(t.severity, OtpNoticeSeverity.info);
      expect(t.message, 'Showing the first 500 of 812 matching sites.');
    });

    test('wording is unchanged', () {
      expect(
        AutofillFeedback.forAllow('granted').message,
        'Autofill is on for the sites you allowed.',
      );
      expect(
        AutofillFeedback.forAllow('declined').message,
        'No new website access was allowed.',
      );
      expect(
        AutofillFeedback.forAllow('none').message,
        'No matching saved sites yet.',
      );
      expect(
        AutofillFeedback.forAllow('refresh').message,
        'Refresh, then press Allow autofill again.',
      );
      expect(
        AutofillFeedback.removed.message,
        'Autofill website access is off.',
      );
    });

    test('only failures and prompts are sticky', () {
      expect(AutofillFeedback.changeFailed.sticky, isTrue);
      expect(AutofillFeedback.forAllow('refresh').sticky, isTrue);
      expect(AutofillFeedback.forAllow('granted').sticky, isFalse);
      expect(AutofillFeedback.removed.sticky, isFalse);
      expect(AutofillFeedback.truncated(1, 2).sticky, isFalse);
    });
  });

  testWidgets('shows the shared notice with severity icon and dismiss', (
    t,
  ) async {
    for (final f in [
      AutofillFeedback.loadFailed,
      AutofillFeedback.forAllow('granted'),
      AutofillFeedback.forAllow('refresh'),
      AutofillFeedback.forAllow('declined'),
    ]) {
      var dismissed = 0;
      await t.pumpWidget(dialog(f, onDismiss: () => dismissed++));
      final notice = t.widget<OtpNotice>(find.byType(OtpNotice));
      expect(notice.severity, f.severity);
      expect(find.text(f.message), findsOneWidget);
      expect(find.byIcon(OtpNotice.iconFor(f.severity)), findsOneWidget);
      // Every line can be closed by hand; only sticky ones never fade.
      expect(notice.dismiss, isNot(OtpNoticeDismiss.persistent));
      expect(
        resolveDismiss(f.severity, notice.dismiss) == OtpNoticeDismiss.manual,
        f.sticky,
      );
      await t.tap(find.byTooltip('Dismiss'));
      expect(dismissed, 1);
    }
  });

  testWidgets('longest messages fit a 320px dialog at 2x text', (t) async {
    t.view.physicalSize = const Size(320, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    for (final f in [
      AutofillFeedback.changeFailed,
      AutofillFeedback.truncated(500, 12345),
      AutofillFeedback.forAllow('granted'),
    ]) {
      await t.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2),
          ),
          child: dialog(f),
        ),
      );
      await t.pump();
      expect(t.takeException(), isNull);
      final box = t.getRect(find.byType(OtpNotice));
      expect(box.left, greaterThanOrEqualTo(0));
      expect(box.right, lessThanOrEqualTo(320));
    }
  });
}
