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

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final outcome in [
    'success',
    'deadline',
    'timeout',
    'scope',
    'copy-timeout',
  ]) {
    testWidgets('synthetic Android local refresh / $outcome', (t) async {
      const sentinel = 'otpanda-567-synthetic-no-copy';
      await Clipboard.setData(const ClipboardData(text: sentinel));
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
        await capture(t, key, '$outcome-pending');
        await t.tap(glyphs);
        await frames();
        expect(reads, 2);
        expect((await Clipboard.getData('text/plain'))?.text, sentinel);
        if (outcome == 'success' || outcome == 'copy-timeout') {
          pending.complete();
          await copyRead.future.timeout(const Duration(milliseconds: 520));
          await frames();
          expect(
            reads,
            3,
            reason: 'copy must issue its own read after the pending one',
          );
          expect((await Clipboard.getData('text/plain'))?.text, sentinel);
          if (outcome == 'copy-timeout') {
            tick = proofPublishedAt + 2000;
            await t.pump(const Duration(milliseconds: 500));
            await frames();
            expect(glyphs, findsNothing);
            expect(
              find.text("Couldn't copy this code. Try again."),
              findsOneWidget,
            );
            expect((await Clipboard.getData('text/plain'))?.text, sentinel);
            await capture(t, key, 'copy-timeout-cleared');
            afterTap.complete();
            await frames();
            expect(reads, 3);
            expect((await Clipboard.getData('text/plain'))?.text, sentinel);
          } else {
            afterTap.complete();
            await frames();
            expect((await Clipboard.getData('text/plain'))?.text, '00000001');
            expect(find.text('Copied'), findsOneWidget);
            await capture(t, key, 'success-copied');
          }
        } else {
          if (outcome == 'scope') scopeCurrent = false;
          if (outcome != 'scope') {
            tick = proofPublishedAt + 2000;
            await t.pump(const Duration(milliseconds: 500));
            await frames();
            expect(glyphs, findsNothing);
            expect((await Clipboard.getData('text/plain'))?.text, sentinel);
            await capture(t, key, '$outcome-cleared');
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
          expect((await Clipboard.getData('text/plain'))?.text, sentinel);
          if (outcome == 'deadline') {
            await capture(t, key, 'deadline-new-proof-no-copy');
          }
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
        await Clipboard.setData(const ClipboardData(text: ''));
      }
    });
  }
}
