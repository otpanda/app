import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/main.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/read_workspace_controller.dart';

import 'package:otpanda_client/browser_session_contract.dart'
    show RealtimeBridge;

import 'product_shell_test.dart' show FakeTransport, routes;

class Live extends FakeTransport implements RealtimeBridge {
  void Function(String)? hint;
  Live(super.routes);
  @override
  void Function() realtimeSubscribe(void Function(String) l) {
    hint = l;
    return () => hint = null;
  }
}

Future<Live> open(
  WidgetTester t, {
  required double width,
  required double scale,
  String message = '',
  bool messageIsError = true,
  bool lose = false,
}) async {
  t.view.physicalSize = Size(width, 1200);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final tr = Live(routes());
  final c = ReadWorkspaceController(bridge: tr, clock: () => 1000000);
  addTearDown(c.dispose);
  await c.refresh();
  await t.pumpWidget(
    MaterialApp(
      theme: otpandaTheme(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: ProductShell(
        controller: c,
        onCopyAssigned: (_) async {},
        onCopyPrivate: (_) async {},
        clock: () => 1000000,
        onSignedOut: () {},
        organizationMessage: message,
        organizationMessageIsError: messageIsError,
        pageReload: () async {},
      ),
    ),
  );
  await t.pumpAndSettle();
  if (lose) {
    c.tick();
    tr.hint!('connection-lost');
    await t.pump();
  }
  return tr;
}

void main() {
  for (final (width, scale) in [(320.0, 2.0), (800.0, 1.0)]) {
    for (final (isError, severity) in [
      (true, OtpNoticeSeverity.error),
      (false, OtpNoticeSeverity.info),
    ]) {
      testWidgets(
        'organization message ${severity.name} at ${width.toInt()}px, ${scale}x text',
        (t) async {
          const text =
              'Organization was not saved. Checking your saved choices automatically.';
          await open(
            t,
            width: width,
            scale: scale,
            message: text,
            messageIsError: isError,
          );
          final f = find.byKey(const Key('organization-message'));
          await t.scrollUntilVisible(
            f,
            -200,
            scrollable: find.byType(Scrollable).first,
          );
          final n = t.widget<OtpNotice>(
            find
                    .descendant(of: f, matching: find.byType(OtpNotice))
                    .evaluate()
                    .isEmpty
                ? f
                : find.descendant(of: f, matching: find.byType(OtpNotice)),
          );
          expect(n.severity, severity);
          expect(n.message, text);
          expect(t.takeException(), isNull);
        },
      );
    }
    testWidgets(
      'lost connection is an error notice with Reload at ${width.toInt()}px, ${scale}x',
      (t) async {
        await open(t, width: width, scale: scale, lose: true);
        final f = find.byKey(const Key('connection-lost'));
        await t.scrollUntilVisible(
          f,
          300,
          scrollable: find.byType(Scrollable).first,
        );
        final n = t.widget<OtpNotice>(f);
        expect(n.severity, OtpNoticeSeverity.error);
        expect(
          n.message,
          'Connection to the server was lost. Reload the page.',
        );
        expect(find.byKey(const Key('connection-reload')), findsOneWidget);
        expect(t.takeException(), isNull);
      },
    );
  }
}
