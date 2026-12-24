import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_session_contract.dart';

import 'package:otpanda_client/native/native_workspace_sync_mount.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
import 'package:otpanda_client/offline_totp/workspace_bootstrap.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';
import 'package:otpanda_client/session_contract.dart';

import 'offline_totp/fake_seed_custody.dart';
import 'settings_hub_test.dart' show AccountBridge, pump;

class _PendingBridge extends AccountBridge
    implements UnsyncedWorkBridge, ConfirmedLogoutBridge {
  _PendingBridge(int count, {bool confirmed = true})
    : this.fromQueue(() => count, confirmed: confirmed);

  _PendingBridge.fromQueue(this.readCount, {this.confirmed = true}) {
    status = 'restored';
    clockNow = 100000;
  }

  @override
  int get unsyncedCount => readCount();
  final int Function() readCount;
  final bool confirmed;
  int attempts = 0;

  @override
  bool get retainsLocalOnLogoutFailure => true;

  @override
  Future<bool> logoutAndWait() async {
    attempts++;
    if (confirmed) logout();
    return confirmed;
  }
}

class _ScopedPendingBridge extends _PendingBridge
    implements ScopedNativeSignOutBridge {
  _ScopedPendingBridge() : super(2);
  final reply = Completer<ScopedSignOutResult>();
  var scopedCalls = 0;

  @override
  bool get canUseProtectedSignOut => true;

  @override
  Future<ScopedSignOutResult> signOutWithProtectedReceipt() async {
    scopedCalls++;
    return reply.future;
  }
}

Future<void> _signOut(WidgetTester t) async {
  final button = find.byKey(const Key('browser-sign-out'));
  if (button.hitTestable().evaluate().isEmpty) {
    await t.scrollUntilVisible(
      button,
      240,
      scrollable: find.byType(Scrollable).first,
    );
  }
  await t.tap(button);
  await t.pumpAndSettle();
}

void main() {
  for (final outcome in [
    ScopedSignOutResult.unconfirmed,
    ScopedSignOutResult.confirmedCleanupPending,
  ]) {
    testWidgets(
      'scoped sign-out keeps the counted warning and displays $outcome honestly',
      (t) async {
        final bridge = _ScopedPendingBridge();
        await pump(t, bridge, navigation: 'settings');
        await _signOut(t);
        expect(bridge.scopedCalls, 0);
        expect(
          find.textContaining('2 changes made on this device'),
          findsOneWidget,
        );
        await t.tap(find.text('Sign out and lose them'));
        await t.pump();
        await t.pump(const Duration(milliseconds: 300));
        expect(bridge.scopedCalls, 1);
        expect(bridge.attempts, 0);
        bridge.reply.complete(outcome);
        await t.pumpAndSettle();
        final resultText = outcome == ScopedSignOutResult.unconfirmed
            ? 'Could not confirm sign-out. Your offline copy was kept.'
            : 'Signed out. Local cleanup is still pending.';
        expect(find.text(resultText), findsOneWidget);
        // The result belongs next to the section it came from, not at the top
        // of the page above Protection.
        expect(
          find.descendant(
            of: find.byKey(const Key('devices-section')),
            matching: find.text(resultText),
          ),
          findsOneWidget,
          reason: 'sign-out result renders inside Devices & sessions',
        );
      },
    );
  }

  testWidgets('counts a queued edit and a queued key through the real mount', (
    t,
  ) async {
    // Production runtime, encrypted queue and mount. Only the native custody,
    // server, and account bridge are fixtures; this never signs out a device.
    final dir = Directory.systemTemp.createTempSync('signout-pending-');
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    final mount = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    addTearDown(() {
      mount.dispose();
      runtime.dispose();
      dir.deleteSync(recursive: true);
    });
    await t.runAsync(() async {
      await runtime.open(
        keys: FakeSecretStore(),
        custody: FakeSeedCustody(),
        namespace: 'workspace',
        path: '${dir.path}/db',
        owner: 'owner',
        install: 'A' * 43,
        epoch: 0,
        admittedFreshWorkspace: true,
        stillLocallyUnlocked: () => true,
      );
      runtime.publishAuthenticated(
        NativeWorkspaceSnapshot(
          ownerId: 'owner',
          installId: 'A' * 43,
          epoch: 0,
          savedAtMs: 59000,
          entries: [const ManagedEntry('owned', 'Mail', 'fixture', true, true)],
          codes: [],
          sources: [],
          unassigned: [],
        ),
      );
      runtime.syncStore!.applyBootstrap(
        WorkspaceBootstrap.parse(
          jsonEncode({
            'revision': 'r1',
            'serverTime': 1,
            'complete': true,
            'tags': [],
            'entries': [
              {
                'entry': 'owned',
                'role': 'owner',
                'incarnation': 'inc1',
                'winners': [],
              },
            ],
          }),
          viewerId: 'owner',
        ),
      );
      expect(mount.queueTextEdit('owned', 'label', 'Work mail'), isTrue);
      expect(
        await mount.addKeysFromText(
          'otpauth://totp/Fixture:synthetic@example.test?'
          'secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Fixture',
        ),
        isNull,
      );
      expect(runtime.syncStore!.pending(), hasLength(1));
      expect(runtime.pendingAddIds, hasLength(1));
    });
    final bridge = _PendingBridge.fromQueue(mount.pendingCount);
    await pump(t, bridge, navigation: 'settings');
    await _signOut(t);
    expect(
      find.textContaining('2 changes made on this device'),
      findsOneWidget,
    );
    expect(bridge.attempts, 0);
    await t.tap(find.text('Stay signed in'));
    await t.pumpAndSettle();
    expect(bridge.attempts, 0);
    expect(mount.pendingCount(), 2);
  });

  testWidgets('one pending change warns before logout and can cancel', (
    t,
  ) async {
    final bridge = _PendingBridge(1);
    await pump(t, bridge, navigation: 'settings');
    await _signOut(t);
    expect(find.textContaining('1 change made on this device'), findsOneWidget);
    expect(bridge.attempts, 0);
    await t.tap(find.text('Stay signed in'));
    await t.pumpAndSettle();
    expect(bridge.attempts, 0);
    expect(bridge.status, 'restored');
  });

  testWidgets('multiple pending changes are counted before confirmed logout', (
    t,
  ) async {
    final bridge = _PendingBridge(3);
    await pump(t, bridge, navigation: 'settings');
    await _signOut(t);
    expect(
      find.textContaining('3 changes made on this device'),
      findsOneWidget,
    );
    expect(bridge.attempts, 0);
    await t.tap(find.text('Sign out and lose them'));
    await t.pumpAndSettle();
    expect(bridge.attempts, 1);
    expect(bridge.status, 'idle');
  });

  testWidgets('an empty queue signs out without a pending-work prompt', (
    t,
  ) async {
    final bridge = _PendingBridge(0);
    await pump(t, bridge, navigation: 'settings');
    await _signOut(t);
    expect(find.byType(AlertDialog), findsNothing);
    expect(bridge.attempts, 1);
    expect(bridge.status, 'idle');
  });

  testWidgets('unconfirmed logout leaves the viewer signed in', (t) async {
    final bridge = _PendingBridge(2, confirmed: false);
    await pump(t, bridge, navigation: 'settings');
    await _signOut(t);
    await t.tap(find.text('Sign out and lose them'));
    await t.pumpAndSettle();
    expect(bridge.attempts, 1);
    expect(bridge.status, 'restored');
    expect(find.textContaining('You are still signed in'), findsOneWidget);
  });

  // Capture-only: writes the rendered page to a PNG so the placement can be
  // inspected. Runs only with --dart-define=CAPTURE_486=true.
  if (const bool.fromEnvironment('CAPTURE_486')) {
    testWidgets('capture: sign-out result renders in Devices & sessions', (
      t,
    ) async {
      final bridge = _ScopedPendingBridge();
      await pump(t, bridge, navigation: 'settings');
      await _signOut(t);
      await t.tap(find.text('Sign out and lose them'));
      await t.pump();
      bridge.reply.complete(ScopedSignOutResult.complete);
      await t.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const Key('devices-section')),
          matching: find.text('Signed out.'),
        ),
        findsOneWidget,
      );
      final layer = t.binding.renderView.debugLayer! as OffsetLayer;
      final image = await layer.toImage(t.binding.renderView.paintBounds);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      final out = File('render-out/486-devices-signout.png')
        ..createSync(recursive: true)
        ..writeAsBytesSync(data!.buffer.asUint8List());
      // ignore: avoid_print
      print('CAPTURE_WRITTEN ${out.path}');
    });
  }
}
