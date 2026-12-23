import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/lost_access_page.dart';

import 'recovery_ui_test.dart' show FakeRecovery, st;

class HeldCompletion extends FakeRecovery {
  HeldCompletion() : super(st());
  final response = Completer<void>();
  int completionRequests = 0;
  @override
  Future<void> emailRecoveryComplete(String email, String code) async {
    completionRequests++;
    await response.future;
  }
}

Future<void> finish(WidgetTester t) async {
  await t.enterText(find.byType(TextField), 'synthetic@example.test');
  await t.tap(find.text('Send code'));
  await t.pumpAndSettle();
  await t.enterText(find.byType(TextField), 'ABCDEFGH');
  await t.tap(find.text('Create new passkey'));
  await t.pump();
}

void main() {
  testWidgets(
    'a same-page recovery completion remains visible after resuming',
    (t) async {
      final b = HeldCompletion();
      await t.pumpWidget(
        MaterialApp(
          home: LostAccessPage(
            bridge: b,
            initialStage: LostAccessStage.finishEmail,
          ),
        ),
      );
      await finish(t);
      expect(b.completionRequests, 1);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      b.response.complete();
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(b.completionRequests, 1);
      expect(find.text('Recovery finished'), findsOneWidget);
      expect(find.textContaining('Sign in with it now'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a new recovery bridge never receives the former bridge completion',
    (t) async {
      final old = HeldCompletion(), next = HeldCompletion();
      Widget app(HeldCompletion b) => MaterialApp(
        home: LostAccessPage(
          bridge: b,
          initialStage: LostAccessStage.finishEmail,
        ),
      );
      await t.pumpWidget(app(old));
      await finish(t);
      expect(old.completionRequests, 1);
      await t.pumpWidget(app(next));
      old.response.complete();
      await t.pumpAndSettle();
      expect(old.completionRequests, 1);
      expect(next.completionRequests, 0);
      expect(find.text('Recovery finished'), findsNothing);
      expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      await t.pumpWidget(const SizedBox());
    },
  );
}
