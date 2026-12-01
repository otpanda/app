import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/auth_entry.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/client_second_factor_pending.dart';

import 'client_second_factor_pending_test.dart' as c show Fake, Live;

class _Pending implements BrowserSessionBridge, AuthEntryBridge {
  @override
  String get email => 'a@example.test';
  @override
  String get pendingLabel => '47';
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  testWidgets('login screen number is huge, centered and above the buttons', (
    t,
  ) async {
    t.view.physicalSize = const Size(360, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AuthEntry(
            bridge: _Pending(),
            status: 'extra-verification',
            message: '',
            busy: false,
            run: (f) => f(),
          ),
        ),
      ),
    );
    await t.pump();
    final num = find.byKey(const ValueKey('pending-number'));
    expect(num, findsOneWidget);
    expect(t.widget<Text>(num).data, '47');
    expect(t.widget<Text>(num).style!.fontSize, greaterThanOrEqualTo(72));
    expect(
      t.getCenter(num).dx,
      closeTo(t.view.physicalSize.width / 2, 1),
      reason: 'centered on screen',
    );
    expect(
      t.getBottomLeft(num).dy,
      lessThan(t.getTopLeft(find.text('I approved on another device')).dy),
    );
    expect(t.takeException(), isNull);
  });

  testWidgets('approval screen numbers are centered and large', (t) async {
    t.view.physicalSize = const Size(360, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClientSecondFactorPending(approver: c.Fake(), realtime: c.Live()),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('card-approve')));
    await t.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    final mid = t.getCenter(dialog).dx;
    final xs = [
      for (final n in ['11', '22', '33'])
        t.getCenter(find.byKey(ValueKey('choice-$n'))),
    ];
    for (final n in ['11', '22', '33']) {
      final f = find.byKey(ValueKey('choice-$n'));
      expect(t.getSize(f).height, greaterThanOrEqualTo(72));
      final text = t.widget<Text>(
        find.descendant(of: f, matching: find.text(n)),
      );
      final size =
          text.style?.fontSize ??
          DefaultTextStyle.of(t.element(find.text(n))).style.fontSize;
      expect(size, greaterThanOrEqualTo(30));
    }
    final left = t.getTopLeft(find.byKey(const ValueKey('choice-11'))).dx;
    final right = t.getTopRight(find.byKey(const ValueKey('choice-33'))).dx;
    expect((left + right) / 2, closeTo(mid, 2), reason: 'row is centered');
    expect(xs.length, 3);
    expect(t.takeException(), isNull);
  });
}
