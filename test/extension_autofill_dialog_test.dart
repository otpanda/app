import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/extension_autofill_dialog.dart';
import 'package:otpanda_client/extension_autofill_feedback.dart';
import 'package:otpanda_client/extension_autofill_presentation.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;

import 'theme_screens_test.dart' show fonts, shot;

Widget screen(ExtensionAutofillDialog dialog, {double scale = 1}) =>
    RepaintBoundary(
      key: const Key('shot-root'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: otpandaTheme(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(body: dialog),
      ),
    );

void main() {
  testWidgets(
    'allow starts synchronously and counts only the next browser status',
    (t) async {
      final initial = Completer<ExtensionAutofillStatus>();
      final permission = Completer<String>();
      final readback = Completer<ExtensionAutofillStatus>();
      var reads = 0, requests = 0;
      await t.pumpWidget(
        screen(
          ExtensionAutofillDialog(
            readStatus: () => ++reads == 1 ? initial.future : readback.future,
            allowSites: () {
              ++requests;
              return permission.future;
            },
            revokeSites: () async => throw StateError('not used'),
          ),
        ),
      );
      await t.pump();
      final allow = find.widgetWithText(FilledButton, 'Allow autofill');
      expect(t.widget<FilledButton>(allow).onPressed, isNull);
      expect(requests, 0);
      initial.complete((total: 2, granted: 0, feedback: null));
      await t.pumpAndSettle();
      expect(find.text('0 of 2 matching sites allowed.'), findsOneWidget);
      final click = t.widget<FilledButton>(allow).onPressed!;
      click();
      expect(requests, 1, reason: 'browser request runs on the click stack');
      click();
      expect(requests, 1);
      expect(reads, 1);
      await t.pump();
      expect(t.widget<FilledButton>(allow).onPressed, isNull);
      permission.complete('granted');
      await t.pumpAndSettle();
      expect(reads, 2);
      expect(find.text('Loading website access...'), findsOneWidget);
      expect(find.textContaining('of 2 matching sites'), findsNothing);
      readback.complete((total: 2, granted: 1, feedback: null));
      await t.pumpAndSettle();
      expect(find.text('1 of 2 matching sites allowed.'), findsOneWidget);
      expect(
        find.text(AutofillFeedback.forAllow('granted').message),
        findsOneWidget,
      );
      await t.pump(autofillFeedbackFade);
      await t.pumpAndSettle();
      expect(
        find.text(AutofillFeedback.forAllow('granted').message),
        findsNothing,
      );
    },
  );

  for (final (width, scale) in [(390.0, 1.0), (320.0, 2.0)]) {
    testWidgets(
      'refresh-required feedback stays visible at $width, text scale $scale',
      (t) async {
        final capture = !kIsWeb && Platform.environment['THEME_SHOTS'] != null;
        // Measure the actual extension typography in CI as well as in
        // screenshot runs. The synthetic test font changes line wrapping.
        if (!kIsWeb) await fonts(t);
        t.view.physicalSize = Size(width, 600);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        var reads = 0;
        await t.pumpWidget(
          screen(
            ExtensionAutofillDialog(
              readStatus: () async {
                reads++;
                return (total: 2, granted: 1, feedback: null);
              },
              allowSites: () async => 'refresh',
              revokeSites: () async => 'removed',
            ),
            scale: scale,
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.text('Allow autofill'));
        await t.pumpAndSettle();
        expect(reads, 2);
        final feedback = find.text(
          AutofillFeedback.forAllow('refresh').message,
        );
        if (capture) {
          await shot(t, 'extension-autofill-refresh-${width.toInt()}');
        }
        expect(feedback.hitTestable(), findsOneWidget);
        await t.pump(autofillFeedbackFade * 2);
        expect(feedback.hitTestable(), findsOneWidget);
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'the sticky prompt can be reached by scrolling a shorter compact dialog',
    (t) async {
      if (!kIsWeb) await fonts(t);
      t.view.physicalSize = const Size(320, 520);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        screen(
          ExtensionAutofillDialog(
            readStatus: () async => (total: 2, granted: 1, feedback: null),
            allowSites: () async => 'refresh',
            revokeSites: () async => 'removed',
          ),
          scale: 2,
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Allow autofill'));
      await t.pumpAndSettle();
      final feedback = find.text(AutofillFeedback.forAllow('refresh').message);
      final scroll = find.byType(SingleChildScrollView);
      expect(feedback.hitTestable(), findsOneWidget);
      await t.drag(scroll, const Offset(0, 400));
      await t.pumpAndSettle();
      expect(feedback.hitTestable(), findsNothing);
      await t.drag(scroll, const Offset(0, -400));
      await t.pumpAndSettle();
      expect(feedback.hitTestable(), findsOneWidget);
      final text = t.getRect(feedback), viewport = t.getRect(scroll);
      expect(text.top, greaterThanOrEqualTo(viewport.top));
      expect(text.bottom, lessThanOrEqualTo(viewport.bottom));
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'retiring an old dialog prevents its late result from rereading',
    (t) async {
      final pending = Completer<String>();
      var oldReads = 0, newReads = 0;
      await t.pumpWidget(
        screen(
          ExtensionAutofillDialog(
            key: const Key('old'),
            readStatus: () async {
              oldReads++;
              return (total: 3, granted: 2, feedback: null);
            },
            allowSites: () => pending.future,
            revokeSites: () async => 'removed',
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Allow autofill'));
      await t.pumpAndSettle();
      await t.pumpWidget(
        screen(
          ExtensionAutofillDialog(
            key: const Key('new'),
            readStatus: () async {
              newReads++;
              return (total: 0, granted: 0, feedback: null);
            },
            allowSites: () async => 'none',
            revokeSites: () async => 'removed',
          ),
        ),
      );
      await t.pumpAndSettle();
      pending.complete('granted');
      await t.pumpAndSettle();
      expect(find.text('0 of 0 matching sites allowed.'), findsOneWidget);
      expect(
        find.text(AutofillFeedback.forAllow('granted').message),
        findsNothing,
      );
      expect(oldReads, 1);
      expect(newReads, 1);
      expect(t.takeException(), isNull);
    },
  );
}
