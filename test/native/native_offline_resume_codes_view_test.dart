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
  for (final expired in [false, true]) {
    testWidgets(
      'kept Codes view after delayed offline reopen: access expired=$expired',
      (t) async {
        if (!expired && _screenshots.isNotEmpty) {
          await t.runAsync(_loadScreenshotFonts);
        }
        final dir = Directory.systemTemp.createTempSync('offline-resume-view-');
        addTearDown(() => dir.deleteSync(recursive: true));
        var now = 59000, unlocked = true;
        final runtime = NativeOfflineWorkspaceRuntime(clock: () => now);
        addTearDown(runtime.dispose);
        final custody = FakeSeedCustody();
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
            '/v1/manage/unassigned': const SessionResponse(
              200,
              '{"records":[]}',
            ),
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
          'epoch': 0,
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
            epoch: 0,
          );
          await coordinator.admitAuthenticated('owner');
          runtime.publishAuthenticated(
            NativeWorkspaceSnapshot(
              ownerId: 'owner',
              installId: 'A' * 43,
              epoch: 0,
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
          await captureRetirementFrame(t, 'otpanda-541-before-retirement');
          await custody.purgeOwner('owner', epoch: 0);
          runtime.retireLocalCodesThrough('owner', 0);
          await t.pump();
          expect(controller.signedIn, isTrue);
          expect(controller.store.sessionExpired(now), isFalse);
          expect(find.text('Local service'), findsOneWidget);
          expect(digits, findsNothing);
          await captureRetirementFrame(t, 'otpanda-541-after-retirement');
        }
        await t.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
