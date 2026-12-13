import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/main_page_batch.dart';
import 'package:otpanda_client/native/native_offline_enrollment.dart';
import 'package:otpanda_client/offline_totp/seed_enrollment_coordinator.dart';
import 'package:otpanda_client/offline_totp/seed_sync_channel.dart';
import 'package:otpanda_client/native/native_workspace_admission.dart';
import 'package:otpanda_client/native/native_workspace_coordinator.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/totp_batch_contract.dart';

import '../offline_totp/fake_seed_custody.dart';
import '../offline_totp/seed_enrollment_coordinator_test.dart'
    show FakeNative, FakeApi, FakePasskey;
import '../product_shell_test.dart' show FakeTransport, TestCopyHint;

class _FixtureAdmission extends NativeWorkspaceAdmission {
  _FixtureAdmission(this.scope, this.reopen);
  final NativeWorkspaceScope scope;
  final Future<void> reopen;
  @override
  Future<({NativeWorkspaceScope scope, bool create})> admit(
    String owner,
    int epoch,
  ) async => (scope: scope, create: true);
  @override
  Future<void> confirm(NativeWorkspaceScope scope) async {}
  @override
  Future<NativeWorkspaceScope?> discover() async {
    await reopen;
    return scope;
  }
}

class _LocalFixtureBridge extends FakeTransport
    implements TotpBatchBridge, SessionContinuityBridge {
  _LocalFixtureBridge(super.routes, this.runtime, this.accessExpiresAt);

  final NativeOfflineWorkspaceRuntime runtime;
  @override
  final int accessExpiresAt;
  int batches = 0, misses = 0;
  NativeWorkspaceCoordinator? coordinator;
  @override
  Future<void> maintain() async {}

  @override
  Future<SessionResponse> totpBatch(
    List<String> ids, {
    required int windowSeconds,
  }) async {
    batches++;
    final body = await coordinator!.localCodesAfterReopen(
      () =>
          runtime.localBatch(ids, windowSeconds: windowSeconds, fromSeconds: 0),
    );
    if (body == null) misses++;
    return body ?? const SessionResponse(503, '{}');
  }
}

const _screenshots = String.fromEnvironment('RETIREMENT_SCREENSHOTS');

Future<void> _loadScreenshotFonts() async {
  for (final (family, files) in [
    (
      'Figtree',
      [
        for (final w in [400, 500, 600, 700]) 'assets/fonts/Figtree-$w.ttf',
      ],
    ),
    (
      'BricolageGrotesque',
      [
        for (final w in [700, 800]) 'assets/fonts/BricolageGrotesque-$w.ttf',
      ],
    ),
    ('CodeMono', ['assets/fonts/CodeMono-Regular.ttf']),
    (
      'MaterialIcons',
      [
        '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
      ],
    ),
  ]) {
    final loader = FontLoader(family);
    for (final file in files) {
      loader.addFont(
        Future.value(ByteData.sublistView(File(file).readAsBytesSync())),
      );
    }
    await loader.load();
  }
}

Future<void> captureRetirementFrame(WidgetTester tester, String label) async {
  if (_screenshots.isEmpty) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const Key('codes-frame')),
  );
  await tester.runAsync(() async {
    final frame = await boundary.toImage();
    try {
      final data = await frame.toByteData(format: ui.ImageByteFormat.png);
      File('$_screenshots/$label.png')
          .writeAsBytesSync(data!.buffer.asUint8List());
    } finally {
      frame.dispose();
    }
  });
}

void main() {
  for (final mode in [
    'remote',
    'expired',
    'committed',
    'committed-malformed',
    'uncommitted',
    'unreadable',
  ]) {
    final expired = mode == 'expired';
    final malformed = mode == 'committed-malformed';
    final committed = mode == 'committed' || malformed;
    final epoch = malformed ? 1 : 0;
    testWidgets('kept Codes view after delayed offline reopen: $mode', (
      t,
    ) async {
      if (!expired && _screenshots.isNotEmpty) {
        await t.runAsync(_loadScreenshotFonts);
      }
      final dir = Directory.systemTemp.createTempSync('offline-resume-view-');
      addTearDown(() => dir.deleteSync(recursive: true));
      var now = 59000, unlocked = true;
      final runtime = NativeOfflineWorkspaceRuntime(clock: () => now);
      addTearDown(runtime.dispose);
      final custody = FakeSeedCustody();
      if (malformed) await custody.enableOwner('owner', epoch: epoch);
      final expires = expired ? 120000 : 900000;
      final bridge = _LocalFixtureBridge(
        {
          '/v1/manage/session': SessionResponse(
            200,
            '{"ownerId":"owner","expiresAt":$expires}',
          ),
          '/v1/manage/entries': const SessionResponse(
            200,
            '{"entries":[{"entry_id":"entry","label":"Local service","service_id":"custom-totp","capabilities":{"manage":true},"account_name":"fixture"}]}',
          ),
          '/v1/manage/active-codes': const SessionResponse(
            200,
            '{"records":[]}',
          ),
          '/v1/manage/sources': const SessionResponse(200, '{"sources":[]}'),
          '/v1/manage/unassigned': const SessionResponse(200, '{"records":[]}'),
        },
        runtime,
        expires,
      );
      final controller = ReadWorkspaceController(
        bridge: bridge,
        clock: () => now,
      );
      addTearDown(controller.dispose);
      final scope = {
        'owner': 'owner',
        'install': 'A' * 43,
        'epoch': epoch,
        'namespace': 'workspace',
        'path': '${dir.path}/db',
      };
      late Completer<void> admitReply;
      await t.runAsync(() async {
        admitReply = Completer<void>();
      });
      final admission = _FixtureAdmission(
        NativeWorkspaceScope.parse(scope),
        admitReply.future,
      );
      late NativeWorkspaceCoordinator coordinator;
      await t.runAsync(() async {
        coordinator = NativeWorkspaceCoordinator(
          admission: admission,
          custody: custody,
          keys: FakeSecretStore(),
          runtime: runtime,
          locallyUnlocked: () => unlocked,
        );
        await custody.provision(
          ownerId: 'owner',
          entryId: 'entry',
          seedVersion: 1,
          algorithm: OtpAlgorithm.sha1,
          digits: 8,
          period: 30,
          seed: Uint8List.fromList('12345678901234567890'.codeUnits),
          epoch: epoch,
        );
        await coordinator.admitAuthenticated('owner');
        runtime.publishAuthenticated(
          NativeWorkspaceSnapshot(
            ownerId: 'owner',
            installId: 'A' * 43,
            epoch: epoch,
            savedAtMs: now,
            entries: [
              const ManagedEntry(
                'entry',
                'Local service',
                'fixture',
                true,
                true,
              ),
            ],
            codes: [],
            sources: [],
            unassigned: [],
          ),
        );
      });
      addTearDown(coordinator.dispose);
      bridge.coordinator = coordinator;
      await controller.refresh();
      coordinator.bind(controller);
      final slot = MainPageBatchSlot();
      addTearDown(slot.dispose);
      await t.pumpWidget(
        RepaintBoundary(
          key: const Key('codes-frame'),
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: otpandaTheme(),
            home: ListenableBuilder(
              listenable: runtime,
              builder: (_, _) => ProductShell(
                controller: controller,
                batchSlot: slot,
                copyHintStore: TestCopyHint(),
                batchClock: () => now - 59000,
                onCopyAssigned: (_) async {},
                onCopyPrivate: (_) async {},
                clock: () => now,
                onSignedOut: () {},
                batchPolicy: const BatchPolicy(
                  maxEntries: 1,
                  maxTotalCodes: 32,
                  minPeriodSeconds: 20,
                  maxPeriodSeconds: 86400,
                  maxWindowSeconds: 30,
                  minRemainingMs: 1,
                ),
              ),
            ),
          ),
        ),
      );
      await t.pump();
      await t.pump();
      expect(find.textContaining(RegExp(r'3735\s*9152')), findsOneWidget);
      final before = bridge.batches;
      unlocked = false;
      coordinator.localLockChanged();
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        t.binding.handleAppLifecycleStateChanged(state);
      }
      now += 90000;
      bridge.state = 'session-paused';
      unlocked = true;
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        t.binding.handleAppLifecycleStateChanged(state);
      }
      late Future<void> reopening;
      await t.runAsync(() async {
        reopening = coordinator.discover();
      });
      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining(RegExp(r'3735\s*9152')), findsNothing);
      await t.runAsync(() async {
        admitReply.complete();
        await reopening;
      });
      expect(coordinator.hasLocalView, isTrue);
      final freshBody = await runtime.localBatchBody(
        const ['entry'],
        windowSeconds: 30,
        fromSeconds: 0,
      );
      final freshEntry = (jsonDecode(freshBody!)['entries'] as List).single;
      final freshValue = (freshEntry['codes'] as List).first as String;
      final freshGlyphs = find.text(
        '${freshValue.substring(0, 4)} ${freshValue.substring(4)}',
      );
      expect(find.text('Local service'), findsOneWidget);
      final afterResume = bridge.batches;
      expect(afterResume, expired ? before : before + 1);
      for (var i = 0; i < 2; i++) {
        now += 1000;
        await t.pump(const Duration(seconds: 1));
      }
      if (expired) {
        expect(freshGlyphs, findsNothing);
        expect(bridge.batches, before);
        expect(controller.store.sessionExpired(now), isTrue);
      } else {
        expect(
          bridge.misses,
          0,
          reason: 'the ready batch should not incur a network backoff',
        );
        expect(bridge.batches, afterResume);
        final digits = find.textContaining(RegExp(r'^\d{4} \d{4}$'));
        expect(digits, findsOneWidget);
        if (mode == 'remote') {
          await captureRetirementFrame(t, 'otpanda-541-before-retirement');
          await custody.purgeOwner('owner', epoch: 0);
          runtime.retireLocalCodesThrough('owner', 0);
          await t.pump();
          expect(digits, findsNothing);
          await captureRetirementFrame(t, 'otpanda-541-after-retirement');
        } else {
          final ship = Completer<void>(), entered = Completer<void>();
          var eraseCalls = 0;
          const channel = MethodChannel('test-codes-opt-out');
          final messenger = t.binding.defaultBinaryMessenger;
          final copies = <String>[];
          messenger.setMockMethodCallHandler(SystemChannels.platform, (
            call,
          ) async {
            if (call.method == 'Clipboard.setData') {
              copies.add((call.arguments as Map)['text'] as String);
            }
            return null;
          });
          messenger.setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'syncEnrollmentJournal') {
              return {
                'keyId': 'a' * 32,
                'publicKey': Uint8List.fromList([4, ...List.filled(64, 1)]),
                'installId': 'A' * 43,
                'generation': 1,
                'phase': 'confirmed',
                'actionDigest': 'a' * 64,
              };
            }
            expect(call.method, 'syncErase');
            eraseCalls++;
            if (committed) {
              await custody.clearOwner('owner', epoch: epoch);
            }
            if (mode == 'unreadable') custody.metadataDown = true;
            entered.complete();
            await ship.future;
            if (malformed) {
              expect((call.arguments as Map)['epoch'], epoch);
              return {
                'seedsPurged': true,
                'keyDeleted': true,
                'epoch': epoch + 1,
                'retiredThrough': epoch - 1,
              };
            }
            return null; // Unknown result, not success.
          });
          addTearDown(() {
            messenger.setMockMethodCallHandler(channel, null);
            messenger.setMockMethodCallHandler(SystemChannels.platform, null);
          });
          final enrollment = NativeOfflineEnrollment(
            enrollment: SeedEnrollmentCoordinator(
              native: FakeNative(),
              api: FakeApi(),
              passkey: FakePasskey(),
              isCurrent: (_) async => true,
            ),
            custody: custody,
            sync: SeedSyncChannel(channel),
            isCurrent: (_) async => true,
            installId: () async => 'A' * 43,
            onRetired: runtime.retireLocalCodesThrough,
            onEraseCheck: runtime.setEraseCheck,
          );
          addTearDown(enrollment.dispose);
          enrollment.bindOwner('owner');
          await enrollment.refresh();
          expect(enrollment.confirmed, isTrue);
          await captureRetirementFrame(t, 'otpanda-541-$mode-before');
          final batch = slot.controller!;
          expect(await batch.copy('entry'), isTrue);
          final disabling = enrollment.disable();
          await entered.future;
          await t.pump();
          expect(digits, findsNothing);
          expect(await batch.copy('entry'), isFalse);
          ship.complete();
          await disabling;
          await t.pump();
          expect(eraseCalls, 1);
          await captureRetirementFrame(t, 'otpanda-541-$mode-after');
          if (committed) {
            expect(digits, findsNothing);
            expect(await batch.copy('entry'), isFalse);
            expect(enrollment.enabled, isFalse);
            expect(
              enrollment.message,
              'Offline codes are off. Could not confirm key cleanup.',
            );
          } else if (mode == 'unreadable') {
            expect(digits, findsNothing);
            expect(await batch.copy('entry'), isFalse);
            expect(enrollment.eraseUnknown, isTrue);
            expect(enrollment.message, contains('Local codes are hidden'));
            custody.metadataDown = false;
            await enrollment.refresh();
            await t.pump();
            expect(enrollment.eraseUnknown, isFalse);
            expect(digits, findsOneWidget);
            expect(await batch.copy('entry'), isTrue);
          } else {
            expect(digits, findsOneWidget);
            expect(await batch.copy('entry'), isTrue);
            expect(enrollment.message, 'Offline codes are still on.');
          }
          expect(copies, hasLength(committed ? 1 : 2));
          expect(eraseCalls, 1);
        }
        expect(controller.signedIn, isTrue);
        expect(controller.store.sessionExpired(now), isFalse);
        expect(find.text('Local service'), findsOneWidget);
      }
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}
