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
  bool reopened = false, reboxScope = false;
  bool absent = false, unreadable = false;
  Future<void>? hold;
  int reads = 0;
  @override
  Future<({NativeWorkspaceScope scope, bool create})> admit(
    String owner,
    int epoch,
  ) async => (
    scope: reboxScope
        ? NativeWorkspaceScope(
            scope.owner,
            scope.install,
            scope.epoch,
            scope.namespace,
            scope.path,
          )
        : scope,
    create: !reboxScope,
  );
  @override
  Future<void> confirm(NativeWorkspaceScope scope) async {}
  @override
  Future<void> invalidate(String owner) async {}
  @override
  Future<NativeWorkspaceScope?> discover() async {
    reads++;
    if (!reopened) await reopen;
    await hold;
    if (unreadable) throw StateError('Synthetic admission read failure');
    return absent ? null : scope;
  }
}

class _LocalFixtureBridge extends FakeTransport
    implements TotpBatchBridge, SessionContinuityBridge {
  _LocalFixtureBridge(super.routes, this.runtime, this.accessExpiresAt);

  final NativeOfflineWorkspaceRuntime runtime;
  @override
  final int accessExpiresAt;
  int batches = 0, misses = 0, copyReports = 0;
  Completer<SessionResponse>? blockedBatch;
  final requestedIds = <List<String>>[];
  @override
  Future<SessionResponse> copied(String id, int at) async {
    copyReports++;
    return const SessionResponse(503, '{}');
  }

  NativeWorkspaceCoordinator? coordinator;
  @override
  Future<void> maintain() async {}

  @override
  Future<SessionResponse> totpBatch(
    List<String> ids, {
    required int windowSeconds,
  }) async {
    batches++;
    requestedIds.add(List.of(ids));
    if (blockedBatch != null) return blockedBatch!.future;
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
    'local-lock',
    'local-signed-out',
    'local-sign-in-required',
    'local-opt-out',
    'local-retired',
    'local-lost-scope',
    'local-native-admission-absent',
    'local-native-admission-unreadable',
    'local-native-loss-during-copy',
    'local-native-observed-loss',
    'local-next-pending',
    'local-next-admission-failed',
    'local-next-expiry-before-reply',
    'local-next-copy-read-timer',
    'local-next-timeout',
    'local-next-unannounced-key-loss',
    'local-period-refresh',
    'local-online-transport-pending',
    'local-projection-refresh-offline',
    'local-projection-refresh-online',
    'local-equivalent-readmit-online',
    'local-online-fallback-source',
    'local-online-dedup',
    'local-online-dedup-denied',
    'local-online-dedup-timeout',
    'local-lock-during-copy',
    'committed',
    'committed-malformed',
    'uncommitted',
    'unreadable',
  ]) {
    final prototype = mode.startsWith('local-');
    final onlinePending = mode == 'local-online-transport-pending';
    final sourceFallback = mode == 'local-online-fallback-source';
    final dedup = mode.startsWith('local-online-dedup');
    final projectionRefresh = mode.startsWith('local-projection-refresh-');
    final equivalentReadmit = mode == 'local-equivalent-readmit-online';
    final stableAuthorityChange = projectionRefresh || equivalentReadmit;
    final online =
        onlinePending ||
        sourceFallback ||
        dedup ||
        mode.endsWith('refresh-online') ||
        equivalentReadmit;
    final expired = mode == 'expired' || (prototype && !online);
    final malformed = mode == 'committed-malformed';
    final committed = mode == 'committed' || malformed;
    final epoch = malformed ? 1 : 0;
    testWidgets('kept Codes view after delayed offline reopen: $mode', (
      t,
    ) async {
      if ((!expired || prototype) && _screenshots.isNotEmpty) {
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
          '/v1/manage/entries': SessionResponse(
            200,
            jsonEncode({
              'entries': [
                {
                  'entry_id': 'entry',
                  'label': 'Local service',
                  'service_id': 'custom-totp',
                  'capabilities': {'manage': true},
                  'account_name': 'fixture',
                },
                if (sourceFallback || dedup)
                  {
                    'entry_id': 'server',
                    'label': 'Server-only service',
                    'service_id': 'custom-totp',
                    'capabilities': {'manage': true},
                  },
              ],
            }),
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
      admission.reopened = true;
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
              listenable: Listenable.merge([runtime, coordinator]),
              builder: (_, _) => ProductShell(
                controller: controller,
                batchSlot: slot,
                localWorkspaceCodes: prototype
                    ? coordinator.readLocalDisplay
                    : null,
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
      if (!prototype) {
        expect(find.textContaining(RegExp(r'3735\s*9152')), findsOneWidget);
      }
      admission.reopened = false;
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
      bridge.state = online ? 'restored' : 'session-paused';
      if (onlinePending) bridge.blockedBatch = Completer<SessionResponse>();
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
        admission.reopened = true;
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
      if (!sourceFallback && !dedup && !stableAuthorityChange) {
        expect(afterResume, expired ? before : before + 1);
      }
      for (var i = 0; i < (prototype ? 5 : 2); i++) {
        now += 1000;
        await t.pump(const Duration(seconds: 1));
      }
      if (prototype) {
        final current = (await coordinator.readLocalDisplay('owner'))!
            .codes
            .single;
        final shown = current.value;
        final localGlyphs = find.text(
          '${shown.substring(0, 4)} ${shown.substring(4)}',
        );
        expect(localGlyphs, findsOneWidget);
        if (stableAuthorityChange) {
          // Keep time, identity, exact admission and visible eligible entries
          // unchanged. Only the projected snapshot object is replaced.
          final saved = runtime.snapshot!;
          if (equivalentReadmit) {
            final before = coordinator.scope!;
            admission.reboxScope = true;
            await t.runAsync(() => coordinator.admitAuthenticated('owner'));
            expect(coordinator.scope!.same(before), isTrue);
            final admitted = runtime.snapshot!;
            expect(
              admitted.entries.map((e) => (e.id, e.manage, e.totp)),
              saved.entries.map((e) => (e.id, e.manage, e.totp)),
            );
            // An ordinary same-snapshot rebuild, not a metadata change.
            runtime.adoptLocalSnapshot(admitted);
          } else {
            runtime.adoptLocalSnapshot(
              NativeWorkspaceSnapshot(
                ownerId: saved.ownerId,
                installId: saved.installId,
                epoch: saved.epoch,
                savedAtMs: saved.savedAtMs + 1,
                entries: saved.entries,
                codes: saved.codes,
                sources: saved.sources,
                unassigned: saved.unassigned,
              ),
            );
          }
          await t.pump();
          expect(coordinator.hasLocalView, isTrue);
          expect(now, lessThan(current.expiresAt));
          final disappeared = localGlyphs.evaluate().isEmpty;
          final renderedDashes =
              find.text('--- ---').evaluate().isNotEmpty ||
              find.text('---- ----').evaluate().isNotEmpty;
          expect(
            disappeared,
            renderedDashes,
            reason: 'the affected tile falls back to dash placeholders',
          );
          now += 1000;
          await t.pump(const Duration(seconds: 1));
          await t.pump();
          expect(
            localGlyphs,
            findsOneWidget,
            reason: 'the same valid code returns',
          );
          expect(
            disappeared,
            isFalse,
            reason: 'a change with no admission or eligibility impact must not drop an already displayed code',
          );
          final proof = (await runtime.readLocalDisplay('owner'))!;
          expect(proof.current(), isTrue);
          runtime.adoptLocalSnapshot(
            NativeWorkspaceSnapshot(
              ownerId: saved.ownerId,
              installId: saved.installId,
              epoch: saved.epoch,
              savedAtMs: now,
              entries: saved.entries.map(
                (entry) => ManagedEntry.local(
                  entry.id,
                  entry.service,
                  entry.account,
                  entry.expectedDigits == 6 ? 8 : 6,
                ),
              ),
              codes: const [],
              sources: saved.sources,
              unassigned: saved.unassigned,
            ),
          );
          expect(proof.current(), isFalse);
          runtime.adoptLocalSnapshot(saved);
          expect(
            proof.current(),
            isFalse,
            reason: 'old eligibility never returns',
          );
          await t.pumpWidget(const SizedBox());
          return;
        }
        expect(controller.store.sessionExpired(now), expired);
        if (!sourceFallback && !dedup) {
          expect(bridge.batches, onlinePending ? before + 1 : before);
        }
        final reads = bridge.calls;
        final messenger = t.binding.defaultBinaryMessenger;
        final copied = <String>[];
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        VoidCallback currentTap(Finder glyphs) => t
            .widget<InkWell>(
              find.ancestor(of: glyphs, matching: find.byType(InkWell)).first,
            )
            .onTap!;
        final firstTap = currentTap(localGlyphs);
        firstTap();
        await t.pump();
        expect(copied, [shown]);
        final tap = currentTap(localGlyphs);
        expect(bridge.calls, reads);
        expect(bridge.copyReports, 0);
        if (mode == 'local-lock') {
          final before = custody.generatedRequests.length;
          now = 178500;
          await t.pump(const Duration(seconds: 1));
          expect(custody.generatedRequests.sublist(before), [('entry', 180)]);
          expect(localGlyphs, findsOneWidget);
          await captureRetirementFrame(t, 'otpanda-541-expired-local-visible');
        }
        Completer<void>? releaseCopy;
        if (mode == 'local-lock-during-copy' ||
            mode == 'local-native-loss-during-copy') {
          final reached = Completer<void>();
          final released = Completer<void>();
          releaseCopy = released;
          custody.afterGenerate = () {
            if (!reached.isCompleted) reached.complete();
            return released.future;
          };
          tap();
          await reached.future;
        }
        switch (mode) {
          case 'local-lock':
          case 'local-lock-during-copy':
            unlocked = false;
            coordinator.localLockChanged();
          case 'local-signed-out':
            bridge.state = 'idle';
            controller.clear();
          case 'local-sign-in-required':
            bridge.state = 'sign-in-required';
            controller.clear();
          case 'local-opt-out':
            await custody.clearOwner('owner', epoch: epoch);
            runtime.setEraseCheck('owner', epoch);
          case 'local-retired':
            await custody.purgeOwner('owner', epoch: epoch);
            runtime.retireLocalCodesThrough('owner', epoch);
          case 'local-lost-scope':
            coordinator.unbind(controller);
          case 'local-native-admission-absent':
          case 'local-native-observed-loss':
          case 'local-native-loss-during-copy':
            admission.absent = true;
          case 'local-native-admission-unreadable':
            admission.unreadable = true;
        }
        if (dedup) {
          final batch = slot.controller!;
          bridge.blockedBatch = Completer<SessionResponse>();
          batch.invalidate(clockReset: true);
          bridge.requestedIds.clear();
          await t.pump();
          await t.pump();
          expect(bridge.requestedIds, [
            ['server'],
          ]);
          expect(localGlyphs, findsOneWidget);
          bridge.blockedBatch!.complete(const SessionResponse(503, '{}'));
          await t.pump();
          bridge.blockedBatch = null;
          final gate = Completer<void>();
          admission.hold = gate.future;
          final readsBeforeGate = admission.reads;
          now = 178500;
          await t.pump(const Duration(seconds: 1));
          // Move the injected wall clock past expiry independently of the
          // native-read timeout so this request is still pending at rollover.
          now = 180001;
          await t.pump();
          expect(admission.reads, readsBeforeGate + 1);
          batch.invalidate(clockReset: true);
          bridge.requestedIds.clear();
          await t.pump();
          await t.pump();
          expect(bridge.requestedIds, [
            ['server'],
          ], reason: 'routing survives a pending code rollover');
          expect(localGlyphs, findsNothing);
          tap();
          await t.pump();
          expect(copied, [shown]);
          if (mode.endsWith('denied')) {
            admission.absent = true;
            gate.complete();
          } else if (mode.endsWith('timeout')) {
            now += 2100;
            await t.pump(const Duration(milliseconds: 2100));
          } else {
            gate.complete();
          }
          await t.pump();
          batch.invalidate(clockReset: true);
          bridge.requestedIds.clear();
          await t.pump();
          await t.pump();
          expect(
            bridge.requestedIds.first,
            mode.endsWith('denied') ? ['entry'] : ['server'],
          );
          if (!gate.isCompleted) gate.complete();
          admission.hold = null;
          await t.pump();
          expect(copied, [shown]);
          if (mode == 'local-online-dedup') {
            final newCode = (await coordinator.readLocalDisplay('owner'))!
                .codes
                .single
                .value;
            expect(newCode, isNot(shown));
            expect(
              find.text('${newCode.substring(0, 4)} ${newCode.substring(4)}'),
              findsOneWidget,
            );
          } else {
            expect(localGlyphs, findsNothing);
          }
        } else if (sourceFallback) {
          final batch = slot.controller!;
          // Keep ordinary transport from replacing either independently held
          // response while the mounted view switches its local admission.
          bridge.blockedBatch = Completer<SessionResponse>();
          Map<String, Object?> body(String id, String value) => {
            'serverNow': now,
            'coverageUntil': 180000,
            'totalCodes': 1,
            'entries': [
              {
                'entryId': id,
                'period': 30,
                'digits': 8,
                'validFrom': 150,
                'codes': [value],
              },
            ],
            'omitted': [],
          };
          const policy = BatchPolicy(
            maxEntries: 1,
            maxTotalCodes: 32,
            minPeriodSeconds: 20,
            maxPeriodSeconds: 86400,
            maxWindowSeconds: 30,
            minRemainingMs: 1,
          );
          expect(
            batch.store.accept(
              batch.store.begin({'entry'}),
              body('entry', shown),
              policy: policy,
              localRetired: () => false,
            ),
            isTrue,
          );
          expect(
            batch.store.accept(
              batch.store.begin({'server'}),
              body('server', '11223344'),
              policy: policy,
            ),
            isTrue,
          );
          expect(batch.tileCurrent('entry'), isNotNull);
          admission.absent = true;
          await t.runAsync(coordinator.discover);
          await t.pump();
          expect(coordinator.hasLocalView, isFalse);
          expect(
            batch.tileCurrent('entry'),
            isNotNull,
            reason: 'cached custody period remains independently held',
          );
          expect(localGlyphs, findsNothing);
          tap();
          expect(await batch.copy('entry', serverOnly: true), isFalse);
          final server = find.text('1122 3344');
          expect(server, findsOneWidget);
          currentTap(server)();
          await t.pump();
          expect(copied, [shown, '11223344']);
        } else if (mode == 'local-native-observed-loss') {
          await t.runAsync(coordinator.discover);
          await t.pump(); // No time elapsed: an observed failure revokes now.
          expect(coordinator.hasLocalView, isFalse);
          expect(localGlyphs, findsNothing);
          tap();
          await t.pump();
          expect(copied, [shown]);
        } else if (mode == 'local-period-refresh' || onlinePending) {
          final beforePrefetch = custody.generatedRequests.length;
          final localBatches = custody.generateBatchCalls;
          now = 175000;
          await t.pump(const Duration(seconds: 3));
          expect(custody.generatedRequests, hasLength(beforePrefetch));
          expect(localGlyphs, findsOneWidget);
          now = 178500;
          await t.pump(const Duration(seconds: 1));
          expect(custody.generatedRequests.sublist(beforePrefetch), [('entry', 180)]);
          expect(custody.generateBatchCalls, localBatches);
          expect(localGlyphs, findsOneWidget);
          now = 180001;
          await t.pump(const Duration(milliseconds: 1501));
          expect(custody.generatedRequests, hasLength(beforePrefetch + 1));
          expect(localGlyphs, findsNothing);
          final next = (await coordinator.readLocalDisplay('owner'))!
              .codes
              .single
              .value;
          expect(next, isNot(shown));
          final nextGlyphs = find.text(
            '${next.substring(0, 4)} ${next.substring(4)}',
          );
          expect(nextGlyphs, findsOneWidget);
          tap();
          await t.pump();
          expect(copied, [shown]);
          currentTap(nextGlyphs)();
          await t.pump();
          expect(copied, [shown, next]);
          if (onlinePending) expect(bridge.blockedBatch!.isCompleted, isFalse);
        } else if (mode == 'local-next-unannounced-key-loss') {
          final before = custody.generatedRequests.length;
          custody.loseKey();
          now = 178500;
          await t.pump(const Duration(seconds: 1));
          expect(custody.generatedRequests.sublist(before), [('entry', 180)]);
          expect(localGlyphs, findsOneWidget);
          now = 180001;
          await t.pump(const Duration(milliseconds: 1501));
          expect(localGlyphs, findsNothing);
          expect(custody.generatedRequests, hasLength(before + 1));
          tap();
          await t.pump();
          expect(copied, [shown]);
        } else if (mode.startsWith('local-next-')) {
          final release = Completer<void>();
          admission.hold = release.future;
          final beforeProbe = admission.reads;
          now = 178500;
          await t.pump(const Duration(seconds: 1));
          expect(admission.reads, beforeProbe + 1);
          expect(localGlyphs, findsOneWidget);
          tap();
          await t.pump();
          expect(copied, [shown], reason: 'copy still needs a fresh post-tap read');
          if (mode == 'local-next-pending') {
            release.complete();
            await t.pump();
            expect(localGlyphs, findsOneWidget);
            expect(copied, [shown, shown]);
            expect(admission.reads, beforeProbe + 4);
            await captureRetirementFrame(t, 'otpanda-567-local-refresh-success');
          } else if (mode == 'local-next-copy-read-timer') {
            final fresh = Completer<void>();
            var generations = 0;
            custody.afterGenerate = () async {
              if (++generations == 2) await fresh.future;
            };
            release.complete();
            await t.pump();
            expect(generations, 2);
            expect(copied, [shown]);
            now = 180001;
            await t.pump(const Duration(milliseconds: 1501));
            fresh.complete();
            await t.pump();
            expect(copied, [shown], reason: 'late copy result cannot write');
          } else if (mode == 'local-next-admission-failed') {
            admission.unreadable = true;
            release.complete();
            await t.pump();
            expect(localGlyphs, findsNothing, reason: 'known admission loss clears now');
          } else {
            now = 180001;
            await t.pump(const Duration(milliseconds: 1501));
            expect(localGlyphs, findsNothing);
            expect(copied, [shown]);
            if (mode == 'local-next-timeout') {
              now += 2000;
              await t.pump(const Duration(seconds: 2));
              expect(admission.reads, beforeProbe + 1);
            }
            release.complete();
            await t.pump();
            expect(copied, [shown], reason: 'expired tap is never revived');
            expect(admission.reads, beforeProbe + 2);
            expect(localGlyphs, findsNothing);
          }
        } else {
          if (mode.startsWith('local-native-')) {
            expect(coordinator.hasLocalView, isTrue);
          }
          releaseCopy?.complete();
          tap(); // The stale tap closure must not copy after the boundary.
          now += 2000;
          await t.pump(const Duration(seconds: 2));
          expect(copied, [shown]);
          expect(localGlyphs, findsNothing);
        }
        if (!sourceFallback && !dedup) {
          expect(bridge.batches, onlinePending ? before + 1 : before);
        }
        expect(bridge.calls, reads);
        expect(bridge.copyReports, sourceFallback ? 1 : 0);
        if (mode == 'local-lock') {
          await captureRetirementFrame(t, 'otpanda-541-expired-local-locked');
        }
      } else if (expired) {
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
      bridge.blockedBatch?.complete(const SessionResponse(503, '{}'));
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}
