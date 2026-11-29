import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/transfer/qr_view.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/native/native_phone_requester.dart';

import 'browser_account_test.dart' show Bridge;

/// Real BrowserAccountPage composition against a bridge shaped like the web
/// one. Only the requester transport is fake; the page, AuthEntry and
/// PhoneSigninRequesterPage are the production widgets.
class PhoneBridge extends Bridge implements PhoneRequesterBridge {
  PhoneBridge({this.available = true}) {
    status = 'sign-in-required';
  }
  final bool available;
  int starts = 0, restarts = 0, claims = 0, stops = 0;
  bool failClaimAfterAdopting = false, failClaim = false;
  void Function(String, NativePhoneRequest?)? changed;
  @override
  bool get phoneAvailable => available;
  @override
  Future<NativePhoneRequest> phoneStart() async {
    starts++;
    return NativePhoneRequest(
      'abcdefghijkl',
      'otpda_${'A' * 55}',
      '482916',
      DateTime.now().millisecondsSinceEpoch + 500000,
    );
  }

  @override
  Future<void> phoneRestart() async => restarts++;
  @override
  void Function() phoneWatch(void Function(String, NativePhoneRequest?) c) {
    changed = c;
    return () {
      stops++;
      changed = null;
    };
  }

  @override
  Future<void> phoneClaim({bool remember = true}) async {
    if (status == 'restored') return;
    claims++;
    if (failClaim) {
      failClaim = false;
      throw StateError('claim refused');
    }
    status = 'restored';
    if (failClaimAfterAdopting) {
      failClaimAfterAdopting = false;
      throw StateError('lost response');
    }
  }
}

Future<void> pumpRoot(WidgetTester t, PhoneBridge b) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    MaterialApp(
      home: BrowserAccountPage(
        bridge: b,
        accountOnly: true,
        loginEnabled: true,
        clock: () => 100000,
      ),
    ),
  );
  await t.pumpAndSettle();
}

void main() {
  testWidgets('no phone button where the browser cannot keep the request', (
    t,
  ) async {
    await pumpRoot(t, PhoneBridge(available: false));
    expect(find.text('Continue with Google'), findsOneWidget);
    expect(find.text('Sign in with your phone'), findsNothing);
  });

  testWidgets(
    'signed-out root offers the button, approval claims once and refreshes the root',
    (t) async {
      final b = PhoneBridge();
      await pumpRoot(t, b);
      await t.tap(find.text('Sign in with your phone'));
      await t.pumpAndSettle();
      expect(b.starts, 1);
      // Instant QR: the request page shows the QR and one instruction, and
      // never a number even if the request object carries one.
      expect(find.text('482916'), findsNothing);
      expect(find.byType(QrView), findsOneWidget);
      expect(find.textContaining('scan this code'), findsOneWidget);
      b.changed!('approved', null);
      await t.pumpAndSettle();
      expect(b.claims, 1);
      expect(b.stops, greaterThan(0), reason: 'watch stops before adoption');
      // The requester page is gone and the root left sign-in.
      expect(find.text('Sign in with your phone'), findsNothing);
      expect(find.text('Continue with Google'), findsNothing);
    },
  );

  testWidgets(
    'refused claim offers a retry; a retry after adoption never claims twice',
    (t) async {
      final b = PhoneBridge()..failClaim = true;
      await pumpRoot(t, b);
      await t.tap(find.text('Sign in with your phone'));
      await t.pumpAndSettle();
      b.changed!('approved', null);
      await t.pumpAndSettle();
      expect(find.text('Try again'), findsOneWidget);
      expect(b.status, 'sign-in-required');
      b.failClaimAfterAdopting = true;
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(b.claims, 2);
      expect(find.text('Try again'), findsOneWidget);
      expect(b.status, 'restored');
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(b.claims, 2, reason: 'session already adopted, no second claim');
      expect(find.text('Sign in with your phone'), findsNothing);
    },
  );
}
