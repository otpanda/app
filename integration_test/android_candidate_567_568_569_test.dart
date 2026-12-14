// Branch-only #567 qualification on a disposable Android emulator. This
// renders the real Codes shell and reads the real Android clipboard. Only the
// native display callback, clock and authenticated transport are synthetic.
import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/main_page_batch.dart';
import 'package:otpanda_client/local_codes_display.dart';
import 'package:otpanda_client/refresh_bar.dart';
import 'package:otpanda_client/totp_batch_contract.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/session_contract.dart';

import '../test/browser_account_test.dart' show Bridge, readingOrder;
import '../test/main_page_batch_test.dart' show RttBridge;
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
      debugPrintSynchronously(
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
    value?.text == sentinel,
    isTrue,
    reason: 'HARNESS BASELINE: focused Android clipboard sentinel did not round-trip; park clipboard qualification',
  );
}

/// Observe only, then pass the original bytes and reply through unchanged.
/// The Flutter engine still performs the real clipboard write and readback.
Future<void> _diagnoseSuccessfulCopy(
  WidgetTester t,
  Future<void> Function() runSingleTap,
  Future<void> Function(String expected) clipboardIs,
) async {
  final messenger = t.binding.defaultBinaryMessenger;
  final prior = messenger.allMessagesHandler;
  var sendsStarted = 0, repliesSucceeded = 0, repliesFailed = 0;
  var missingReplyFutures = 0, syncSendErrors = 0, pendingReplies = 0;
  const noResult = 'none';
  var ui = noResult;
  final watch = Stopwatch()..start();
  int? startedAt, finishedAt;
  messenger.allMessagesHandler = (channel, handler, data) {
    final call = channel == SystemChannels.platform.name && data != null
        ? SystemChannels.platform.codec.decodeMethodCall(data)
        : null;
    final observe = call?.method == 'Clipboard.setData';
    if (observe) {
      sendsStarted++;
      startedAt = watch.elapsedMilliseconds;
    }
    Future<ByteData?>? raw;
    try {
      raw = prior != null
          ? prior(channel, handler, data)
          : handler != null
          ? handler(data)
          : messenger.delegate.send(channel, data);
    } catch (_) {
      if (observe) {
        syncSendErrors++;
        finishedAt = watch.elapsedMilliseconds;
      }
      rethrow;
    }
    if (!observe) return raw;
    if (raw == null) {
      missingReplyFutures++;
      finishedAt = watch.elapsedMilliseconds;
      return null;
    }
    pendingReplies++;
    return raw.then(
      (reply) {
        pendingReplies--;
        try {
          if (reply == null) {
            repliesFailed++;
          } else {
            SystemChannels.platform.codec.decodeEnvelope(reply);
            repliesSucceeded++;
          }
        } catch (_) {
          repliesFailed++;
        }
        finishedAt = watch.elapsedMilliseconds;
        return reply;
      },
      onError: (Object error, StackTrace stack) {
        pendingReplies--;
        repliesFailed++;
        finishedAt = watch.elapsedMilliseconds;
        Error.throwWithStackTrace(error, stack);
      },
    );
  };
  try {
    // Observe only. No second tap and no changes to the injected code clock
    // or to the product's proof timer while waiting for an outcome.
    await runSingleTap();
    final deadline = DateTime.now().add(const Duration(milliseconds: 750));
    final copied = find.text('Copied');
    final retry = find.text("Couldn't copy this code. Try again.");
    do {
      await t.pump(const Duration(milliseconds: 25));
      if (copied.evaluate().isNotEmpty) {
        ui = 'copied';
      } else if (retry.evaluate().isNotEmpty) {
        ui = 'retry';
      }
    } while (ui == noResult && DateTime.now().isBefore(deadline));
    await clipboardIs('00000001');
    expect(copied, findsOneWidget);
  } finally {
    // Keep evidence even when an early assertion throws; never log values.
    debugPrint(
      'COPY567_DIAG sendsStarted=$sendsStarted pendingReplies=$pendingReplies missingReplyFutures=$missingReplyFutures syncSendErrors=$syncSendErrors repliesSucceeded=$repliesSucceeded repliesFailed=$repliesFailed writeStartMs=$startedAt writeEndMs=$finishedAt ui=$ui',
    );
    messenger.allMessagesHandler = prior;
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  registerCandidateLayoutAndPins();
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
      final realTime = outcome != 'success';
      if (realTime) {
        final previous = binding.framePolicy;
        binding.framePolicy =
            LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
        addTearDown(() => binding.framePolicy = previous);
      }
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
        expect(
          value?.text == expected,
          isTrue,
          reason: 'Synthetic clipboard did not match the required state',
        );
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
      final advancing = Stopwatch()..start();
      int displayTick() => realTime ? advancing.elapsedMilliseconds : tick;
      int? firstRequestAt, refreshStartedAt;
      const renderProofMs = 2000;
      const frameAllowanceMs = 120;
      var scopeCurrent = true;
      final firstRead = Completer<void>(), refreshRead = Completer<void>();
      final copyRead = Completer<void>();
      final pending = Completer<void>(), afterTap = Completer<void>();
      final freshLatency = Stopwatch();
      final controller = ReadWorkspaceController(
        bridge: bridge,
        clock: () => 45000 + displayTick(),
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
        if (ordinal == 1) {
          firstRequestAt = displayTick();
          firstRead.complete();
        }
        if (ordinal == 2) {
          refreshStartedAt = displayTick();
          refreshRead.complete();
          await pending.future;
        }
        if (ordinal == 3) {
          freshLatency.start();
          copyRead.complete();
          if (outcome != 'success') await afterTap.future;
          freshLatency.stop();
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

      final messenger = t.binding.defaultBinaryMessenger;
      final priorMessages = messenger.allMessagesHandler;
      var negativeWrites = 0;
      final negative = !rendering && outcome != 'success';
      if (negative) {
        messenger.allMessagesHandler = (channel, handler, data) {
          if (channel == SystemChannels.platform.name &&
              data != null &&
              SystemChannels.platform.codec.decodeMethodCall(data).method ==
                  'Clipboard.setData') {
            negativeWrites++;
          }
          return priorMessages != null
              ? priorMessages(channel, handler, data)
              : handler != null
              ? handler(data)
              : messenger.delegate.send(channel, data);
        };
      }
      try {
        await t.pumpWidget(
          MaterialApp(
            theme: otpandaTheme(),
            home: RepaintBoundary(
              key: key,
              child: ProductShell(
                controller: controller,
                clock: () => 45000 + displayTick(),
                batchClock: displayTick,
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
        if (realTime) {
          // Do not widen the proof publication bracket by demanding two
          // test-driven frames. Observe the first natural frame instead.
          final firstFrameLimit = firstRequestAt! + 150;
          while (glyphs.evaluate().isEmpty && displayTick() < firstFrameLimit) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        } else {
          await frames();
        }
        expect(reads, 1);
        expect(glyphs, findsOneWidget);
        final firstVisibleAt = displayTick();
        final proofPublishedAt = tick;
        if (!realTime) tick = proofPublishedAt + 1500;
        await refreshRead.future.timeout(const Duration(seconds: 4));
        await frames();
        expect(reads, 2);
        expect(glyphs, findsOneWidget);
        final earliest = (firstRequestAt ?? 0) + renderProofMs;
        final latest = firstVisibleAt + renderProofMs;
        Future<void> observeAt(
          int notBefore,
          bool Function() ready,
          String stage,
        ) async {
          final limit = notBefore + frameAllowanceMs;
          var observed = displayTick();
          while (observed < notBefore || (!ready() && observed < limit)) {
            await Future<void>.delayed(const Duration(milliseconds: 8));
            observed = displayTick();
          }
          debugPrintSynchronously(
            'EXPIRY567 case=$outcome stage=$stage '
            'observed=$observed earliest=$earliest latest=$latest limit=$limit '
            'visible=${glyphs.evaluate().isNotEmpty} reads=$reads '
            'replyHeld=${!pending.isCompleted} copyHeld=${!afterTap.isCompleted}',
          );
          expect(ready(), isTrue, reason: 'required state missing at $stage');
          expect(
            observed,
            lessThanOrEqualTo(limit),
            reason: 'late observation at $stage does not qualify',
          );
        }

        bool cleared() => glyphs.evaluate().isEmpty;
        if (realTime) {
          expect(
            latest - earliest,
            lessThanOrEqualTo(150),
            reason: 'fixture must locate the first proof within 150ms',
          );
          if (rendering) await capture(t, key, 'render-pending');
          final beforeAt = displayTick();
          debugPrintSynchronously(
            'EXPIRY567 case=$outcome firstRequest=$firstRequestAt '
            'firstVisible=$firstVisibleAt refresh=$refreshStartedAt before=$beforeAt '
            'earliest=$earliest latest=$latest',
          );
          expect(
            beforeAt,
            lessThan(earliest),
            reason: 'digits must be observed before expiry',
          );
          expect(glyphs, findsOneWidget);
          if (rendering) {
            await observeAt(latest, cleared, 'proof-expiry');
            expect(reads, 2);
            expect(pending.isCompleted, isFalse);
            await capture(t, key, 'render-expired');
            return;
          }
        }
        // No screenshot or serialization anywhere in the copy scenarios.
        if (outcome == 'success') {
          await _diagnoseSuccessfulCopy(t, () async {
            await t.tap(glyphs);
            await frames();
            expect(reads, 2);
            await clipboardIs(sentinel);
            pending.complete();
            await copyRead.future.timeout(const Duration(milliseconds: 520));
            expect(
              reads,
              3,
              reason: 'copy must issue its own read after the pending one',
            );
            // The callback returned its result without a test-side gate. The
            // separate copy-timeout case still checks the sentinel while this
            // same read is held and proves the late result cannot write.
            debugPrint(
              'COPY567_READ freshCallbackMs=${freshLatency.elapsedMilliseconds}',
            );
          }, clipboardIs);
          return;
        }
        await t.tap(glyphs);
        await frames();
        expect(reads, 2);
        await clipboardIs(sentinel);
        if (outcome == 'copy-timeout') {
          pending.complete();
          await copyRead.future.timeout(const Duration(milliseconds: 520));
          await frames();
          expect(
            reads,
            3,
            reason: 'copy must issue its own read after the pending one',
          );
          await clipboardIs(sentinel);
          await observeAt(
            latest,
            () =>
                cleared() &&
                find
                    .text("Couldn't copy this code. Try again.")
                    .evaluate()
                    .isNotEmpty,
            'fresh-copy-timeout',
          );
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
          if (outcome == 'scope') scopeCurrent = false;
          if (outcome != 'scope') {
            await observeAt(latest, cleared, 'proof-expiry');
            await clipboardIs(sentinel);
          }
          if (outcome == 'timeout') {
            await observeAt(
              refreshStartedAt! + 2000,
              cleared,
              'held-refresh-timeout',
            );
            expect(pending.isCompleted, isFalse);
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
        if (negative) messenger.allMessagesHandler = priorMessages;
        if (!rendering && !clipboardUnavailable) {
          await Clipboard.setData(const ClipboardData(text: ''));
        }
        if (negative) {
          debugPrintSynchronously(
            'EXPIRY567 case=$outcome clipboardWrites=$negativeWrites',
          );
          expect(
            negativeWrites,
            0,
            reason: 'negative copy must not issue a clipboard write',
          );
        }
      }
    });
  }
}

class _CandidateOrganizationFixture extends Bridge
    implements SessionContinuityBridge {
  @override
  Future<void> maintain() async {}
  @override
  int get accessExpiresAt => 999999;
}

void registerCandidateLayoutAndPins() {
  testWidgets('code, ordinary dashes and boundary loading keep tile bounds', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 850);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    var mono = 0;
    final bridge = RttBridge(
      {
        '/v1/manage/session': const SessionResponse(
          200,
          '{"ownerId":"owner","expiresAt":9999999}',
        ),
        '/v1/manage/entries': SessionResponse(
          200,
          jsonEncode({
            'entries': [
              {
                'entry_id': 'a',
                'label': 'Example',
                'service_id': 'custom-totp',
                'capabilities': {'manage': true},
              },
              {
                'entry_id': 'b',
                'label': 'Next tile',
                'capabilities': {'manage': true},
              },
            ],
          }),
        ),
        '/v1/manage/active-codes': const SessionResponse(200, '{"records":[]}'),
        '/v1/manage/sources': const SessionResponse(200, '{"sources":[]}'),
        '/v1/manage/unassigned': const SessionResponse(200, '{"records":[]}'),
      },
      (ms) => mono += ms,
      6000,
    )..serverNow = () => 45000 + mono;
    final controller = ReadWorkspaceController(
      bridge: bridge,
      clock: () => 45000 + mono,
    );
    final slot = MainPageBatchSlot();
    addTearDown(controller.dispose);
    addTearDown(slot.dispose);
    await controller.refresh();
    final root = GlobalKey();
    await t.pumpWidget(
      RepaintBoundary(
        key: root,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: otpandaTheme(),
          home: ProductShell(
            controller: controller,
            batchClock: () => mono,
            batchSlot: slot,
            copyHintStore: TestCopyHint()..seen = true,
            clock: () => 45000 + mono,
            onCopyAssigned: (_) async {},
            onCopyPrivate: (_) async {},
            onSignedOut: () {},
            batchPolicy: const BatchPolicy(
              maxEntries: 1,
              maxTotalCodes: 32,
              minPeriodSeconds: 20,
              maxPeriodSeconds: 86400,
              maxWindowSeconds: 600,
              minRemainingMs: 1,
            ),
          ),
        ),
      ),
    );
    Future<void> shot(String state) => capture(t, root, 'layout-$state');

    Rect card(String title) => t.getRect(
      find.ancestor(of: find.text(title), matching: find.byType(Card)).first,
    );
    final dashes = card('Example');
    final lower = card('Next tile');
    expect(find.byType(RefreshBar), findsNothing);
    expect(
      find.byWidgetPredicate(
        (w) => w is Text && w.semanticsLabel == 'No active code',
      ),
      findsWidgets,
    );
    await shot('dashes');
    await t.pump();
    await t.pump(const Duration(milliseconds: 10));
    expect(find.byType(RefreshBar), findsOneWidget);
    expect(card('Example'), dashes);
    expect(card('Next tile'), lower);
    await shot('code');
    mono = 14500;
    await t.pump(const Duration(seconds: 1));
    expect(
      find.byWidgetPredicate(
        (w) => w is Text && w.semanticsLabel == 'Updating code',
      ),
      findsOneWidget,
    );
    expect(find.byType(RefreshBar), findsNothing);
    expect(card('Example'), dashes);
    expect(card('Next tile'), lower);
    await shot('loading');
    debugPrint('ANDROID_TILE_BOUNDS Example=$dashes Next=$lower');
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('mounted Codes uses admitted pins when restored becomes paused', (
    t,
  ) async {
    final b = _CandidateOrganizationFixture()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [
        {
          'entry_id': 'a',
          'service_name': 'Alpha',
          'capabilities': {'manage': true},
        },
        {
          'entry_id': 'z',
          'service_name': 'Zulu',
          'capabilities': {'manage': true},
        },
      ]
      ..cloud = {
        'revision': 4,
        'tags': [],
        'ranking': [],
        'entries': [
          {'entryId': 'a', 'pinned': true, 'tagIds': []},
        ],
      };
    final root = GlobalKey();
    await t.pumpWidget(
      RepaintBoundary(
        key: root,
        child: MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            clock: () => 100000,
            cachedOrganizationRead: (owner) => owner == 'synthetic'
                ? jsonEncode({
                    'revision': 3,
                    'tags': [],
                    'ranking': [],
                    'entries': [
                      {'entryId': 'z', 'pinned': true, 'tagIds': []},
                    ],
                  })
                : null,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final reads = b.organizationReads;
    expect(reads, greaterThan(0));
    expect(
      readingOrder(t, find.text('Alpha')),
      lessThan(readingOrder(t, find.text('Zulu'))),
    );
    b.status = 'session-paused';
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(
      readingOrder(t, find.text('Zulu')),
      lessThan(readingOrder(t, find.text('Alpha'))),
    );
    expect(find.byIcon(Icons.push_pin), findsOneWidget);
    final shell = t.widget<ProductShell>(find.byType(ProductShell));
    expect(shell.organizationBusy, isTrue);
    expect(b.organizationReads, reads);
    expect(b.organizationWrites, 0);
    await capture(t, root, 'paused-cached-pin');
    await t.pumpWidget(const SizedBox());
  });
}
