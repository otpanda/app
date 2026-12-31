import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/lost_access_page.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/otp_error.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/recovery_contract.dart';
import 'package:otpanda_client/recovery_panel.dart';

import 'theme_screens_test.dart' show fonts, shot;

class FakeRecovery implements RecoveryBridge {
  RecoveryStatus state;
  final List<String> log = [];
  bool failChange = false, failVerify = false, failComplete = false;
  bool unknownChange = false, unknownComplete = false;
  FakeRecovery(this.state);
  @override
  bool get recoveryAvailable => true;
  @override
  bool get enrolledClientApprovalAvailable => false;
  Future<RecoveryStatus> Function()? statusReader;
  @override
  Future<RecoveryStatus> recoveryStatus() =>
      statusReader?.call() ?? Future.value(state);
  @override
  Future<void> recoveryChange(RecoveryChange c) async {
    log.add('change:${c.kind.wire}:${c.target}:${c.warningAccepted}');
    if (failChange) throw const RecoveryRefused();
    if (unknownChange) throw const RecoveryOutcomeUnknown();
  }

  @override
  Future<void> recoveryCancelRequest(String id) async => log.add('cancel:$id');
  @override
  Future<void> emailRecoveryStart(String email) async =>
      log.add('start:$email');
  @override
  Future<DateTime> emailRecoveryVerify(String email, String code) async {
    log.add('verify:$email:$code');
    if (failVerify) throw Exception('bad');
    return DateTime.utc(2026, 12, 2, 9);
  }

  @override
  Future<void> emailRecoverySendCompletionCode(String email) async =>
      log.add('complete-code:$email');
  @override
  Future<void> emailRecoveryComplete(String email, String code) async {
    log.add('complete:$email:$code');
    if (failComplete) throw const RecoveryRefused();
    if (unknownComplete) throw const RecoveryOutcomeUnknown();
  }
}

class _PendingRecoverySend extends FakeRecovery {
  final reply = Completer<void>();
  int sends = 0;
  _PendingRecoverySend(super.state);

  @override
  Future<void> emailRecoveryStart(String email) {
    sends++;
    return reply.future;
  }
}

RecoveryStatus st({
  bool on = false,
  bool blocked = false,
  int keys = 2,
  EmailRecoveryRequest? req,
}) => RecoveryStatus(
  escapeEnabled: on,
  blockedByGoogleProtection: blocked,
  delayDays: 7,
  passkeys: [
    for (var i = 0; i < keys; i++)
      RecoveryPasskey('k$i', 1700000000000 + i, null),
  ],
  sessions: const [
    RecoverySession('d1', 'web', 1700000000000, null, true),
    RecoverySession('d2', 'android', 1700000100000, 1700000200000, false),
  ],
  request: req,
);

Future<void> panel(WidgetTester t, FakeRecovery f) async {
  t.view.physicalSize = const Size(400, 1800);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: RecoveryPanel(key: UniqueKey(), bridge: f),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
}

void main() {
  testWidgets('loading email tile keeps static text; only the state loads', (
    t,
  ) async {
    final hold = Completer<RecoveryStatus>();
    final f = FakeRecovery(st());
    var held = true;
    f.statusReader = () => held ? hold.future : Future.value(f.state);
    t.view.physicalSize = const Size(400, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RecoveryPanel(
              key: UniqueKey(),
              bridge: f,
              sectionCard: (title, children) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [Text(title), ...children],
              ),
            ),
          ),
        ),
      ),
    );
    void expectPersistentProtectionNotice() {
      final notice = find.widgetWithText(OtpNotice, recoveryProtectionNotice);
      expect(notice, findsOneWidget);
      expect(
        find.descendant(of: notice, matching: find.byTooltip('Dismiss')),
        findsNothing,
      );
      expect(
        t.widget<OtpNotice>(notice).effectiveDismiss,
        OtpNoticeDismiss.persistent,
      );
    }

    await t.pump();
    expectPersistentProtectionNotice();
    expect(find.text('Email-only recovery'), findsOneWidget);
    expect(
      find.textContaining('The 7-day wait starts after verification.'),
      findsOneWidget,
    );
    expect(
      find.text('Approval from another enrolled device is unavailable.'),
      findsOneWidget,
    );
    expect(find.byType(CircularProgressIndicator), findsWidgets);
    expect(
      find.widgetWithText(SwitchListTile, 'Email-only recovery'),
      findsNothing,
    );
    held = false;
    hold.complete(f.state);
    await t.pumpAndSettle();
    expectPersistentProtectionNotice();
    await t.pump(const Duration(seconds: 5));
    expectPersistentProtectionNotice();
    expect(
      t
          .widget<SwitchListTile>(
            find.widgetWithText(SwitchListTile, 'Email-only recovery'),
          )
          .value,
      false,
    );
  });

  test('status parser is strict', () {
    expect(() => RecoveryStatus.fromJson({'x': 1}), throwsFormatException);
    final s = RecoveryStatus.fromJson({
      'emailEscape': {
        'enabled': false,
        'delayDays': 7,
        'blockedByGoogleProtection': true,
      },
      'passkeys': [
        {'id': 'a', 'createdAt': 1, 'lastUsedAt': null},
      ],
      'sessions': [
        {
          'id': 'd',
          'clientKind': 'web',
          'createdAt': 2,
          'lastUsedAt': 3,
          'current': true,
        },
      ],
      'changes': [],
      'emailRecoveryRequest': {
        'requestId': 'r',
        'requestedAt': 1,
        'availableAt': 2,
        'waiting': true,
      },
    });
    expect(s.blockedByGoogleProtection, true);
    expect(s.request!.requestId, 'r');
    expect(
      RecoveryStatus.fromJson({
        'emailEscape': {'enabled': false, 'delayDays': 7},
        'passkeys': [],
        'sessions': [],
        'emailRecoveryRequest': null,
      }).request,
      isNull,
    );
    expect(
      () => RecoveryStatus.fromJson({
        'emailEscape': {'enabled': false, 'delayDays': '7'},
        'passkeys': [],
        'sessions': [],
      }),
      throwsFormatException,
    );
  });

  testWidgets('off by default; enabling needs the warning checkbox', (t) async {
    final f = FakeRecovery(st());
    await panel(t, f);
    expect(t.widget<SwitchListTile>(find.byType(SwitchListTile)).value, false);
    await t.tap(find.byType(Switch));
    await t.pumpAndSettle();
    expect(find.text('Allow email-only recovery?'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('7-day wait'),
      ),
      findsOneWidget,
    );
    await t.tap(find.text('Turn on'), warnIfMissed: false);
    await t.pumpAndSettle();
    expect(f.log, isEmpty); // disabled until acknowledged
    await t.tap(find.byType(CheckboxListTile));
    await t.pump();
    await t.tap(find.text('Turn on'));
    await t.pumpAndSettle();
    expect(f.log, ['change:email-escape-on:null:true']);
    // The switch carries the state: no extra "is on" notice.
    expect(find.text('Email-only recovery is on.'), findsNothing);
    expect(find.byKey(const Key('recovery-message')), findsNothing);
  });

  testWidgets(
    'completed same-session refresh invalidates open recovery consent',
    (t) async {
      final bridge = FakeRecovery(st());
      final trigger = ChangeNotifier();
      final refresh = Completer<RecoveryStatus>();
      var reads = 0;
      bridge.statusReader = () =>
          ++reads == 2 ? refresh.future : Future.value(bridge.state);
      addTearDown(trigger.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecoveryPanel(
              bridge: bridge,
              refreshListenable: trigger,
              sections: const {RecoverySection.emailRecovery},
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final setting = find.widgetWithText(
        SwitchListTile,
        'Email-only recovery',
      );
      await t.tap(setting);
      await t.pumpAndSettle();
      expect(find.textContaining('after a 7-day wait'), findsOneWidget);
      await t.tap(find.byType(CheckboxListTile));
      await t.pumpAndSettle();
      trigger.notifyListeners();
      await t.pump();
      expect(reads, 2);
      final old = bridge.state;
      bridge.state = RecoveryStatus(
        escapeEnabled: false,
        blockedByGoogleProtection: false,
        delayDays: 14,
        passkeys: old.passkeys,
        sessions: old.sessions,
        request: null,
      );
      refresh.complete(bridge.state);
      await t.pumpAndSettle();
      await t.tap(find.text('Turn on'));
      await t.pumpAndSettle();
      expect(
        bridge.log,
        isEmpty,
        reason: 'the prior risk disclosure is not consent to the latest status',
      );
      await t.tap(setting);
      await t.pumpAndSettle();
      expect(find.textContaining('after a 14-day wait'), findsOneWidget);
      await t.tap(find.byType(CheckboxListTile));
      await t.pumpAndSettle();
      await t.tap(find.text('Turn on'));
      await t.pumpAndSettle();
      expect(bridge.log, ['change:email-escape-on:null:true']);
    },
  );

  testWidgets('extra verification does not block turning recovery on', (
    t,
  ) async {
    final f = FakeRecovery(st(blocked: true));
    await panel(t, f);
    expect(
      t.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
      isNotNull,
    );
    expect(find.textContaining('cannot be on together'), findsNothing);
  });

  // #488: the guidance card explains how the two protections interact. It is
  // not transient, so it must not offer a dismiss control that only hides it
  // until the next page load.
  testWidgets('the protection guidance card has no dismiss control', (t) async {
    await panel(t, FakeRecovery(st(on: true)));
    final notice = find.ancestor(
      of: find.textContaining('If Email-only recovery is on'),
      matching: find.byType(OtpNotice),
    );
    expect(notice, findsOneWidget);
    expect(
      find.descendant(
        of: notice,
        matching: find.byWidgetPredicate(
          (w) =>
              w is CustomPaint &&
              w.painter.runtimeType.toString() == '_NoticeClosePainter',
        ),
      ),
      findsNothing,
    );
  });

  testWidgets(
    'enabled recovery has one plain notice about the seven-day path',
    (t) async {
      await panel(t, FakeRecovery(st(on: true)));
      expect(
        find.textContaining('If Email-only recovery is on'),
        findsOneWidget,
      );
      expect(
        find.textContaining('without a passkey or signed-in device'),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          'anyone with access to your email can request recovery',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('After the 7-day wait'), findsOneWidget);
      expect(
        find.textContaining('regain access by creating a new passkey'),
        findsOneWidget,
      );
    },
  );

  testWidgets('turning off asks and sends exact kind', (t) async {
    final f = FakeRecovery(st(on: true));
    await panel(t, f);
    await t.tap(find.byType(Switch));
    await t.pumpAndSettle();
    await t.tap(find.text('Turn off'));
    await t.pumpAndSettle();
    expect(f.log, ['change:email-escape-off:null:false']);
    expect(find.text('Email-only recovery is off.'), findsNothing);
    expect(find.byKey(const Key('recovery-message')), findsNothing);
  });

  testWidgets(
    'passkey remove targets one key; a single key is not removable here',
    (t) async {
      final one = FakeRecovery(st(keys: 1));
      await panel(t, one);
      // No inline limitation text; the reason shows only when delete is tapped.
      expect(find.textContaining('only passkey'), findsNothing);
      expect(find.textContaining('different passkey'), findsNothing);
      await t.tap(find.widgetWithIcon(IconButton, Icons.delete_outline).first);
      await t.pumpAndSettle();
      expect(find.text('This is your only passkey'), findsOneWidget);
      expect(find.textContaining('Add another passkey first'), findsOneWidget);
      await t.tap(find.text('OK'));
      await t.pumpAndSettle();
      expect(find.text('This is your only passkey'), findsNothing);
      expect(one.log.where((l) => l.startsWith('change')), isEmpty);
      final f = FakeRecovery(st());
      await panel(t, f);
      await t.tap(find.byTooltip('Remove passkey').first);
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, 'Remove'));
      await t.pumpAndSettle();
      expect(f.log.single, 'change:passkey-revoke:k0:false');
      f.log.clear();
      expect(find.byTooltip('Sign out this device'), findsOneWidget);
      await t.tap(find.byTooltip('Sign out this device'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, 'Sign out'));
      await t.pumpAndSettle();
      expect(f.log.single, 'change:session-revoke:d2:false');
    },
  );

  testWidgets('device sign-out warns about unsynced changes without a count', (
    t,
  ) async {
    final f = FakeRecovery(st());
    await panel(t, f);
    final action = find.byTooltip('Sign out this device');
    await t.tap(action);
    await t.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    expect(find.text('Sign out this device?'), findsOneWidget);
    expect(
      find.descendant(
        of: dialog,
        matching: find.text(
          'Synced data stays in your account. '
          "Changes that haven't synced from this device may be lost.",
        ),
      ),
      findsOneWidget,
    );
    expect(f.log, isEmpty);
    await t.tap(find.widgetWithText(TextButton, 'Cancel'));
    await t.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(f.log, isEmpty);
    await t.tap(action);
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(FilledButton, 'Sign out'));
    await t.pumpAndSettle();
    expect(f.log, ['change:session-revoke:d2:false']);
  });

  testWidgets('device sign-out feedback stays in Devices and sessions', (
    t,
  ) async {
    final f = FakeRecovery(st());
    t.view.physicalSize = const Size(390, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    const protectionKey = Key('fixture-protection-section');
    const devicesKey = Key('fixture-devices-section');
    Widget section(Key key, String title, List<Widget> children) =>
        Column(key: key, children: [Text(title), ...children]);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RecoveryPanel(
              bridge: f,
              sections: const {
                RecoverySection.emailRecovery,
                RecoverySection.devices,
              },
              sectionCard: (title, children) =>
                  section(protectionKey, title, children),
              devicesCard: (children) =>
                  section(devicesKey, 'Devices & sessions', children),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Sign out this device'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(FilledButton, 'Sign out'));
    await t.pumpAndSettle();
    expect(f.log.single, 'change:session-revoke:d2:false');
    final message = find.text('Device signed out.');
    expect(message, findsOneWidget);
    expect(
      find.descendant(of: find.byKey(devicesKey), matching: message),
      findsOneWidget,
    );
    expect(
      find.descendant(of: find.byKey(protectionKey), matching: message),
      findsNothing,
    );
    expect(
      t.getTopLeft(message).dy,
      lessThan(t.getTopLeft(find.byTooltip('Sign out this device')).dy),
    );
  });

  testWidgets('refusal is generic and state reloads', (t) async {
    final f = FakeRecovery(st())..failChange = true;
    await panel(t, f);
    await t.tap(find.byTooltip('Sign out this device'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(FilledButton, 'Sign out'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('recovery-message')), findsOneWidget);
    expect(find.textContaining('was not accepted'), findsOneWidget);
  });

  testWidgets(
    'open request is shown with cancel; honest enrolled-client note',
    (t) async {
      final f = FakeRecovery(
        st(
          on: true,
          req: const EmailRecoveryRequest('rq', 1700000000000, 1700604800000),
        ),
      );
      await panel(t, f);
      expect(find.byKey(const Key('recovery-request')), findsOneWidget);
      expect(
        find.text('Approval from another enrolled device is unavailable.'),
        findsOneWidget,
      );
      await t.tap(find.text('Cancel recovery request'));
      await t.pumpAndSettle();
      expect(f.log, ['cancel:rq']);
    },
  );

  Future<void> lost(WidgetTester t, FakeRecovery f) async {
    if (Platform.environment['THEME_SHOTS'] == null) {
      await t.pumpWidget(MaterialApp(home: LostAccessPage(bridge: f)));
      return;
    }
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await fonts(t);
    await t.pumpWidget(
      RepaintBoundary(
        key: const Key('shot-root'),
        child: MaterialApp(
          theme: otpandaTheme(),
          home: LostAccessPage(bridge: f),
        ),
      ),
    );
  }

  testWidgets(
    'a late send cannot advance another recovery bridge or reuse its email',
    (t) async {
      final old = _PendingRecoverySend(st());
      final fresh = FakeRecovery(st());
      Widget page(FakeRecovery bridge) => MaterialApp(
        home: LostAccessPage(
          bridge: bridge,
          initialStage: LostAccessStage.startEmail,
        ),
      );
      await t.pumpWidget(page(old));
      await t.enterText(find.byType(TextField), 'previous@example.test');
      final stalePress = t
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Send code'))
          .onPressed!;
      stalePress();
      stalePress();
      await t.pump();
      expect(old.sends, 1);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await t.pumpWidget(page(fresh));
      stalePress();
      await t.pump();
      expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(fresh.log, isEmpty);
      old.reply.complete();
      await t.pumpAndSettle();
      expect(find.text('Send code'), findsOneWidget);
      expect(find.textContaining('code is on its way'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'start journey: generic code step, verify shows date, no session claim',
    (t) async {
      final f = FakeRecovery(st());
      await lost(t, f);
      await t.tap(find.text('Start recovery'));
      await t.pump();
      await t.enterText(find.byType(TextField), 'me@example.com');
      await t.tap(find.text('Send code'));
      await t.pumpAndSettle();
      expect(
        find.textContaining('If that address can recover this way'),
        findsOneWidget,
      );
      await t.enterText(find.byType(TextField), 'abc');
      await t.tap(find.text('Request recovery'));
      await t.pump();
      expect(find.textContaining('8-character'), findsOneWidget);
      await t.enterText(find.byType(TextField), 'ABCD EFGH');
      await t.tap(find.text('Request recovery'));
      await t.pumpAndSettle();
      expect(f.log, ['start:me@example.com', 'verify:me@example.com:ABCDEFGH']);
      expect(find.text('Recovery requested'), findsOneWidget);
      expect(
        find.textContaining('Nothing is opened until then'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'finish journey: warns, completes, tells to sign in with new passkey',
    (t) async {
      final f = FakeRecovery(st());
      await lost(t, f);
      await t.tap(find.text('I already waited 7 days'));
      await t.pump();
      await t.enterText(find.byType(TextField), 'me@example.com');
      await t.tap(find.text('Send code'));
      await t.pumpAndSettle();
      expect(
        find.textContaining('signs out every other device'),
        findsOneWidget,
      );
      await t.enterText(find.byType(TextField), 'ABCDEFGH');
      await t.tap(find.text('Create new passkey'));
      await t.pumpAndSettle();
      expect(f.log, [
        'complete-code:me@example.com',
        'complete:me@example.com:ABCDEFGH',
      ]);
      expect(find.text('Recovery finished'), findsOneWidget);
      expect(find.textContaining('Sign in with it now'), findsOneWidget);
    },
  );

  testWidgets('failed completion changes nothing and stays on the code step', (
    t,
  ) async {
    final f = FakeRecovery(st())..failComplete = true;
    await lost(t, f);
    await t.tap(find.text('I already waited 7 days'));
    await t.pump();
    await t.enterText(find.byType(TextField), 'me@example.com');
    await t.tap(find.text('Send code'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'ABCDEFGH');
    await t.tap(find.text('Create new passkey'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('lost-error')), findsOneWidget);
    expect(find.text('Recovery finished'), findsNothing);
  });

  testWidgets('lost reply on a change never claims it did not happen', (
    t,
  ) async {
    final f = FakeRecovery(st())..unknownChange = true;
    await panel(t, f);
    await t.tap(find.byTooltip('Sign out this device'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(FilledButton, 'Sign out'));
    await t.pumpAndSettle();
    expect(
      find.textContaining('could not confirm that change'),
      findsOneWidget,
    );
    expect(find.textContaining('may have gone through'), findsOneWidget);
    expect(find.textContaining('was not accepted'), findsNothing);
  });

  testWidgets('lost reply on completion says it may have finished', (t) async {
    final f = FakeRecovery(st())..unknownComplete = true;
    await lost(t, f);
    await t.tap(find.text('I already waited 7 days'));
    await t.pump();
    await t.enterText(find.byType(TextField), 'me@example.com');
    await t.tap(find.text('Send code'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'ABCDEFGH');
    await t.tap(find.text('Create new passkey'));
    await t.pumpAndSettle();
    expect(find.text('We could not confirm the result'), findsOneWidget);
    expect(
      find.textContaining(
        'If you created a new passkey, try signing in with it. Otherwise request a fresh code.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('Nothing was changed'), findsNothing);
    expect(find.byKey(const Key('lost-error')), findsNothing);
    if (Platform.environment['THEME_SHOTS'] != null) {
      await shot(t, 'lost-recovery-unconfirmed-390');
    }
    await t.tap(find.text('Send a fresh code'));
    await t.pump();
    expect(find.text('Send code'), findsOneWidget);
  });

  testWidgets('sections show only their part', (t) async {
    Future<void> only(Set<RecoverySection> sections) async {
      t.view.physicalSize = const Size(400, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RecoveryPanel(
                key: UniqueKey(),
                bridge: FakeRecovery(st()),
                sections: sections,
                beforeEmailRecovery:
                    sections.contains(RecoverySection.emailRecovery)
                    ? const Text('Protection lead')
                    : null,
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
    }

    await only({RecoverySection.devices});
    expect(find.text('Signed-in devices'), findsOneWidget);
    expect(find.text('Recovery'), findsNothing);
    expect(find.text('Passkeys'), findsNothing);
    expect(find.text('Email-only recovery'), findsNothing);
    await only({RecoverySection.passkeys, RecoverySection.emailRecovery});
    expect(find.text('Passkeys'), findsOneWidget);
    expect(find.text('Signed-in devices'), findsNothing);
    expect(find.text('Email-only recovery'), findsOneWidget);
    expect(find.text('Protection lead'), findsOneWidget);
  });

  testWidgets(
    'returning with a cached status shows the last switch position disabled, not a spinner (#195)',
    (t) async {
      t.view.physicalSize = const Size(400, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final live = Completer<RecoveryStatus>();
      final bridge = FakeRecovery(st(on: true))
        ..statusReader = () => live.future;
      RecoveryStatus? landed;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RecoveryPanel(
                bridge: bridge,
                sections: const {RecoverySection.emailRecovery},
                sectionCard: (title, kids) =>
                    Column(children: [Text(title), ...kids]),
                cachedStatus: st(on: true),
                onStatus: (v) => landed = v,
              ),
            ),
          ),
        ),
      );
      await t.pump();
      Switch sw() => t.widget<Switch>(find.byType(Switch));
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(sw().value, true);
      expect(sw().onChanged, isNull);
      live.complete(st(on: true));
      await t.pumpAndSettle();
      expect(landed, isNotNull);
      expect(sw().value, true);
      expect(sw().onChanged, isNotNull);
    },
  );

  testWidgets(
    'a failed load is a persistent error notice with Try again, fits 320px at 2x text',
    (t) async {
      t.view.physicalSize = const Size(320, 640);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      var reads = 0;
      final bridge = FakeRecovery(st())
        ..statusReader = () {
          reads++;
          return Future<RecoveryStatus>.error(StateError('offline'));
        };
      await t.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2),
          ),
          child: MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: RecoveryPanel(
                  bridge: bridge,
                  sections: const {RecoverySection.emailRecovery},
                  sectionCard: (title, kids) =>
                      Column(children: [Text(title), ...kids]),
                ),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final n = t.widget<OtpNotice>(
        find.byKey(const Key('recovery-load-failed')),
      );
      expect(n.severity, OtpNoticeSeverity.error);
      expect(n.message, 'Recovery settings could not load.');
      expect(n.dismiss, OtpNoticeDismiss.manual);
      expect(
        find.byIcon(OtpNotice.iconFor(OtpNoticeSeverity.error)),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
      expect(
        find.descendant(
          of: find.byKey(const Key('recovery-load-failed')),
          matching: find.byTooltip('Dismiss'),
        ),
        findsOneWidget,
        reason: 'a load failure can be hidden; it returns on reopen',
      );
      await t.ensureVisible(find.text('Try again'));
      await t.pumpAndSettle();
      // The failure notice leads the panel: it sits above the section it
      // concerns, never stranded below every card.
      final noticeY = t
          .getTopLeft(find.byKey(const Key('recovery-load-failed')))
          .dy;
      final sectionY = t.getTopLeft(find.text('Email-only recovery')).dy;
      expect(
        noticeY,
        lessThan(sectionY),
        reason: 'the load failure sits next to the recovery settings',
      );
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(reads, 2);
    },
  );

  testWidgets(
    'offline shows only what it has: no read, no spinner, no load error, and it re-reads when back online',
    (t) async {
      var reads = 0;
      final bridge = FakeRecovery(st())
        ..statusReader = () {
          reads++;
          return Future<RecoveryStatus>.value(st());
        };
      Widget panelFor(bool offline, {RecoveryStatus? cached}) => MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RecoveryPanel(
              bridge: bridge,
              sections: const {RecoverySection.emailRecovery},
              offline: offline,
              cachedStatus: cached,
              sectionCard: (title, kids) =>
                  Column(children: [Text(title), ...kids]),
            ),
          ),
        ),
      );
      await t.pumpWidget(panelFor(true));
      await t.pumpAndSettle();
      expect(reads, 0, reason: 'no read starts while offline');
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byKey(const Key('recovery-load-failed')), findsNothing);
      // Static copy still renders; the switch slot stays empty, dimmed by
      // the host's gate, never an endless spinner.
      expect(find.text('Email-only recovery'), findsOneWidget);
      expect(find.byType(SwitchListTile), findsNothing);

      // A cached status shows its last known state, disabled.
      await t.pumpWidget(panelFor(true, cached: st(on: true)));
      await t.pumpAndSettle();
      expect(reads, 0);
      final cachedSwitch = t.widget<SwitchListTile>(
        find.byType(SwitchListTile).first,
      );
      expect(cachedSwitch.value, isTrue);
      expect(cachedSwitch.onChanged, isNull);

      // Back online: the panel re-reads and the live state takes over.
      await t.pumpWidget(panelFor(false));
      await t.pumpAndSettle();
      expect(reads, 1);
      expect(find.byType(SwitchListTile), findsOneWidget);
    },
  );

  testWidgets('device tile tags an offline session, no subtitle text', (
    t,
  ) async {
    final bridge = FakeRecovery(
      const RecoveryStatus(
        escapeEnabled: false,
        blockedByGoogleProtection: false,
        delayDays: 7,
        passkeys: [],
        sessions: [
          RecoverySession(
            'd1',
            'android',
            1700000000000,
            null,
            true,
            worksOffline: true,
          ),
          RecoverySession('d2', 'web', 1700000100000, null, false),
        ],
      ),
    );
    await panel(t, bridge);
    expect(find.text('Works offline'), findsOneWidget);
    expect(find.textContaining('works offline'), findsNothing);
    // Outlined, not filled: the tag is a capability note, not a status alarm.
    final tag = t.widget<Container>(
      find.ancestor(
        of: find.text('Works offline'),
        matching: find.byWidgetPredicate(
          (w) => w is Container && w.decoration is BoxDecoration,
        ),
      ),
    );
    final deco = tag.decoration! as BoxDecoration;
    expect(deco.color, isNull);
    expect(deco.border, isNotNull);
  });

  testWidgets('a refresh notification re-reads the status in place', (t) async {
    t.view.physicalSize = const Size(400, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    RecoveryStatus status(bool offline) => RecoveryStatus(
      escapeEnabled: false,
      blockedByGoogleProtection: false,
      delayDays: 7,
      passkeys: const [],
      sessions: [
        RecoverySession(
          'd1',
          'android',
          1700000000000,
          null,
          true,
          worksOffline: offline,
        ),
      ],
    );
    final bridge = FakeRecovery(status(false));
    final trigger = ChangeNotifier();
    addTearDown(trigger.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RecoveryPanel(
              key: UniqueKey(),
              bridge: bridge,
              refreshListenable: trigger,
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Works offline'), findsNothing);
    // The state changes elsewhere on the page (offline setup completed) and
    // the panel is told: it re-reads and the tag appears without a rebuild.
    bridge.state = status(true);
    trigger.notifyListeners();
    await t.pumpAndSettle();
    expect(find.text('Works offline'), findsOneWidget);
  });

  testWidgets('a background re-read never disables the email-only switch', (
    t,
  ) async {
    // His report: toggling offline codes made email-only recovery flash
    // disabled. The offline row notifies the page, the page re-reads this
    // status, and the switch went dead for the length of that read.
    final bridge = FakeRecovery(
      RecoveryStatus(
        escapeEnabled: false,
        blockedByGoogleProtection: false,
        delayDays: 7,
        passkeys: const [],
        sessions: const [],
        request: null,
      ),
    );
    final trigger = ChangeNotifier();
    final refresh = Completer<RecoveryStatus>();
    var reads = 0;
    bridge.statusReader = () =>
        ++reads == 2 ? refresh.future : Future.value(bridge.state);
    addTearDown(trigger.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RecoveryPanel(
              bridge: bridge,
              refreshListenable: trigger,
              sections: const {RecoverySection.emailRecovery},
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final setting = find.widgetWithText(SwitchListTile, 'Email-only recovery');
    expect(t.widget<SwitchListTile>(setting).onChanged, isNotNull);
    // Something else on the page changed and the panel is told to re-read.
    trigger.notifyListeners();
    await t.pump();
    await t.pump();
    expect(reads, 2);
    expect(
      t.widget<SwitchListTile>(setting).onChanged,
      isNotNull,
      reason:
          'a background re-read must not disable a setting he is not touching',
    );
    refresh.complete(bridge.state);
    await t.pumpAndSettle();
    expect(t.widget<SwitchListTile>(setting).onChanged, isNotNull);
  });

  testWidgets(
    'retirement hint queues a fresh devices read while one is pending',
    (t) async {
      final source = _PendingRecoveryStatus();
      final trigger = ChangeNotifier();
      addTearDown(trigger.dispose);
      RecoveryStatus status({required bool offline}) => RecoveryStatus(
        escapeEnabled: false,
        blockedByGoogleProtection: false,
        delayDays: 7,
        passkeys: const [],
        sessions: [
          RecoverySession(
            'd1',
            'android',
            1700000000000,
            null,
            true,
            worksOffline: offline,
          ),
        ],
        request: null,
      );
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecoveryPanel(
              bridge: source,
              refreshListenable: trigger,
              sections: const {RecoverySection.devices},
            ),
          ),
        ),
      );
      expect(source.pending, hasLength(1));
      source.pending[0].complete(status(offline: true));
      await t.pumpAndSettle();
      expect(find.text('Works offline'), findsOneWidget);
      trigger.notifyListeners();
      await t.pump();
      expect(source.pending, hasLength(2));
      trigger.notifyListeners();
      trigger.notifyListeners();
      await t.pump();
      expect(source.pending, hasLength(2));
      source.pending[1].complete(status(offline: true));
      await t.pump();
      expect(source.pending, hasLength(3));
      source.pending[2].complete(status(offline: false));
      await t.pumpAndSettle();
      expect(source.pending, hasLength(3));
      expect(find.text('Works offline'), findsNothing);
    },
  );

  testWidgets(
    'a new sign-in on the same bridge ignores an older recovery response',
    (t) async {
      final source = _PendingRecoveryStatus();
      Widget account(Object identity) => MaterialApp(
        home: Scaffold(
          body: RecoveryPanel(
            bridge: source,
            identity: identity,
            sections: const {RecoverySection.devices},
          ),
        ),
      );
      await t.pumpWidget(account('old-sign-in'));
      expect(source.pending, hasLength(1));
      await t.pumpWidget(account('new-sign-in'));
      expect(source.pending, hasLength(2));
      RecoveryStatus labeled(String name) => RecoveryStatus(
        escapeEnabled: false,
        blockedByGoogleProtection: false,
        delayDays: 7,
        passkeys: const [],
        sessions: [
          RecoverySession(
            'd1',
            'android',
            1700000000000,
            null,
            true,
            name: name,
          ),
        ],
        request: null,
      );
      source.pending[1].complete(labeled('New session only'));
      await t.pumpAndSettle();
      source.pending[0].complete(labeled('Old session only'));
      await t.pumpAndSettle();
      expect(find.text('New session only'), findsOneWidget);
      expect(find.text('Old session only'), findsNothing);
    },
  );
}

class _PendingRecoveryStatus extends Fake implements RecoveryBridge {
  final pending = <Completer<RecoveryStatus>>[];
  @override
  bool get enrolledClientApprovalAvailable => false;
  @override
  Future<RecoveryStatus> recoveryStatus() {
    final next = Completer<RecoveryStatus>();
    pending.add(next);
    return next.future;
  }
}
