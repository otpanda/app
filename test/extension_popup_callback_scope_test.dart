import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/extension_popup.dart';

import 'extension_popup_isolation_test.dart' show IdentityBridge;

final class HeldSignIn extends IdentityBridge {
  HeldSignIn() {
    state = 'idle';
  }
  final gate = Completer<void>();
  int calls = 0;
  @override
  Future<void> start(String mode) async {
    calls++;
    await gate.future;
    await super.start(mode);
  }
}

void main() {
  testWidgets(
    'stale duplicate popup sign-in is ignored both while starting and after success',
    (t) async {
      final b = HeldSignIn();
      await t.pumpWidget(
        MaterialApp(
          home: ExtensionPopupView(bridge: b, clock: () => b.now),
        ),
      );
      await t.pumpAndSettle();
      final signIn = t
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Sign in'))
          .onPressed!;
      signIn();
      signIn();
      await t.pump();
      expect(b.calls, 1);
      b.gate.complete();
      await t.pumpAndSettle();
      expect(find.text('222222'), findsOneWidget);
      signIn();
      await t.pump();
      expect(b.calls, 1);
      await t.pumpWidget(const SizedBox());
    },
  );
}
