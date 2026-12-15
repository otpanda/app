// Disposable qualification only. No production account, session token or API.
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/native/native_workspace_admission.dart';
import 'package:otpanda_client/native/native_workspace_coordinator.dart';
import 'package:otpanda_client/offline_totp/android_seed_custody.dart';
import 'package:otpanda_client/offline_totp/android_wrapping_key_store.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:flutter/services.dart';
import 'package:otpanda_client/offline_totp/seed_install_id.dart';
import 'package:otpanda_client/offline_totp/seed_install_id_channel.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/session_contract.dart';

import '../test/product_shell_test.dart' show FakeTransport, TestCopyHint;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'real admission, Android key use, Codes mount and first/rollover frame',
    (t) async {
      const owner = 'offline-display-lease-ui-fixture';
      const period = 1800000000000;
      var now = period + 1000;
      final custody = AndroidSeedCustody();
      final admission = NativeWorkspaceAdmission();
      final runtime = NativeOfflineWorkspaceRuntime(clock: () => now);
      final workspace = NativeWorkspaceCoordinator(
        admission: admission,
        custody: custody,
        keys: AndroidWrappingKeyStore(),
        runtime: runtime,
        locallyUnlocked: () => true,
      );
      final entries = [
        for (var i = 0; i < 30; i++)
          ManagedEntry(
            'fixture-$i',
            'Fixture $i',
            'test',
            true,
            true,
            null,
            null,
            8,
          ),
      ];
      SessionResponse ok(Object body) => SessionResponse(200, jsonEncode(body));
      final bridge = FakeTransport({
        '/v1/manage/session': ok({
          'ownerId': owner,
          'expiresAt': period + 600000,
        }),
        '/v1/manage/entries': ok({
          'entries': [
            for (final entry in entries)
              {
                'entry_id': entry.id,
                'label': entry.service,
                'service_id': 'custom-totp',
                'account_name': entry.account,
                'capabilities': {'manage': true},
              },
          ],
        }),
        '/v1/manage/active-codes': ok({'records': []}),
        '/v1/manage/sources': ok({'sources': []}),
        '/v1/manage/unassigned': ok({'records': []}),
      });
      final controller = ReadWorkspaceController(
        bridge: bridge,
        clock: () => now,
      );
      final monotonic = Stopwatch()..start();
      final started = <int, int>{};
      final admitted = <int, int>{};
      // Value-based period oracle: the production RefreshBar key exists only
      // when the local tile has an active code for that period. No digits.
      bool barRendered(int at) => find
          .byWidgetPredicate(
            (w) =>
                w.key is ValueKey<Object> &&
                (w.key! as ValueKey<Object>).value ==
                    'local/${entries.first.id}/$at',
          )
          .evaluate()
          .isNotEmpty;
      // Milliseconds from [baseMs] (boundary or callback start) to the
      // rendered frame, with stage markers that never name a code.
      Future<int> waitForFrame(int at, int baseMs) async {
        final wait = Stopwatch()..start();
        while (wait.elapsedMilliseconds < 6500) {
          await t.pump(const Duration(milliseconds: 16));
          if (barRendered(at)) {
            return monotonic.elapsedMilliseconds - baseMs;
          }
        }
        debugPrint(
          'DISPLAY_STALL at=$at callback_started=${started.containsKey(at)} answer_current=${admitted.containsKey(at)} rendered=false',
        );
        throw StateError('No matching period rendered inside fixture wait');
      }

      try {
        await t.runAsync(() async {
          final install = await SeedInstallId(
            SeedInstallIdChannelStore(
              const MethodChannel('app.otpanda/seed-custody'),
            ),
          ).get();
          expect(
            install.isNotEmpty,
            isTrue,
            reason: 'durable native install ID initialized',
          );
          await workspace.admitAuthenticated(owner);
          final scope =
              workspace.scope ??
              (throw StateError(
                'Synthetic admission and native wrapping/SQLCipher setup did not produce a scope',
              ));
          expect(
            (await admission.discover())?.same(scope),
            isTrue,
            reason: 'actual native admission discover matches confirmed scope',
          );
          for (var i = 0; i < entries.length; i++) {
            await custody.provision(
              ownerId: owner,
              entryId: entries[i].id,
              seedVersion: 1,
              algorithm: OtpAlgorithm.values[i % OtpAlgorithm.values.length],
              digits: 8,
              period: 30,
              seed: Uint8List.fromList(List.generate(20, (n) => n + i + 11)),
              epoch: scope.epoch,
            );
          }
          await controller.refresh();
          workspace.bind(controller);
          runtime.publishAuthenticated(
            NativeWorkspaceSnapshot(
              ownerId: owner,
              installId: scope.install,
              epoch: scope.epoch,
              savedAtMs: now,
              entries: entries,
              codes: [],
              sources: [],
              unassigned: [],
            ),
          );
        });
        expect(workspace.hasLocalView, isTrue);
        await t.pumpWidget(
          MaterialApp(
            theme: otpandaTheme(),
            home: ProductShell(
              controller: controller,
              localWorkspaceCodes: (owner, mount) async {
                final requested = now ~/ 30000 * 30000;
                started.putIfAbsent(
                  requested,
                  () => monotonic.elapsedMilliseconds,
                );
                final answer = await workspace.readLocalDisplay(
                  owner,
                  mount: mount,
                );
                if (answer != null &&
                    answer.current() &&
                    answer.codes.length == 30) {
                  final code = answer.codes.firstWhere(
                    (value) => value.entryId == entries.first.id,
                  );
                  if (code.receivedAt == requested) {
                    admitted.putIfAbsent(
                      requested,
                      () => monotonic.elapsedMilliseconds - started[requested]!,
                    );
                  }
                }
                return answer;
              },
              copyHintStore: TestCopyHint(),
              onCopyAssigned: (_) async {},
              onCopyPrivate: (_) async {},
              clock: () => now,
              onSignedOut: () {},
            ),
          ),
        );
        final first = await waitForFrame(period, started[period]!);
        // Exact boundary jump; boundary-to-frame is the rollover latency.
        now = period + 30000;
        final boundaryMs = monotonic.elapsedMilliseconds;
        debugPrint('DISPLAY_MARKER boundary period=$now');
        final rollover = await waitForFrame(now, boundaryMs);
        expect(first, lessThan(2000));
        expect(rollover, lessThan(2000));
        debugPrint(
          'DISPLAY_APP_TIMING first_read_ms=${admitted[period]} first_frame_ms=$first rollover_read_ms=${admitted[now]} rollover_frame_ms=$rollover entries=30',
        );
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        workspace.unbind(controller);
        workspace.dispose();
        runtime.dispose();
        controller.dispose();
        await t.runAsync(() async {
          final status = await custody.readOwnerState(owner);
          await custody.purgeOwner(owner, epoch: status.epoch);
          await admission.invalidate(owner);
        });
      }
    },
  );
}
