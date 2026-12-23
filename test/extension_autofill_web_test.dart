@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/extension_autofill_web.dart';

@JS('OTPandaAutofill')
external set testAutofill(JSObject? value);

void main() {
  testWidgets('web adapter invokes the JS permission request synchronously', (
    t,
  ) async {
    var checks = 0, requests = 0;
    final response = Completer<JSString>();
    final api = JSObject()
      ..setProperty(
        'status'.toJS,
        (() {
          final status = JSObject()
            ..setProperty('total'.toJS, 2.toJS)
            ..setProperty('grantedCount'.toJS, (checks++).toJS);
          return Future<JSAny?>.value(status).toJS;
        }).toJS,
      )
      ..setProperty(
        'request'.toJS,
        (() {
          requests++;
          return response.future.toJS;
        }).toJS,
      );
    testAutofill = api;
    expect(extensionAutofillAvailable, isTrue);
    addTearDown(() => testAutofill = null);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showExtensionAutofill(context),
              child: const Text('Open autofill fixture'),
            ),
          ),
        ),
      ),
    );
    Future<void> settleBrowser(String text) async {
      for (var i = 0; i < 8; i++) {
        await t.pumpAndSettle();
        if (find.text(text).evaluate().isNotEmpty) return;
        // Real JS Promise callbacks are not part of Flutter's fake clock.
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
      }
    }

    await t.tap(find.text('Open autofill fixture'));
    await settleBrowser('0 of 2 matching sites allowed.');
    expect(checks, 1);
    expect(find.text('0 of 2 matching sites allowed.'), findsOneWidget);
    expect(requests, 0);
    t
        .widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Allow autofill'),
        )
        .onPressed!();
    expect(requests, 1);
    expect(checks, 1);
    response.complete('granted'.toJS);
    await settleBrowser('1 of 2 matching sites allowed.');
    expect(find.text('1 of 2 matching sites allowed.'), findsOneWidget);
    expect(checks, 2);
    expect(requests, 1);
    await t.pumpWidget(const SizedBox());
  });
}
