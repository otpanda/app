import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/native/offline_setup_progress.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/session_contract.dart';

import 'browser_account_test.dart' show Bridge;

/// Serves synthetic managed-TOTP codes through the online batch route, so the
/// test proves the managed tile renders a code fetched online while offline
/// readiness is false.
class _BatchBridge extends Bridge implements TotpBatchBridge {
  int batches = 0;
  @override
  Future<SessionResponse> totpBatch(
    List<String> ids, {
    required int windowSeconds,
  }) async {
    batches++;
    // The page's batch controller uses the real clock (no batchClock is
    // passed), so the synthetic horizon must be anchored to real time.
    final now = DateTime.now().millisecondsSinceEpoch;
    return SessionResponse(
      200,
      jsonEncode({
        'serverNow': now,
        'coverageUntil': now + 300000,
        'totalCodes': 20 * ids.length,
        'entries': [
          for (final id in ids)
            {
              'entryId': id,
              'period': 30,
              'digits': 6,
              'validFrom': now ~/ 30000 * 30,
              'codes': List.filled(20, '654321'),
            },
        ],
        'omitted': [],
      }),
    );
  }
}

// #580: when offline setup is incomplete, Codes stays usable online and shows
// one clear offline-not-ready card instead of unexplained dashes. When the
// device can generate every entry offline, no card appears.
void main() {
  const card = Key('offline-not-ready');
  final entry = {
    'entry_id': 'a',
    'service_id': 'custom-totp',
    'service_name': 'Fixture bank',
    'capabilities': {'manage': true},
  };

  Future<void> pump(
    WidgetTester t,
    Bridge b, {
    Future<bool> Function(String)? readiness,
    bool withReadiness = true,
    ValueNotifier<int>? readinessChanges,
    OfflineSetupProgressSource? setup,
  }) async {
    await t.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      MaterialApp(
        theme: otpandaTheme(),
        home: BrowserAccountPage(
          bridge: b,
          workspaceEnabled: true,
          clock: () => 100000,
          offlineReadiness: withReadiness ? readiness : null,
          offlineSetupProgress: setup,
          organizationAdmissionChanges: readinessChanges,
          onWorkspaceReady: b.status == 'session-paused'
              ? (controller) => controller.hydrateUnlocked(
                  NativeWorkspaceSnapshot(
                    ownerId: 'synthetic',
                    installId: 'i',
                    epoch: 0,
                    savedAtMs: 100000,
                    entries: const [
                      ManagedEntry('a', 'Fixture bank', '', true, true),
                    ],
                    codes: const [],
                    sources: const [],
                    unassigned: const [],
                  ),
                  owner: 'synthetic',
                  install: 'i',
                  epoch: 0,
                )
              : null,
        ),
      ),
    );
    for (var i = 0; i < 40; i++) {
      await t.pump(const Duration(milliseconds: 30));
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
  }

  Bridge online({bool withCode = true}) => Bridge()
    ..status = 'restored'
    ..clockNow = 100000
    ..entries = [entry]
    ..codes = withCode
        ? [
            {
              'entryId': 'a',
              'code': '123456',
              'receivedAt': 90000,
              'expiresAt': 120000,
            },
          ]
        : [];

  testWidgets('not ready: one clear card, codes still render online', (
    t,
  ) async {
    final b = online();
    await pump(t, b, readiness: (_) async => false);
    expect(find.byKey(card), findsOneWidget);
    expect(find.text('123 456'), findsOneWidget);
  });

  testWidgets('a setup that failed says why, not the bare not-ready line', (
    t,
  ) async {
    // The Codes card asked for a setup and the setup stopped before it could
    // list anything (a pull on a device with no enrollment is the case that
    // found this). The reason has to be what the person sees; the old line said
    // only that codes were not ready, which is not something anyone can act on.
    final b = online();
    final setup = OfflineSetupProgressSource()
      ..begin()
      ..fail(
        'Offline codes are not set up on this device yet. Turn them on in '
        'Settings, Account & security.',
      );
    await pump(t, b, readiness: (_) async => false, setup: setup);
    expect(find.byKey(const Key('offline-setup-failed')), findsOneWidget);
    expect(find.textContaining('not set up on this device yet'), findsOneWidget);
    expect(find.byKey(card), findsNothing);
  });

  testWidgets('ready: no card', (t) async {
    final b = online();
    await pump(t, b, readiness: (_) async => true);
    expect(find.byKey(card), findsNothing);
    expect(find.text('123 456'), findsOneWidget);
  });

  testWidgets('changed readiness during a read is checked once more', (
    t,
  ) async {
    final b = online();
    final changes = ValueNotifier(0);
    addTearDown(changes.dispose);
    final first = Completer<bool>(), latest = Completer<bool>();
    var calls = 0;
    await pump(
      t,
      b,
      readinessChanges: changes,
      readiness: (_) => ++calls == 1 ? first.future : latest.future,
    );
    expect(calls, 1);
    changes.value++;
    changes.value++;
    await t.pump();
    expect(calls, 1, reason: 'do not overlap native catalog reads');
    first.complete(false);
    await t.pump();
    expect(calls, 2);
    expect(find.byKey(card), findsNothing, reason: 'old answer was discarded');
    latest.complete(true);
    await t.pump();
    expect(calls, 2, reason: 'a completed read does not start another read');
    expect(find.byKey(card), findsNothing);
    expect(find.text('123 456'), findsOneWidget);
    changes.value++;
    await t.pump();
    expect(calls, 3, reason: 'a state change starts one new read');
    await t.pump();
    expect(calls, 3, reason: 'nothing re-reads without a state change');
  });

  testWidgets('no readiness source: no card', (t) async {
    final b = online();
    await pump(t, b, withReadiness: false);
    expect(find.byKey(card), findsNothing);
  });

  testWidgets('not ready: managed code still loads online', (t) async {
    final b = _BatchBridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [entry];
    await pump(t, b, readiness: (_) async => false);
    expect(find.byKey(card), findsOneWidget);
    expect(b.batches, greaterThan(0));
    expect(find.text('654 321'), findsOneWidget);
  });

  testWidgets('paused offline and not ready: card still shows', (t) async {
    final b = Bridge()
      ..status = 'session-paused'
      ..clockNow = 100000
      ..entries = [entry];
    await pump(t, b, readiness: (_) async => false);
    expect(find.byKey(card), findsOneWidget);
  });
}
