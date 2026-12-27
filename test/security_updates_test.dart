import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/google_link.dart';
import 'package:otpanda_client/settings_hub.dart';

import 'browser_account_test.dart' show Bridge;

class SecurityBridge extends Bridge implements AuthEntryBridge, RealtimeBridge {
  @override
  String get email => "";
  @override
  String get pendingLabel => "";
  int checks = 0;
  int subscribed = 0, unsubscribed = 0;
  final listeners = <void Function(String)>[];
  @override
  void Function() realtimeSubscribe(void Function(String reason) listener) {
    subscribed++;
    listeners.add(listener);
    return () {
      unsubscribed++;
      listeners.remove(listener);
    };
  }

  void hint([String reason = 'changed']) {
    for (final l in [...listeners]) {
      l(reason);
    }
  }

  bool fail = false;
  List<Map<String, Object>> pending = [];
  Completer<String>? held;
  @override
  Future<String> security(
    String action, [
    bool enabled = false,
    String pendingId = '',
  ]) async {
    if (action != 'status') throw StateError('no automatic mutation');
    checks++;
    if (held != null) return held!.future;
    if (fail) throw StateError('offline');
    return jsonEncode({'enabled': true, 'pending': pending, 'changes': []});
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ActionSecurityBridge extends SecurityBridge {
  Completer<void>? action;
  int overviewReads = 0;
  @override
  Future<SessionResponse> read(String path) async {
    if (path == '/v1/manage/account') {
      overviewReads++;
      return SessionResponse(
        200,
        jsonEncode({
          'email': 'fixture@example.test',
          'passkeys': 1,
          'google': true,
          'recoveryDevices': 0,
        }),
      );
    }
    return super.read(path);
  }

  @override
  Future<String> security(
    String kind, [
    bool enabled = false,
    String pendingId = '',
  ]) async {
    if (kind == 'toggle') {
      await action?.future;
      pending = [];
      return '{}';
    }
    return super.security(kind, enabled, pendingId);
  }
}

class SignInMethodsBridge extends ActionSecurityBridge
    implements GoogleConnectBridge, GoogleLinkBridge {
  int passkeyCount = 0;
  bool linked = true;
  Object? overviewName, overviewPicture;
  SessionResponse? overviewResponse;

  @override
  Future<SessionResponse> read(String path) async {
    if (path == '/v1/manage/account') {
      overviewReads++;
      final response = overviewResponse;
      if (response != null) return response;
      return SessionResponse(
        200,
        jsonEncode({
          'email': 'fixture@example.test',
          'passkeys': passkeyCount,
          'google': linked,
          'recoveryDevices': 0,
          'name': overviewName,
          'picture': overviewPicture,
        }),
      );
    }
    return super.read(path);
  }

  @override
  bool get googleConnectAvailable => true;
  @override
  bool get googleDisconnectAvailable => true;
  @override
  String takeGoogleLinkResult() => '';
  @override
  Future<String> connectGoogle() async => throw StateError('Read-only fixture');
  @override
  Future<void> disconnectGoogle() async =>
      throw StateError('Read-only fixture');
}

class HeldOverviewBridge extends ActionSecurityBridge {
  Completer<SessionResponse>? heldOverview;
  @override
  Future<SessionResponse> read(String path) {
    if (path == '/v1/manage/account' && heldOverview != null) {
      overviewReads++;
      return heldOverview!.future;
    }
    return super.read(path);
  }
}

Future<void> open(
  WidgetTester t,
  SecurityBridge b, [
  int Function()? clock,
]) async {
  await t.pumpWidget(
    MaterialApp(
      home: BrowserAccountPage(
        bridge: b,
        clock: clock ?? () => 100000,
        accountOnly: true,
        navigation: 'settings/account-security',
        loginEnabled: true,
      ),
    ),
  );
  await t.pumpAndSettle();
}

void main() {
  testWidgets('equal quiet account overview does not rebuild Settings', (
    t,
  ) async {
    final b = SignInMethodsBridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..passkeyCount = 1
      ..overviewName = 'Fixture Name';
    await open(t, b);
    final hub = find.byType(SettingsHub);
    final before = t.widget<SettingsHub>(hub);
    final reads = b.overviewReads;
    final dynamic state = t.state(find.byType(BrowserAccountPage));
    await (state.refreshOverviewQuietly() as Future<void>);
    await t.pumpAndSettle();
    expect(b.overviewReads, reads + 1);
    expect(t.widget<SettingsHub>(hub), same(before));
    b.overviewName = 'Updated Fixture';
    await (state.refreshOverviewQuietly() as Future<void>);
    await t.pumpAndSettle();
    expect(t.widget<SettingsHub>(hub).name, 'Updated Fixture');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('malformed optional profile fields do not break Settings', (
    t,
  ) async {
    final b = SignInMethodsBridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..passkeyCount = 1;
    await open(t, b);
    b.overviewName = 17;
    b.overviewPicture = {'unexpected': true};
    final dynamic state = t.state(find.byType(BrowserAccountPage));
    await (state.refreshOverviewQuietly() as Future<void>);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    final hub = t.widget<SettingsHub>(find.byType(SettingsHub));
    expect(hub.email, 'fixture@example.test');
    expect(hub.name, isNull);
    expect(hub.googlePicture, isNull);
    expect(find.text('1 registered'), findsOneWidget);
    expect(find.text('Connected'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('quiet overview keeps stale data then marks it fresh again', (
    t,
  ) async {
    final b = SignInMethodsBridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..passkeyCount = 1;
    await open(t, b);
    final dynamic state = t.state(find.byType(BrowserAccountPage));
    final stale = find.byKey(const Key('overview-stale'));
    expect(stale, findsNothing);

    b.overviewResponse = SessionResponse(
      200,
      jsonEncode({
        'email': 'not-the-current-view@example.test',
        'passkeys': '1',
        'google': false,
        'recoveryDevices': 0,
      }),
    );
    await (state.refreshOverviewQuietly() as Future<void>);
    await t.pumpAndSettle();
    expect(stale, findsOneWidget);
    expect(
      t.widget<SettingsHub>(find.byType(SettingsHub)).email,
      'fixture@example.test',
    );
    expect(find.text('1 registered'), findsOneWidget);
    expect(find.text('Connected'), findsOneWidget);

    b.overviewResponse = null;
    await (state.refreshOverviewQuietly() as Future<void>);
    await t.pumpAndSettle();
    expect(stale, findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('quiet overview expiration replaces mounted Settings', (t) async {
    final b = SignInMethodsBridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..passkeyCount = 1;
    await open(t, b);
    expect(find.byType(SettingsHub), findsOneWidget);
    final dynamic state = t.state(find.byType(BrowserAccountPage));
    b.overviewResponse = SessionResponse(401, '{}');
    await (state.refreshOverviewQuietly() as Future<void>);
    await t.pumpAndSettle();
    expect(find.byType(SettingsHub), findsNothing);
    expect(find.text('Browser access expired. Sign in again.'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('quiet read updates mounted Google and passkey presentation', (
    t,
  ) async {
    final b = SignInMethodsBridge()
      ..status = 'restored'
      ..clockNow = 100000;
    await open(t, b);
    expect(find.text('0 registered'), findsOneWidget);
    expect(
      find.text('Sign in with Google again to add a passkey'),
      findsOneWidget,
    );
    OutlinedButton action(String label) =>
        t.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, label));
    expect(action('Disconnect').onPressed, isNull);

    b.passkeyCount = 1;
    b.hint();
    await t.pumpAndSettle();
    expect(find.text('1 registered'), findsOneWidget);
    expect(find.text('Connected'), findsOneWidget);
    expect(
      find.text('Sign in with Google again to add a passkey'),
      findsNothing,
    );
    expect(action('Disconnect').onPressed, isNotNull);

    b.linked = false;
    await t.pump(const Duration(seconds: 1));
    b.hint();
    await t.pumpAndSettle();
    expect(find.text('Not connected'), findsOneWidget);
    expect(find.text('Disconnect'), findsNothing);
    expect(action('Connect').onPressed, isNotNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a paused session shows one offline status card and a static, disabled extra verification row',
    (t) async {
      final b = SecurityBridge()
        ..status = 'session-paused'
        ..clockNow = 100000;
      await open(t, b);
      // The single status indicator, in the app's standard status-card style.
      expect(find.text("You're offline."), findsOneWidget);
      expect(find.byKey(const Key('settings-offline')), findsOneWidget);
      // The row is there with its copy, but nothing spins and nothing errors.
      expect(find.text('Extra verification on new devices'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('Verification settings could not load.'), findsNothing);
      expect(
        find.textContaining('Remembered devices skip this extra check'),
        findsOneWidget,
      );
      // No read starts while offline; the tick starts one once restored.
      expect(b.checks, 0);
      // Server-backed controls stay blocked; local controls may use separate
      // gates. Assert coverage of the controls rather than the gate count.
      final gates = find.byKey(const Key('offline-gate-blocker'));
      for (final control in [
        find.text('Extra verification on new devices'),
        find.byKey(const Key('settings-passkeys-row')),
      ]) {
        expect(find.ancestor(of: control, matching: gates), findsOneWidget);
      }
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'first security read failure leaves a retry state, not a loading skeleton',
    (t) async {
      final b = SecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..fail = true;
      await open(t, b);
      expect(
        find.text('Verification settings could not load.'),
        findsOneWidget,
      );
      final before = b.checks;
      b.fail = false;
      await t.tap(find.text('Retry'));
      await t.pumpAndSettle();
      expect(b.checks, before + 1);
      expect(find.text('Verification settings could not load.'), findsNothing);
      expect(
        t.widget<SwitchListTile>(find.byType(SwitchListTile).first).value,
        isTrue,
      );
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'security hints update the page at once; the 30s fallback is unchanged',
    (t) async {
      final b = SecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000;
      await open(t, b);
      final base = b.checks;
      expect(
        base,
        1,
        reason: 'one first load, subscribed before it, no duplicate catch-up',
      );
      expect(b.subscribed, 1);
      expect(find.text('Check for sign-in requests'), findsNothing);
      b.pending = [
        {'pendingId': 'abcdef123', 'createdAt': 100000},
      ];
      await t.pump(const Duration(seconds: 20));
      expect(b.checks, base, reason: 'before the unchanged 30s fallback tick');
      b.hint();
      await t.pumpAndSettle();
      expect(b.checks, base + 1);
      expect(
        find.text('New-device sign-in request'),
        findsNothing,
      ); // Home only
      expect(find.text('Approve sign-in'), findsNothing);
      b.fail = true;
      b.hint();
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(
        find.text('New-device sign-in request'),
        findsNothing,
      ); // Home only
      expect(
        find.text('Verification settings could not refresh.'),
        findsNothing,
      );
      b.fail = false;
      b.pending = [];
      b.hint('connect'); // reconnect closes the gap
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.text('New-device sign-in request'), findsNothing);
      final before = b.checks;
      b.hint('connection-lost');
      b.hint('connection-restored');
      await t.pumpAndSettle();
      expect(b.checks, before, reason: 'connection state alone reads nothing');
      await t.pumpWidget(const SizedBox());
      expect(b.unsubscribed, b.subscribed);
    },
  );
  testWidgets(
    'the existing 30s security fallback still reads once per interval with no hint',
    (t) async {
      final b = SecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000;
      await open(t, b);
      final base = b.checks;
      await t.pump(const Duration(seconds: 31));
      await t.pumpAndSettle();
      expect(
        b.checks,
        base + 1,
        reason: 'unchanged fallback, not removed in this split',
      );
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('hints coalesce to one in flight plus one trailing read', (
    t,
  ) async {
    final b = SecurityBridge()
      ..status = 'restored'
      ..clockNow = 100000;
    await open(t, b);
    b.held = Completer<String>();
    for (var i = 0; i < 5; i++) {
      b.hint();
    }
    await t.pump(const Duration(seconds: 2));
    expect(b.checks, 2, reason: 'one in flight');
    final h = b.held!;
    b.held = null;
    h.complete(jsonEncode({'enabled': true, 'pending': [], 'changes': []}));
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(b.checks, 3, reason: 'exactly one trailing read');
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('a request disappears at its own expiresAt without any request', (
    t,
  ) async {
    var now = 100000;
    final b = SecurityBridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..pending = [
        {'pendingId': 'abcdef123', 'createdAt': 100000, 'expiresAt': 130000},
      ];
    await open(t, b, () => now);
    expect(find.text('New-device sign-in request'), findsNothing); // Home only
    now = 130001;
    await t.pump(const Duration(seconds: 2));
    expect(find.text('New-device sign-in request'), findsNothing);
    expect(b.checks, 1);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'leaving the page unsubscribes, entering reads once and listens',
    (t) async {
      final b = SecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000;
      t.view.physicalSize = const Size(800, 1400);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await open(t, b);
      await t.tap(find.text('About'));
      await t.pumpAndSettle();
      expect(b.listeners, isEmpty);
      final before = b.checks;
      b.hint();
      await t.pump(const Duration(seconds: 20));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(b.checks, before, reason: 'nothing offscreen');
      await t.tap(find.text('Account & security'));
      await t.pumpAndSettle();
      expect(b.checks, before + 1, reason: 'entry reads once');
      expect(b.listeners.length, 1);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('a hint during the very first read is not lost', (t) async {
    final b = SecurityBridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..held = Completer<String>();
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          clock: () => 100000,
          accountOnly: true,
          navigation: 'settings/account-security',
          loginEnabled: true,
        ),
      ),
    );
    await t.pump(const Duration(milliseconds: 100));
    expect(b.checks, 1);
    expect(b.listeners.length, 1, reason: 'subscribed before the read');
    b.hint();
    final h = b.held!;
    b.held = null;
    h.complete(jsonEncode({'enabled': true, 'pending': [], 'changes': []}));
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(b.checks, 2, reason: 'exactly one trailing read for the hint');
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('a page shown before status is restored subscribes on restore', (
    t,
  ) async {
    final b = SecurityBridge()
      ..status = 'authenticating'
      ..clockNow = 100000;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          clock: () => 100000,
          accountOnly: true,
          navigation: 'settings/account-security',
          loginEnabled: true,
        ),
      ),
    );
    await t.pump(
      const Duration(milliseconds: 100),
    ); // bounded: a spinner never settles
    expect(b.listeners, isEmpty, reason: 'not restored yet');
    b.status = 'restored';
    await t.pump(const Duration(seconds: 3));
    await t.pump(const Duration(milliseconds: 100));
    expect(b.listeners.length, 1, reason: 'subscribed on the transition');
    await t.pumpWidget(const SizedBox());
    expect(b.unsubscribed, b.subscribed);
  });
  testWidgets(
    'a hint while a user action runs gets one quiet overview catch-up',
    (t) async {
      t.view.physicalSize = const Size(1280, 1200);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final b = ActionSecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..pending = [
          {'pendingId': 'abcdef123', 'createdAt': 100000},
        ];
      await open(t, b);
      final before = b.overviewReads;
      b.action = Completer<void>();
      await t.ensureVisible(find.byType(SwitchListTile));
      await t.tap(find.byType(SwitchListTile));
      await t.pumpAndSettle();
      await t.tap(find.text('Turn off'));
      await t.pump();
      b.hint();
      await t.pump(const Duration(milliseconds: 100));
      expect(
        b.overviewReads,
        before,
        reason: 'no overlapping overview during the user action',
      );
      b.action!.complete();
      await t.pumpAndSettle();
      expect(
        b.overviewReads,
        before + 2,
        reason: 'action refresh plus exactly one queued quiet catch-up',
      );
      expect(find.text('New-device sign-in request'), findsNothing);
      final after = b.overviewReads;
      await t.pump(const Duration(seconds: 20));
      expect(
        b.overviewReads,
        after,
        reason: 'no extra overview read after the single catch-up',
      );
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('hint during Account entry read gets one quiet catch-up', (
    t,
  ) async {
    final b = HeldOverviewBridge()
      ..status = 'restored'
      ..clockNow = 100000;
    await open(t, b);
    final before = b.overviewReads;
    final gate = Completer<SessionResponse>();
    b.heldOverview = gate;
    final dynamic state = t.state(find.byType(BrowserAccountPage));
    final entry = state.ensureOverview() as Future<void>;
    await t.pump();
    expect(b.overviewReads, before + 1);
    b.hint();
    await t.pump(const Duration(milliseconds: 100));
    expect(b.overviewReads, before + 1, reason: 'no overlapping read');
    b.heldOverview = null;
    gate.complete(
      SessionResponse(
        200,
        jsonEncode({
          'email': 'fixture@example.test',
          'passkeys': 1,
          'google': true,
          'recoveryDevices': 0,
        }),
      ),
    );
    await entry;
    await t.pumpAndSettle();
    expect(
      b.overviewReads,
      before + 2,
      reason: 'one trailing overview read after Account entry',
    );
    await t.pump(const Duration(seconds: 5));
    expect(b.overviewReads, before + 2);
    await t.pumpWidget(const SizedBox());
  });
  for (final result in [401, 503]) {
    testWidgets('hint during Account entry ending $result is bounded', (
      t,
    ) async {
      final b = HeldOverviewBridge()
        ..status = 'restored'
        ..clockNow = 100000;
      await open(t, b);
      final before = b.overviewReads;
      final gate = Completer<SessionResponse>();
      b.heldOverview = gate;
      final dynamic state = t.state(find.byType(BrowserAccountPage));
      final entry = state.ensureOverview() as Future<void>;
      await t.pump();
      b.hint();
      await t.pump(const Duration(milliseconds: 100));
      b.heldOverview = null;
      gate.complete(SessionResponse(result, '{}'));
      await entry;
      await t.pumpAndSettle();
      expect(
        b.overviewReads,
        before + (result == 401 ? 1 : 2),
        reason: '401 ends session; transient failure earns one catch-up',
      );
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('disposed Account entry never drains queued hint', (t) async {
    final b = HeldOverviewBridge()
      ..status = 'restored'
      ..clockNow = 100000;
    await open(t, b);
    final before = b.overviewReads;
    final gate = Completer<SessionResponse>();
    b.heldOverview = gate;
    final dynamic state = t.state(find.byType(BrowserAccountPage));
    final entry = state.ensureOverview() as Future<void>;
    await t.pump();
    b.hint();
    await t.pump(const Duration(milliseconds: 100));
    await t.pumpWidget(const SizedBox());
    b.heldOverview = null;
    gate.complete(const SessionResponse(503, '{}'));
    await entry;
    await t.pumpAndSettle();
    expect(b.overviewReads, before + 1);
    expect(t.takeException(), isNull);
  });
  testWidgets(
    'queued overview drain guards and identity reset are idempotent',
    (t) async {
      final b = ActionSecurityBridge()
        ..status = 'restored'
        ..clockNow = 100000;
      await open(t, b);
      final dynamic state = t.state(find.byType(BrowserAccountPage));
      final before = b.overviewReads;
      final epoch = state.revision as int;
      state.overviewAgain = true;
      state.busy = true;
      state.drainOverviewAgain(epoch);
      expect(b.overviewReads, before);
      state.busy = false;
      state.drainOverviewAgain(epoch - 1);
      expect(b.overviewReads, before);
      state.status = 'sign-in-required';
      state.drainOverviewAgain(epoch);
      expect(b.overviewReads, before);
      state.status = 'restored';
      state.drainOverviewAgain(epoch);
      state.drainOverviewAgain(epoch);
      await t.pumpAndSettle();
      expect(b.overviewReads, before + 1);
      state.overviewAgain = true;
      state.resetIdentity();
      expect(state.overviewAgain, isFalse);
      state.drainOverviewAgain(epoch);
      await t.pump();
      expect(b.overviewReads, before + 1);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('late status cannot reappear after signout', (t) async {
    final b = SecurityBridge()
      ..status = 'restored'
      ..clockNow = 100000;
    await open(t, b);
    b.held = Completer<String>();
    b.hint();
    await t.pump(const Duration(seconds: 2));
    b.logout();
    b.held!.complete(
      jsonEncode({
        'enabled': true,
        'pending': [
          {'pendingId': 'abcdef123', 'createdAt': 100000},
        ],
        'changes': [],
      }),
    );
    await t.pumpAndSettle();
    expect(find.text('New-device sign-in request'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
