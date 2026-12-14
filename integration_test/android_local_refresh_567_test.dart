// Branch-only #567 qualification on a disposable Android emulator. This
// renders the real Codes shell and reads the real Android clipboard. Only the
// native display callback, clock and authenticated transport are synthetic.
import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:otpanda_client/local_codes_display.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/session_contract.dart';

import '../test/product_shell_test.dart' show FakeTransport, TestCopyHint;

Future<void> capture(WidgetTester t, GlobalKey key, String name) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: 1);
  try {
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    expect(png.lengthInBytes, greaterThan(2000));
    final encoded = base64Encode(
      png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
    const size = 800;
    final parts = (encoded.length / size).ceil();
    for (var i = 0; i < parts; i++) {
      debugPrint(
        'SHOTPART:$name:$i:$parts:${encoded.substring(i * size, ((i + 1) * size).clamp(0, encoded.length))}',
      );
    }
  } finally {
    image.dispose();
  }
}

const _focusProbe = MethodChannel('otpanda/fixture567');

Future<bool> _nativeWindowHasFocus() async =>
    await _focusProbe
        .invokeMethod<bool>('hasFocus')
        .timeout(const Duration(seconds: 2)) ??
    false;

Future<void> _clipboardPreflight(WidgetTester t, String sentinel) async {
  await t.pumpWidget(const SizedBox());
  final expires = DateTime.now().add(const Duration(seconds: 10));
  while (!await _nativeWindowHasFocus()) {
    if (!DateTime.now().isBefore(expires)) {
      fail(
        'HARNESS FOCUS: Android app window did not gain focus; park clipboard qualification',
      );
    }
    await t.pump(const Duration(milliseconds: 200));
  }
  await Clipboard.setData(ClipboardData(text: sentinel))
      .timeout(const Duration(seconds: 2));
  final value = await Clipboard.getData('text/plain')
      .timeout(const Duration(seconds: 2));
  expect(
    value?.text,
    sentinel,
    reason: 'HARNESS BASELINE: focused Android clipboard sentinel did not round-trip; park clipboard qualification',
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  var clipboardUnavailable = false;
  for (final outcome in [
    'render-only',
    'success',
    'deadline',
    'timeout',
    'scope',
    'copy-timeout',
  ]) {
    testWidgets('synthetic Android local refresh / $outcome', (t) async {
      const sentinel = 'otpanda-567-synthetic-no-copy';
      final rendering = outcome == 'render-only';
      if (!rendering) {
        if (clipboardUnavailable) {
          markTestSkipped(
            'Clipboard qualification parked after failed native preflight',
          );
          return;
        }
        try {
          await _clipboardPreflight(t, sentinel);
        } catch (_) {
          clipboardUnavailable = true;
          rethrow;
        }
      }
      Future<void> clipboardIs(String expected) async {
        final value = await Clipboard.getData('text/plain')
            .timeout(const Duration(seconds: 2));
        if (value?.text == null && !await _nativeWindowHasFocus()) {
          clipboardUnavailable = true;
          fail('HARNESS FOCUS: Android window lost focus at clipboard check');
        }
        expect(value?.text, expected);
      }

      SessionResponse ok(Object body) => SessionResponse(200, jsonEncode(body));
      final bridge = FakeTransport({
        '/v1/manage/session': ok({
          'ownerId': 'synthetic-owner',
          'expiresAt': 999999,
        }),
        '/v1/manage/entries': ok({
          'entries': [
            {
              'entry_id': 'entry',
              'label': 'Fixture mail',
              'service_id': 'custom-totp',
              'capabilities': {'manage': true},
            },
          ],
        }),
        '/v1/manage/active-codes': ok({'records': []}),
        '/v1/manage/sources': ok({'sources': []}),
        '/v1/manage/unassigned': ok({'records': []}),
      });
      var tick = 0, reads = 0;
      var scopeCurrent = true;
      final firstRead = Completer<void>(), refreshRead = Completer<void>();
      final copyRead = Completer<void>();
      final pending = Completer<void>(), afterTap = Completer<void>();
      final controller = ReadWorkspaceController(
        bridge: bridge,
        clock: () => 45000 + tick,
      );
      final sample = ReceivedCode.fromJson({
        'entryId': 'entry',
        'code': '00000001',
        'receivedAt': 30000,
        'expiresAt': 60000,
      });
      Future<LocalDisplayResult?> read(String owner) async {
        expect(owner, 'synthetic-owner');
        final ordinal = ++reads;
        if (ordinal == 1) firstRead.complete();
        if (ordinal == 2) {
          refreshRead.complete();
          await pending.future;
        }
        if (ordinal == 3) {
          copyRead.complete();
          await afterTap.future;
        }
        return (
          codes: [sample],
          routing: {'entry': 8},
          current: () => scopeCurrent,
        );
      }

      await controller.refresh();
      expect(
        controller.hasLoaded,
        isTrue,
        reason: 'synthetic workspace must hydrate',
      );
      expect(controller.signedIn, isTrue);
      expect(controller.suspended, isFalse);
      expect(controller.store.ownerId, 'synthetic-owner');
      expect(controller.store.entries.single.totp, isTrue);
      final key = GlobalKey();
      final glyphs = find.text('0000 0001');
      Future<void> frames() async {
        await t.pump();
        await t.pump();
      }

      try {
        await t.pumpWidget(
          MaterialApp(
            theme: otpandaTheme(),
            home: RepaintBoundary(
              key: key,
              child: ProductShell(
                controller: controller,
                clock: () => 45000 + tick,
                batchClock: () => tick,
                localWorkspaceCodes: read,
                copyHintStore: TestCopyHint()..seen = true,
                onCopyAssigned: (_) async {},
                onCopyPrivate: (_) async {},
                onSignedOut: () {},
              ),
            ),
          ),
        );
        // Integration tests use real timers. A single pump is not a virtual
        // advance. Deliver the intended synthetic foreground state, then wait
        // on the actual callback rather than assuming the timer has fired.
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        expect(t.binding.lifecycleState, AppLifecycleState.resumed);
        await firstRead.future.timeout(const Duration(seconds: 4));
        await frames();
        expect(reads, 1);
        expect(glyphs, findsOneWidget);
        final proofPublishedAt = tick;
        tick = proofPublishedAt + 1500;
        await refreshRead.future.timeout(const Duration(seconds: 4));
        await frames();
        expect(reads, 2);
        expect(glyphs, findsOneWidget);
        if (rendering) {
          await capture(t, key, 'render-pending');
          tick = proofPublishedAt + 2000;
          await t.pump(const Duration(milliseconds: 500));
          await frames();
          expect(glyphs, findsNothing);
          await capture(t, key, 'render-expired');
          return;
        }
        // No screenshot or serialization anywhere in the copy scenarios.
        await t.tap(glyphs);
        await frames();
        expect(reads, 2);
        await clipboardIs(sentinel);
        if (outcome == 'success' || outcome == 'copy-timeout') {
          pending.complete();
          await copyRead.future.timeout(const Duration(milliseconds: 520));
          await frames();
          expect(
            reads,
            3,
            reason: 'copy must issue its own read after the pending one',
          );
          await clipboardIs(sentinel);
          if (outcome == 'copy-timeout') {
            tick = proofPublishedAt + 2000;
            await t.pump(const Duration(milliseconds: 500));
            await frames();
            expect(glyphs, findsNothing);
            expect(
              find.text("Couldn't copy this code. Try again."),
              findsOneWidget,
            );
            await clipboardIs(sentinel);
            afterTap.complete();
            await frames();
            expect(reads, 3);
            await clipboardIs(sentinel);
          } else {
            afterTap.complete();
            await frames();
            await clipboardIs('00000001');
            expect(find.text('Copied'), findsOneWidget);
          }
        } else {
          if (outcome == 'scope') scopeCurrent = false;
          if (outcome != 'scope') {
            tick = proofPublishedAt + 2000;
            await t.pump(const Duration(milliseconds: 500));
            await frames();
            expect(glyphs, findsNothing);
            await clipboardIs(sentinel);
          }
          if (outcome == 'timeout') {
            tick = proofPublishedAt + 3500;
            await t.pump(const Duration(milliseconds: 1500));
            await frames();
            expect(
              reads,
              2,
              reason: 'timed out UI cannot release physical-read guard',
            );
          }
          pending.complete();
          await frames();
          expect(
            reads,
            2,
            reason: 'the expired or invalid tap never issued a copy read',
          );
          expect(glyphs, outcome == 'deadline' ? findsOneWidget : findsNothing);
          await clipboardIs(sentinel);
          if (outcome == 'scope') {
            expect(
              find.text("Couldn't copy this code. Try again."),
              findsNothing,
            );
          }
        }
      } finally {
        if (!pending.isCompleted) pending.complete();
        if (!afterTap.isCompleted) afterTap.complete();
        await t.pumpWidget(const SizedBox());
        controller.dispose();
        if (!rendering && !clipboardUnavailable) {
          await Clipboard.setData(const ClipboardData(text: ''));
        }
      }
    });
  }
}
