import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/sharing_contract.dart';

import 'browser_account_test.dart' show OwnerHostBridge, ShellSharingTransport;
import 'settings_hub_test.dart' show CountingBridge;

class _PausedSharingBridge extends CountingBridge {
  @override
  Future<void> start(String mode) async {
    status = 'restored';
  }
}

class _BrowserSharingBridge extends OwnerHostBridge {
  _BrowserSharingBridge(this.sharingAvailable);

  @override
  final bool sharingAvailable;
  final sentEpochs = <int>[];
  int epochReads = 0;

  @override
  int get sharingEpoch {
    epochReads++;
    return 17;
  }

  @override
  Future<void> start(String mode) async {
    status = 'restored';
  }

  @override
  Future<SessionResponse> sharingPost(
    String path,
    Map<String, Object?> body,
    int epoch,
  ) {
    sentEpochs.add(epoch);
    return super.sharingPost(path, body, epoch);
  }
}

class _HeldSharing extends ShellSharingTransport {
  final contacts = Completer<SessionResponse>();
  final profiles = Completer<SessionResponse>();
  bool hold = true;

  @override
  Future<SessionResponse> request(
    String path,
    String method,
    Map<String, Object?>? body,
  ) {
    if (hold &&
        (path.endsWith('/contacts/list') || path.endsWith('/profiles/list'))) {
      paths.add(path);
      return path.endsWith('/contacts/list')
          ? contacts.future
          : profiles.future;
    }
    return super.request(path, method, body);
  }
}

void main() {
  for (final enabled in [false, true]) {
    testWidgets('paused browser sharing capability enabled=$enabled', (
      t,
    ) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final b = _BrowserSharingBridge(enabled)
        ..status = 'session-paused'
        ..clockNow = 100000;
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            accountOnly: true,
            workspaceEnabled: false,
            loginEnabled: true,
            clock: () => 100000,
          ),
        ),
      );
      await t.pumpAndSettle();
      final route = find.byKey(const Key('settings-settings/sharing'));
      expect(find.byKey(const Key('settings-offline')), findsOneWidget);
      expect(route, enabled ? findsOneWidget : findsNothing);
      expect(
        b.epochReads,
        0,
        reason: 'offline Settings never constructs a live client',
      );
      if (enabled) {
        await t.tap(route);
        await t.pumpAndSettle();
        expect(find.text('Share with people'), findsOneWidget);
        expect(find.text('Machine access'), findsOneWidget);
        expect(find.byKey(const Key('sharing-page')), findsNothing);
        expect(b.transport.paths, isEmpty);
        expect(b.epochReads, 0);
        await t.tap(find.text('Continue session'));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('sharing-page')), findsOneWidget);
        expect(b.transport.paths, hasLength(4));
        expect(b.sentEpochs, [17, 17, 17, 17]);
      } else {
        await t.tap(find.text('Continue session'));
        await t.pumpAndSettle();
        expect(route, findsNothing);
        expect(b.transport.paths, isEmpty);
      }
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets(
    'sharing Settings waits for the session without reads or errors',
    (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final b = _PausedSharingBridge()
        ..status = 'session-paused'
        ..clockNow = 100000;
      final sharing = ShellSharingTransport();
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            sharingClient: SharingClient(sharing),
            accountOnly: true,
            loginEnabled: true,
            workspaceEnabled: false,
            clock: () => 100000,
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('settings-settings/sharing')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('settings-offline')), findsOneWidget);
      expect(sharing.paths, isEmpty);
      expect(find.text('Share with people'), findsOneWidget);
      expect(find.text('Machine access'), findsOneWidget);
      for (final label in [
        'Invite someone with a link',
        'Share with an email address',
        'New machine profile',
      ]) {
        final f = find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
        );
        expect(t.widget<ButtonStyleButton>(f).onPressed, isNull);
      }
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byKey(const Key('load-error')), findsNothing);
      expect(find.byKey(const Key('machine-error')), findsNothing);
      expect(find.byKey(const Key('no-contacts')), findsNothing);

      await t.tap(find.text('Continue session'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('settings-offline')), findsNothing);
      expect(find.byKey(const Key('sharing-page')), findsOneWidget);
      expect(sharing.paths, hasLength(4));
      final endpoints = sharing.paths.map(
        (s) => s.split('/').reversed.take(2).toList().reversed.join('/'),
      );
      expect(
        endpoints,
        unorderedEquals([
          'contacts/list',
          'invite/list',
          'profiles/list',
          'entries/list',
        ]),
      );
      expect(find.byKey(const Key('no-contacts')), findsOneWidget);
      await t.pump(const Duration(seconds: 3));
      expect(sharing.paths, hasLength(4), reason: 'one refresh per section');
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('outage stops follow-up reads from a retired sharing page', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final b = _PausedSharingBridge()
      ..status = 'restored'
      ..clockNow = 100000;
    final sharing = _HeldSharing();
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          sharingClient: SharingClient(sharing),
          accountOnly: true,
          workspaceEnabled: false,
          loginEnabled: true,
          clock: () => 100000,
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('settings-settings/sharing')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(sharing.paths, hasLength(2));
    b.status = 'session-paused';
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      t.binding.handleAppLifecycleStateChanged(state);
    }
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('settings-offline')), findsOneWidget);
    expect(find.byKey(const Key('sharing-page')), findsNothing);
    sharing.hold = false;
    sharing.contacts.complete(const SessionResponse(200, '{"contacts":[]}'));
    sharing.profiles.complete(const SessionResponse(200, '{"profiles":[]}'));
    await t.pumpAndSettle();
    expect(
      sharing.paths,
      hasLength(2),
      reason: 'no invite or entry follow-up while offline',
    );
    expect(find.byKey(const Key('no-contacts')), findsNothing);
    await t.tap(find.text('Continue session'));
    await t.pumpAndSettle();
    expect(sharing.paths, hasLength(6));
    expect(find.byKey(const Key('no-contacts')), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
}
