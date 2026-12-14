import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:otpanda_client/local_codes_display.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/session_contract.dart';

import 'product_shell_test.dart' show FakeTransport, TestCopyHint;

void main() {
  for (final mode in [
    'scope-first',
    'deadline-first',
    'refresh-timeout',
    'fresh-copy-timeout',
    'fresh-display-after-old-expiry',
    'pending-display-after-proof-expiry',
  ]) {
    testWidgets('local code copy: $mode', (t) async {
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
      final start = t.binding.clock.now();
      int tick() => t.binding.clock.now().difference(start).inMilliseconds;
      var reads = 0;
      var scopeCurrent = true;
      final firstRead = Completer<void>(), refreshRead = Completer<void>();
      final pending = Completer<void>();
      final fresh = Completer<void>();
      final controller = ReadWorkspaceController(
        bridge: bridge,
        clock: () => 45000 + tick(),
      );
      final sample = ReceivedCode.fromJson({
        'entryId': 'entry',
        'code': '00000001',
        'receivedAt': 30000,
        'expiresAt': mode == 'fresh-display-after-old-expiry' ? 48000 : 60000,
      });
      Future<LocalDisplayResult?> read(String owner) async {
        expect(owner, 'synthetic-owner');
        final ordinal = ++reads;
        if (ordinal == 1) firstRead.complete();
        if (ordinal == 2) {
          refreshRead.complete();
          await pending.future;
        }
        if (ordinal == 3 && mode == 'fresh-copy-timeout') await fresh.future;
        final replace =
            ordinal >= 3 && mode == 'fresh-display-after-old-expiry';
        return (
          codes: [
            if (replace)
              ReceivedCode.fromJson({
                'entryId': 'entry',
                'code': '00000002',
                'receivedAt': 48000,
                'expiresAt': 60000,
              })
            else
              sample,
          ],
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
      final freshGlyphs = find.text('0000 0002');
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
                clock: () => 45000 + tick(),
                batchClock: tick,
                localWorkspaceCodes: read,
                copyHintStore: TestCopyHint()..seen = true,
                onCopyAssigned: (_) async {},
                onCopyPrivate: (_) async {},
                onSignedOut: () {},
              ),
            ),
          ),
        );
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pump(const Duration(seconds: 1));
        expect(firstRead.isCompleted, isTrue);
        await frames();
        expect(glyphs, findsOneWidget);
        var writes = 0;
        final messenger = t.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
          if (c.method == 'Clipboard.setData') writes++;
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        final published = tick();
        if (mode == 'fresh-display-after-old-expiry') {
          expect(sample.expiresAt - 45000, published + 2000);
        }
        Future<void> at(int ms) async {
          final delta = published + ms - tick();
          expect(delta, greaterThanOrEqualTo(0));
          await t.pump(Duration(milliseconds: delta));
          await frames();
          expect(tick(), published + ms);
        }

        await at(1500);
        expect(refreshRead.isCompleted, isTrue);
        expect(glyphs, findsOneWidget);
        final retry = find.text("Couldn't copy this code. Try again.");
        await t.tap(glyphs);
        await frames();
        expect(reads, 2);
        expect(retry, findsNothing);
        expect(writes, 0);

        if (mode == 'scope-first') {
          await at(1600);
          scopeCurrent = false;
          pending.complete();
          await frames();
          expect(retry, findsNothing);
          expect(glyphs, findsNothing);
          expect(reads, 2);
        } else if (mode == 'fresh-copy-timeout') {
          await at(1600);
          pending.complete();
          await frames();
          expect(reads, 3, reason: 'tap needs a distinct fresh read');
          await at(1999);
          expect(retry, findsNothing);
          expect(writes, 0);
          await at(2000);
          expect(retry, findsOneWidget);
          await at(2010);
          fresh.complete();
          await frames();
          expect(writes, 0, reason: 'late fresh read did not copy');
          expect(
            glyphs,
            findsNothing,
            reason: "late fresh read must not publish digits",
          );
          expect(reads, 3);
        } else {
          await at(1999);
          expect(glyphs, findsOneWidget);
          expect(retry, findsNothing);
          await at(2000);
          expect(
            glyphs,
            findsNothing,
            reason: 'held refresh cannot extend the original immediate proof',
          );
          expect(
            retry,
            findsOneWidget,
            reason: 'copy deadline expires while scope is still current',
          );
          expect(reads, 2);
          expect(writes, 0);
          if (mode == 'deadline-first') {
            scopeCurrent = false;
            pending.complete();
            await frames();
            expect(
              retry,
              findsOneWidget,
              reason: 'later invalidation did not cause this notice',
            );
          } else if (mode == 'pending-display-after-proof-expiry') {
            // Expire only the old proof; the same code period is still valid,
            // the scope is current, and the pending routine read has not timed out.
            await at(2200);
            expect(glyphs, findsNothing);
            expect(sample.active(45000 + tick()), isTrue);
            expect(scopeCurrent, isTrue);
            expect(pending.isCompleted, isFalse);
            expect(reads, 2);
            pending.complete();
            await frames();
            expect(
              glyphs,
              findsOneWidget,
              reason:
                  'the existing routine read may publish a new display proof',
            );
            expect(
              reads,
              2,
              reason: 'the expired tap cannot initiate a fresh copy read',
            );
            expect(writes, 0);
          } else {
            await at(3499);
            expect(reads, 2);
            await at(3500);
            expect(reads, 2);
            expect(glyphs, findsNothing);
            expect(pending.isCompleted, isFalse);
            // The failed refresh imposes backoff until +6500ms. Reach a
            // periodic tick beyond it while the original I/O is still held.
            await at(7000);
            expect(
              reads,
              2,
              reason: 'UI timeout must not release the physical read guard',
            );
            pending.complete();
            await frames();
            expect(
              glyphs,
              findsNothing,
              reason: 'late refresh must not publish digits',
            );
          }
          expect(reads, 2);
          if (mode == 'fresh-display-after-old-expiry') {
            // At the next periodic tick the original physical read is now
            // settled, so a legitimately new result can paint a different code.
            await at(8000);
            expect(
              reads,
              3,
              reason: 'post-backoff periodic tick can start after release',
            );
            expect(freshGlyphs, findsOneWidget);
            expect(glyphs, findsNothing);
            expect(
              writes,
              0,
              reason: 'new display proof cannot revive the old copy tap',
            );
          }
        }
        if (mode != 'pending-display-after-proof-expiry') {
          expect(glyphs, findsNothing);
        }
        expect(
          writes,
          0,
          reason: 'negative copy must not send any clipboard write',
        );
      } finally {
        if (!pending.isCompleted) pending.complete();
        if (!fresh.isCompleted) fresh.complete();
        await t.pumpWidget(const SizedBox());
        controller.dispose();
      }
    });
  }
}
