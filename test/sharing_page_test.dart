import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show pow;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:share_plus_platform_interface/share_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme, otpandaDarkTheme;
import 'package:otpanda_client/native/native_contacts.dart';
import 'package:otpanda_client/management_contract.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/sharing_contract.dart';
import 'package:otpanda_client/sharing_page.dart';
import 'package:otpanda_client/transfer/qr_view.dart';

class Recording implements ManagementTransport {
  final calls = <(String, Map<String, Object?>?)>[];
  final Map<String, String> replies;
  Recording(this.replies);
  int inviteStatus = 200;
  Completer<void>? createGate;
  @override
  Future<SessionResponse> request(
    String path,
    String method,
    Map<String, Object?>? body,
  ) async {
    calls.add((path, body));
    if (path.endsWith("invite/create") || path.endsWith("token/create")) {
      await createGate?.future;
    }
    return SessionResponse(
      path.endsWith('invite/create') ? inviteStatus : 200,
      replies[path] ??
          (path.endsWith('invite/list')
              ? '{"invites":[]}'
              : (path.endsWith('profiles/list')
                    ? '{"profiles":[]}'
                    : path.endsWith('entries/list')
                    ? '{"entries":[]}'
                    : '{"ok":true}')),
    );
  }
}

class GatedContacts extends Recording {
  final reply = Completer<SessionResponse>();
  GatedContacts() : super({});

  @override
  Future<SessionResponse> request(
    String path,
    String method,
    Map<String, Object?>? body,
  ) {
    if (path.endsWith('contacts/list')) {
      calls.add((path, body));
      return reply.future;
    }
    return super.request(path, method, body);
  }
}

class RevokeFails extends Recording {
  RevokeFails(super.replies);
  @override
  Future<SessionResponse> request(
    String path,
    String method,
    Map<String, Object?>? body,
  ) {
    if (path.endsWith('grant/revoke')) throw StateError('network');
    return super.request(path, method, body);
  }
}

final ref = 'c' * 32;
const entries = [
  ManagedEntry('e1', 'Mozilla', 'me', true),
  ManagedEntry('e2', 'GitHub', '', true),
];
String contactsJson({Object? grant}) => jsonEncode({
  'contacts': [
    {
      'contactRef': ref,
      'since': 5,
      'hidden': false,
      'name': 'Dana Levi',
      'email': 'dana@example.test',
      'grant': grant,
    },
  ],
});

class PluginShare extends SharePlatform {
  final result = <ShareParams>[];
  String outcome = 'dismissed';
  @override
  Future<ShareResult> share(ShareParams params) async {
    result.add(params);
    if (outcome == 'error') throw UnsupportedError('unsupported');
    return ShareResult(
      outcome,
      outcome == 'dismissed'
          ? ShareResultStatus.dismissed
          : ShareResultStatus.unavailable,
    );
  }
}

Future<Recording> open(
  WidgetTester t,
  Map<String, String> replies,
  List<String> copied, {
  Future<void> Function(String)? share,
  Future<void> Function(String)? copy,
  bool dark = false,
  Recording? using,
}) async {
  final rec = using ?? Recording(replies);
  t.view.physicalSize = const Size(900, 1600);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    RepaintBoundary(
      child: MaterialApp(
        theme: dark ? otpandaDarkTheme() : otpandaTheme(),
        home: Scaffold(
          body: SharingPage(
            client: SharingClient(rec),
            entries: entries,
            copy: copy ?? (s) async => copied.add(s),
            share: share ?? (_) async {},
          ),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  return rec;
}

// Pixel captures need local fonts and are only taken on request:
// GOLDENS=1 flutter test --update-goldens test/sharing_page_test.dart
final _shots = Platform.environment['GOLDENS'] == '1';

Future<void> _fonts() async {
  if ((!_shots && Platform.environment['SCREENSHOT_DIR'] == null) ||
      !Platform.isLinux) {
    return;
  }
  for (final family in ['Figtree', 'BricolageGrotesque', 'MaterialIcons']) {
    final loader = FontLoader(family);
    final files = family == 'MaterialIcons'
        ? [
            '${Platform.environment['FLUTTER_ROOT'] ?? '/tmp/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
          ]
        : (family == 'Figtree' ? [400, 500, 600, 700] : [700, 800])
              .map((w) => 'assets/fonts/$family-$w.ttf')
              .toList();
    for (final file in files) {
      loader.addFont(
        Future.value(ByteData.sublistView(File(file).readAsBytesSync())),
      );
    }
    await loader.load();
  }
}

void main() {
  testWidgets('Sharing settings keep the limits and actions with shorter copy', (
    t,
  ) async {
    final rec = await open(t, {
      '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
      '/v1/manage/sharing/invite/list': jsonEncode({
        'invites': [
          {
            'inviteId': 'pending',
            'mode': 'all',
            'canDelegate': false,
            'createdAt': 1700000000000,
            'expiresAt': 1700086400000,
          },
        ],
      }),
    }, []);
    for (final text in [
      'People can read shared codes. Only you can change accounts.',
      'Links are shown once. Revoke an unused invite before replacing a lost link.',
      "People you've shared with appear here. Share again without a new link.",
      'Scripts and devices use profile tokens. Each read returns one '
          'code per source for one account.',
    ]) {
      expect(find.text(text), findsOneWidget);
    }
    for (final action in [
      'invite-button',
      'share-email-button',
      'revoke-invite-pending',
      'profile-button',
    ]) {
      expect(find.byKey(Key(action)), findsOneWidget);
    }
    expect(rec.calls.every((call) => call.$1.endsWith('/list')), isTrue);
  });

  testWidgets(
    'a retired owner cannot paint contacts or start the old invite read',
    (t) async {
      final old = GatedContacts();
      final fresh = Recording({
        '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
      });
      final key = ValueNotifier(1);
      addTearDown(key.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: key,
              builder: (_, epoch, _) => SharingPage(
                key: ValueKey(epoch),
                client: SharingClient(epoch == 1 ? old : fresh),
                entries: entries,
                copy: (_) async {},
                share: (_) async {},
              ),
            ),
          ),
        ),
      );
      await t.pump();
      expect(
        old.calls.where((c) => c.$1.endsWith('contacts/list')),
        hasLength(1),
      );
      key.value = 2;
      await t.pumpAndSettle();
      expect(find.byKey(const Key('no-contacts')), findsOneWidget);
      old.reply.complete(SessionResponse(200, contactsJson()));
      await t.pumpAndSettle();
      expect(find.text('Dana Levi'), findsNothing);
      expect(old.calls.where((c) => c.$1.endsWith('invite/list')), isEmpty);
      expect(
        fresh.calls.where((c) => c.$1.endsWith('invite/list')),
        hasLength(1),
      );
      expect(t.takeException(), isNull);
    },
  );

  test('invitation times use viewer local fields without timezone label', () {
    final utc = DateTime.utc(2026, 11, 29, 23, 48, 55);
    final local = utc.toLocal();
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    String two(int n) => n.toString().padLeft(2, '0');
    expect(
      invitationTime(utc.millisecondsSinceEpoch),
      '${local.day} ${months[local.month - 1]} ${local.year}, ${two(local.hour)}:${two(local.minute)}:${two(local.second)}',
    );
    expect(invitationTime(utc.millisecondsSinceEpoch), isNot(contains('UTC')));
  });

  for (final (initial, expected) in [
    (<String>{'e1', 'e2'}, 'Sharing 2 selected accounts'),
    (<String>{'e1'}, 'Sharing 1 selected account'),
    (<String>{}, null),
  ]) {
    testWidgets('selection count shows for $initial', (t) async {
      final rec = Recording({
        '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
      });
      t.view.physicalSize = const Size(900, 1600);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: Scaffold(
            body: SharingPage(
              client: SharingClient(rec),
              entries: entries,
              initialEntryIds: initial,
              copy: (_) async {},
              share: (_) async {},
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      if (expected == null) {
        expect(find.byKey(const Key('sharing-selection-count')), findsNothing);
      } else {
        expect(find.text(expected), findsOneWidget);
      }
    });
  }

  for (final width in [320.0, 360.0, 390.0]) {
    testWidgets(
      'mobile scope uses radios at $width, preserves picks, never offers exclusions',
      (t) async {
        final rec = await open(
          t,
          {'/v1/manage/sharing/contacts/list': '{"contacts":[]}'},
          [],
          dark: width == 390,
        );
        t.view.physicalSize = Size(width, width == 320 ? 640 : 800);
        await t.tap(find.byKey(const Key('invite-button')));
        await t.pumpAndSettle();
        expect(find.byType(ChoiceChip), findsNothing);
        expect(find.byType(RadioListTile<AccessMode>), findsNWidgets(2));
        expect(find.byKey(const Key('mode-deny')), findsNothing);
        await t.tap(find.byKey(const Key('mode-allow')));
        await t.pumpAndSettle();
        await t.ensureVisible(find.byKey(const Key('pick-e1')));
        await t.tap(find.byKey(const Key('pick-e1')));
        await t.ensureVisible(find.byKey(const Key('mode-all')));
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('mode-allow')));
        await t.pumpAndSettle();
        expect(
          t.widget<CheckboxListTile>(find.byKey(const Key('pick-e1'))).value,
          isTrue,
        );
        if (Platform.environment['SCREENSHOT_DIR'] != null) {
          final boundary = t.renderObject<RenderRepaintBoundary>(
            find.byType(RepaintBoundary).last,
          );
          await t.runAsync(() async {
            final image = await boundary.toImage();
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            await File(
              '${Platform.environment['SCREENSHOT_DIR']}/sharing-radio-$width.png',
            ).writeAsBytes(data!.buffer.asUint8List());
            image.dispose();
          });
        }
        if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
            t
                    .widget<FilledButton>(
                      find.byKey(const Key('terms-confirm')),
                    )
                    .onPressed ==
                null) {
          await t.tap(find.byKey(const Key('mode-all')));
          await t.pumpAndSettle();
        }
        await t.tap(find.byKey(const Key('terms-confirm')));
        await t.pumpAndSettle();
        expect(
          rec.calls
              .where((c) => c.$1.endsWith('invite/create'))
              .single
              .$2?['entryIds'],
          ['e1'],
        );
      },
    );
  }
  testWidgets(
    'legacy exclusions require explicit replacement and do not mutate on open',
    (t) async {
      final rec = await open(t, {
        '/v1/manage/sharing/contacts/list': contactsJson(
          grant: {'mode': 'deny', 'canDelegate': false},
        ),
      }, []);
      await t.tap(find.byKey(Key('share-again-$ref')));
      await t.pumpAndSettle();
      if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
          t
                  .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                  .onPressed ==
              null) {
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
      }
      await t.tap(find.byKey(const Key('terms-confirm')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('terms-error')), findsOneWidget);
      expect(rec.calls.where((c) => c.$1.endsWith('grant/update')), isEmpty);
    },
  );

  for (final status in [404, 503, 200]) {
    testWidgets('invite failure $status stays visible and does not retry', (
      t,
    ) async {
      final rec = await open(t, {
        '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
      }, []);
      rec.inviteStatus = status;
      await t.tap(find.byKey(const Key('invite-button')));
      await t.pumpAndSettle();
      if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
          t
                  .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                  .onPressed ==
              null) {
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
      }
      await t.tap(find.byKey(const Key('terms-confirm')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('sharing-change-failure')), findsOneWidget);
      expect(find.text('Could not create invite link'), findsOneWidget);
      expect(rec.calls.where((c) => c.$1.endsWith('invite/create')).length, 1);
      expect(find.byKey(const Key('invite-link')), findsNothing);
      if (status == 404) {
        expect(
          find.textContaining('server does not support').hitTestable(),
          findsOneWidget,
        );
      } else {
        expect(
          find.textContaining('may already have happened').hitTestable(),
          findsOneWidget,
        );
      }
      await t.tap(find.text('Close'));
      await t.pumpAndSettle();
      expect(rec.calls.where((c) => c.$1.endsWith('invite/create')).length, 1);
    });
  }

  testWidgets('Settings invite starts unchecked and disables empty submit', (
    t,
  ) async {
    final rec = await open(
      t,
      {'/v1/manage/sharing/contacts/list': '{"contacts":[]}'},
      [],
      dark: true,
    );
    t.view.physicalSize = const Size(390, 844);
    await t.tap(find.byKey(const Key('invite-button')));
    await t.pumpAndSettle();
    expect(
      t.widget<CheckboxListTile>(find.byKey(const Key('pick-e1'))).value,
      isFalse,
    );
    expect(
      t.widget<CheckboxListTile>(find.byKey(const Key('pick-e2'))).value,
      isFalse,
    );
    expect(
      t.widget<FilledButton>(find.byKey(const Key('terms-confirm'))).onPressed,
      isNull,
    );
    expect(rec.calls.any((c) => c.$1.endsWith('invite/create')), isFalse);
    if (Platform.environment['SCREENSHOT_DIR'] != null) {
      final boundary = t.renderObject<RenderRepaintBoundary>(
        find.byType(RepaintBoundary).first,
      );
      await t.runAsync(() async {
        final image = await boundary.toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await File(
          '${Platform.environment['SCREENSHOT_DIR']}/settings-invite-empty.png',
        ).writeAsBytes(data!.buffer.asUint8List());
        image.dispose();
      });
    }
    await t.tap(find.byKey(const Key('pick-e1')));
    await t.pumpAndSettle();
    expect(
      t.widget<FilledButton>(find.byKey(const Key('terms-confirm'))).onPressed,
      isNotNull,
    );
    await t.tap(find.byKey(const Key('pick-e1')));
    await t.pumpAndSettle();
    expect(
      t.widget<FilledButton>(find.byKey(const Key('terms-confirm'))).onPressed,
      isNull,
    );
    await t.tap(find.byKey(const Key('mode-all')));
    await t.pumpAndSettle();
    expect(
      t.widget<FilledButton>(find.byKey(const Key('terms-confirm'))).onPressed,
      isNotNull,
    );
  });

  testWidgets('invite dialog makes selected accounts obvious', (t) async {
    await open(t, {'/v1/manage/sharing/contacts/list': '{"contacts":[]}'}, []);
    await t.tap(find.byKey(const Key('invite-button')));
    await t.pumpAndSettle();
    // The count is visible before anything is picked.
    expect(find.byKey(const Key('picked-count')), findsOneWidget);
    expect(find.text('0 of 2 accounts selected'), findsOneWidget);
    // An unchecked tile is not highlighted.
    expect(
      t.widget<CheckboxListTile>(find.byKey(const Key('pick-e1'))).tileColor,
      isNull,
    );
    // Picking one updates the count and highlights its tile.
    await t.tap(find.byKey(const Key('pick-e1')));
    await t.pumpAndSettle();
    expect(find.text('1 of 2 accounts selected'), findsOneWidget);
    expect(
      t.widget<CheckboxListTile>(find.byKey(const Key('pick-e1'))).tileColor,
      isNotNull,
    );
    // Show only selected hides the unpicked accounts.
    await t.tap(find.byKey(const Key('only-selected')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('pick-e1')), findsOneWidget);
    expect(find.byKey(const Key('pick-e2')), findsNothing);
    // Turning it off brings them back.
    await t.tap(find.byKey(const Key('only-selected')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('pick-e2')), findsOneWidget);
  });

  testWidgets(
    'selected account name stays readable on the highlighted row (#332)',
    (t) async {
      double luminance(Color c) {
        double chan(double v) =>
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4).toDouble();
        return 0.2126 * chan(c.r) + 0.7152 * chan(c.g) + 0.0722 * chan(c.b);
      }

      double contrast(Color a, Color b) {
        final la = luminance(a), lb = luminance(b);
        final hi = la > lb ? la : lb, lo = la > lb ? lb : la;
        return (hi + 0.05) / (lo + 0.05);
      }

      for (final dark in [false, true]) {
        await open(
          t,
          {'/v1/manage/sharing/contacts/list': '{"contacts":[]}'},
          [],
          dark: dark,
        );
        await t.tap(find.byKey(const Key('invite-button')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('pick-e1')));
        await t.pumpAndSettle();
        final scheme = Theme.of(t.element(find.byKey(const Key('pick-e1'))))
            .colorScheme;
        final fill = t
            .widget<CheckboxListTile>(find.byKey(const Key('pick-e1')))
            .tileColor!;
        expect(fill, scheme.primaryContainer);
        for (final label in ['Mozilla', 'me']) {
          final rich = t
              .widgetList<RichText>(
                find.descendant(
                  of: find.byKey(const Key('pick-e1')),
                  matching: find.byType(RichText),
                ),
              )
              .firstWhere((r) => r.text.toPlainText() == label);
          expect(
            contrast(rich.text.style!.color!, fill),
            greaterThanOrEqualTo(4.5),
            reason:
                '$label must stay readable on the selected-row fill in the ${dark ? 'dark' : 'light'} theme',
          );
        }
        if (dark && Platform.environment['SCREENSHOT_DIR'] != null) {
          final boundary = t.renderObject<RenderRepaintBoundary>(
            find.byType(RepaintBoundary).last,
          );
          await t.runAsync(() async {
            final image = await boundary.toImage();
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            await File(
              '${Platform.environment['SCREENSHOT_DIR']}/sharing-selected-row-dark.png',
            ).writeAsBytes(data!.buffer.asUint8List());
            image.dispose();
          });
        }
        await t.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets('terms dialog is full-screen on mobile, side panel on desktop', (
    t,
  ) async {
    await open(t, {'/v1/manage/sharing/contacts/list': '{"contacts":[]}'}, []);
    t.view.physicalSize = const Size(390, 844);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('invite-button')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('terms-dialog')), findsOneWidget);
    expect(find.byKey(const Key('adaptive-side-panel')), findsNothing);
    await t.tap(find.widgetWithText(TextButton, 'Cancel'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('terms-dialog')), findsNothing);

    t.view.physicalSize = const Size(1100, 844);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('invite-button')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('terms-dialog')), findsOneWidget);
    expect(find.byKey(const Key('adaptive-side-panel')), findsOneWidget);
    await t.tap(find.byKey(const Key('adaptive-panel-close')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('terms-dialog')), findsNothing);
  });

  testWidgets(
    'toolbar share defaults to exact owned selection, not all accounts',
    (t) async {
      final rec = Recording({
        '/v1/manage/sharing/invite/create':
            '{"token":"tok123","inviteId":"i1","expiresAt":9}',
      });
      t.view.physicalSize = const Size(900, 1600);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        RepaintBoundary(
          child: MaterialApp(
            theme: otpandaTheme(),
            home: Scaffold(
              body: SharingPage(
                client: SharingClient(rec),
                entries: entries,
                initialEntryIds: {'e1'},
                copy: (_) async {},
                share: (_) async {},
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('invite-button')));
      await t.pumpAndSettle();
      if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
          t
                  .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                  .onPressed ==
              null) {
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
      }
      await t.tap(find.byKey(const Key('terms-confirm')));
      await t.pumpAndSettle();
      final create = rec.calls.firstWhere(
        (c) => c.$1.endsWith('invite/create'),
      );
      expect(create.$2?['mode'], 'allow');
      expect(create.$2?['entryIds'], ['e1']);
    },
  );
  final boundaryPlugin = PluginShare();
  for (final mode in ['opened', 'dismissed', 'error', 'pending']) {
    testWidgets('invite Share $mode preserves one shown link', (t) async {
      final copied = <String>[], shared = <String>[];
      final pending = Completer<void>();
      final rec = await open(
        t,
        {
          '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
          '/v1/manage/sharing/invite/create':
              '{"token":"tok123","inviteId":"i1","expiresAt":9}',
        },
        copied,
        share: (text) async {
          shared.add(text);
          if (mode == 'error') throw UnsupportedError('unsupported');
          if (mode == 'pending') await pending.future;
        },
      );
      await t.tap(find.byKey(const Key('invite-button')));
      await t.pumpAndSettle();
      if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
          t
                  .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                  .onPressed ==
              null) {
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
      }
      await t.tap(find.byKey(const Key('terms-confirm')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('secret-share')));
      await t.pumpAndSettle();
      if (mode == 'pending') {
        await t.tap(find.byKey(const Key('secret-share')));
        await t.pumpAndSettle();
        expect(shared.length, 1);
        pending.complete();
        await t.pumpAndSettle();
      }
      expect(shared.single, contains('#/invite/tok123'));
      expect(copied.length, mode == 'error' ? 1 : 0);
      expect(
        find.textContaining('copied instead'),
        mode == 'error' ? findsOneWidget : findsNothing,
      );
      expect(rec.calls.where((c) => c.$1.endsWith('invite/create')).length, 1);
      if (mode == 'error') {
        final n = t.widget<OtpNotice>(find.byKey(const Key('share-notice')));
        expect(n.severity, OtpNoticeSeverity.warning);
        expect(n.message, contains('copied instead'));
      }
    });
  }

  for (final narrow in [false, true]) {
    testWidgets('share and copy both failing is an error notice'
        '${narrow ? ' at 320px, 2x text' : ''}', (t) async {
      final rec = await open(
        t,
        {
          '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
          '/v1/manage/sharing/invite/create':
              '{"token":"tok123","inviteId":"i1","expiresAt":9}',
        },
        <String>[],
        share: (_) async => throw UnsupportedError('unsupported'),
        copy: (_) async => throw StateError('no clipboard'),
      );
      if (narrow) {
        t.view.physicalSize = const Size(320, 1600);
        t.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      }
      await t.tap(find.byKey(const Key('invite-button')));
      await t.pumpAndSettle();
      if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
          t
                  .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                  .onPressed ==
              null) {
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
      }
      await t.tap(find.byKey(const Key('terms-confirm')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('secret-share')));
      await t.pumpAndSettle();
      final n = t.widget<OtpNotice>(find.byKey(const Key('share-notice')));
      expect(n.severity, OtpNoticeSeverity.error);
      expect(n.message, startsWith('Sharing and copying failed'));
      expect(t.takeException(), isNull);
      expect(rec.calls.where((c) => c.$1.endsWith('invite/create')).length, 1);
    });
  }

  for (final outcome in ['dismissed', 'unavailable', 'error']) {
    testWidgets('actual share plugin boundary $outcome', (t) async {
      final plugin = boundaryPlugin..outcome = outcome;
      plugin.result.clear();
      final prior = SharePlatform.instance;
      SharePlatform.instance = plugin;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() {
        SharePlatform.instance = prior;
        debugDefaultTargetPlatformOverride = null;
      });
      final copied = <String>[];
      final rec = Recording({
        '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
        '/v1/manage/sharing/invite/create':
            '{"token":"tok123","inviteId":"i1","expiresAt":9}',
      });
      await t.pumpWidget(
        RepaintBoundary(
          child: MaterialApp(
            theme: otpandaTheme(),
            home: Scaffold(
              body: SharingPage(
                client: SharingClient(rec),
                entries: entries,
                copy: (s) async => copied.add(s),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('invite-button')));
      await t.pumpAndSettle();
      if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
          t
                  .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                  .onPressed ==
              null) {
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
      }
      await t.tap(find.byKey(const Key('terms-confirm')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('secret-share')));
      await t.pumpAndSettle();
      expect(plugin.result.single.text, contains('#/invite/tok123'));
      expect(plugin.result.single.mailToFallbackEnabled, false);
      expect(plugin.result.single.downloadFallbackEnabled, false);
      expect(copied.length, outcome == 'error' ? 1 : 0);
    });
  }

  shareByEmailTests();
  setUpAll(_fonts);

  testWidgets('pending invitation from lost link remains visible and revocable', (
    t,
  ) async {
    final rec = await open(t, {
      '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
      '/v1/manage/sharing/invite/list': '{"invites":[{"inviteId":"lost1","mode":"all","canDelegate":false,"createdAt":1700000000000,"expiresAt":1700086400000}]}',
    }, []);
    expect(find.byKey(const Key('pending-invite-lost1')), findsOneWidget);
    expect(
      t.widget(find.byKey(const Key('pending-invite-lost1'))),
      isA<Card>(),
    );
    // Always expanded: no accordion, details and Revoke are visible at once.
    expect(find.byType(ExpansionTile), findsNothing);
    expect(find.byKey(const Key('revoke-invite-lost1')), findsOneWidget);
    expect(find.textContaining('Created'), findsOneWidget);
    expect(find.textContaining('Expires'), findsOneWidget);
    // An older API says nothing about the kind: no icon, never a wrong one.
    expect(find.byKey(const Key('invite-kind-lost1')), findsNothing);
    expect(find.textContaining('UTC'), findsNothing);
    if (Platform.environment['SCREENSHOT_DIR'] != null) {
      t.view.physicalSize = const Size(390, 844);
      await t.pumpAndSettle();
      final boundary = t.renderObject<RenderRepaintBoundary>(
        find.byType(RepaintBoundary).first,
      );
      await t.runAsync(() async {
        final image = await boundary.toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await File(
          '${Platform.environment['SCREENSHOT_DIR']}/viewer-local-invite-phone.png',
        ).writeAsBytes(data!.buffer.asUint8List());
        image.dispose();
      });
    }

    await t.tap(find.byKey(const Key('revoke-invite-lost1')));
    await t.pumpAndSettle();
    expect(rec.calls.where((c) => c.$1.endsWith('invite/revoke')).single.$2, {
      'inviteId': 'lost1',
    });
  });

  testWidgets('pending invitations show a link or email icon', (t) async {
    await open(t, {
      '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
      '/v1/manage/sharing/invite/list':
          '{"invites":['
          '{"inviteId":"l1","mode":"all","canDelegate":false,"createdAt":1700000000000,"expiresAt":1700086400000,"byEmail":false},'
          '{"inviteId":"e1","mode":"all","canDelegate":false,"createdAt":1700000000000,"expiresAt":1700086400000,"byEmail":true}]}',
    }, []);
    expect(
      t.widget<Icon>(find.byKey(const Key('invite-kind-l1'))).icon,
      Icons.link,
    );
    expect(
      t.widget<Icon>(find.byKey(const Key('invite-kind-e1'))).icon,
      Icons.alternate_email,
    );
    // Expires and Created share one left edge, beside the icon.
    final card = find.byKey(const Key('pending-invite-l1'));
    final expires = t.getTopLeft(
      find.descendant(of: card, matching: find.textContaining('Expires')),
    );
    final created = t.getTopLeft(
      find.descendant(of: card, matching: find.textContaining('Created')),
    );
    expect(created.dx, expires.dx);
    expect(created.dy, greaterThan(expires.dy));
    expect(find.byType(ExpansionTile), findsNothing);
    expect(find.byKey(const Key('revoke-invite-l1')), findsOneWidget);
    expect(find.byKey(const Key('revoke-invite-e1')), findsOneWidget);
  });

  testWidgets('first share is an invite link shown once and copyable', (
    t,
  ) async {
    final copied = <String>[];
    final rec = await open(t, {
      '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
      '/v1/manage/sharing/invite/create':
          '{"token":"tok123","inviteId":"i1","expiresAt":9}',
    }, copied);
    expect(find.byKey(const Key('no-contacts')), findsOneWidget);
    await t.tap(find.byKey(const Key('invite-button')));
    await t.pumpAndSettle();
    if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
        t
                .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                .onPressed ==
            null) {
      await t.tap(find.byKey(const Key('mode-all')));
      await t.pumpAndSettle();
    }
    await t.tap(find.byKey(const Key('terms-confirm')));
    await t.pumpAndSettle();
    final create = rec.calls.firstWhere((c) => c.$1.endsWith('invite/create'));
    expect(create.$2, {
      'mode': 'all',
      'entryIds': <String>[],
      'canDelegate': false,
      'ttlSeconds': 259200,
    });
    expect(find.byKey(const Key('invite-link')), findsOneWidget);
    expect(
      (t.widget(find.byKey(const Key('secret-text'))) as SelectableText).data,
      contains('#/invite/tok123'),
    );
    await t.tap(find.byKey(const Key('secret-copy')));
    await t.pumpAndSettle();
    expect(copied.single, contains('#/invite/tok123'));
  });

  testWidgets(
    'remembered recipient shows name and email and re-shares without a link',
    (t) async {
      final rec = await open(t, {
        '/v1/manage/sharing/contacts/list': contactsJson(),
      }, []);
      expect(find.text('Dana Levi'), findsOneWidget);
      expect(find.text('dana@example.test'), findsOneWidget);
      await t.tap(find.byKey(Key('share-again-$ref')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('mode-allow')));
      await t.pumpAndSettle();
      expect(
        t
            .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
            .onPressed,
        isNull,
      );
      expect(find.byKey(const Key('terms-error')), findsNothing);
      await t.tap(find.byKey(const Key('pick-e1')));
      await t.tap(find.byKey(const Key('delegate-switch')));
      await t.pumpAndSettle();
      if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
          t
                  .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                  .onPressed ==
              null) {
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
      }
      await t.tap(find.byKey(const Key('terms-confirm')));
      await t.pumpAndSettle();
      final grant = rec.calls.firstWhere((c) => c.$1.endsWith('grant/create'));
      expect(grant.$2, {
        'contactRef': ref,
        'mode': 'allow',
        'entryIds': ['e1'],
        'canDelegate': true,
      });
      expect(rec.calls.any((c) => c.$1.endsWith('invite/create')), isFalse);
    },
  );

  testWidgets('a failed change leaves a closable error notice on the page', (
    t,
  ) async {
    final replies = {
      '/v1/manage/sharing/contacts/list': contactsJson(
        grant: {'mode': 'all', 'canDelegate': false},
      ),
    };
    await open(t, replies, [], using: RevokeFails(replies));
    expect(find.byKey(const Key('sharing-notice')), findsNothing);
    await t.tap(find.byKey(Key('revoke-$ref')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('revoke-yes')));
    await t.pumpAndSettle();
    final notice = find.byKey(const Key('sharing-notice'));
    await t.scrollUntilVisible(
      notice,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(t.widget<OtpNotice>(notice).severity, OtpNoticeSeverity.error);
    await t.tap(
      find.descendant(of: notice, matching: find.byTooltip('Dismiss')),
    );
    await t.pumpAndSettle();
    expect(notice, findsNothing);
  });

  testWidgets('stop sharing asks first, then revokes by ref', (t) async {
    final rec = await open(t, {
      '/v1/manage/sharing/contacts/list': contactsJson(
        grant: {'mode': 'all', 'canDelegate': false},
      ),
    }, []);
    expect(
      find.text('All accounts, including future accounts'),
      findsOneWidget,
    );
    await t.tap(find.byKey(Key('revoke-$ref')));
    await t.pumpAndSettle();
    expect(rec.calls.where((c) => c.$1.endsWith('grant/revoke')), isEmpty);
    await t.tap(find.byKey(const Key('revoke-yes')));
    await t.pumpAndSettle();
    expect(rec.calls.firstWhere((c) => c.$1.endsWith('grant/revoke')).$2, {
      'contactRef': ref,
    });
  });

  for (final initial in [
    <String>{'e1'},
    <String>{},
    <String>{'e1', 'missing'},
  ]) {
    testWidgets('machine profile defaults from selected accounts $initial', (
      t,
    ) async {
      final rec = Recording({
        '/v1/manage/machine/entries/list': '{"entries":[{"entryId":"e1","label":"Mozilla","account":"me","owned":true},{"entryId":"e2","label":"Other","account":"two","owned":true}]}',
        '/v1/manage/machine/profile/create': '{"profileId":"p1"}',
        '/v1/manage/machine/token/create':
            '{"token":"synthetic","tokenId":"t1","expiresAt":null}',
      });
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        RepaintBoundary(
          child: MaterialApp(
            theme: otpandaTheme(),
            home: Scaffold(
              body: SharingPage(
                client: SharingClient(rec),
                entries: entries,
                initialEntryIds: initial,
                copy: (_) async {},
                share: (_) async {},
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.ensureVisible(find.byKey(const Key('profile-button')));
      await t.tap(find.byKey(const Key('profile-button')));
      await t.pumpAndSettle();
      final hasSelection = initial.isNotEmpty;
      expect(
        t
            .widget<RadioGroup<AccessMode>>(find.byType(RadioGroup<AccessMode>))
            .groupValue,
        hasSelection ? AccessMode.allow : AccessMode.all,
      );
      if (hasSelection) {
        expect(
          t.widget<CheckboxListTile>(find.byKey(const Key('pick-e1'))).value,
          true,
        );
        expect(
          t.widget<CheckboxListTile>(find.byKey(const Key('pick-e2'))).value,
          false,
        );
        expect(find.byKey(const Key('pick-missing')), findsNothing);
      }
      if (hasSelection &&
          initial.length == 1 &&
          Platform.environment['SCREENSHOT_DIR'] != null) {
        final boundary = t.renderObject<RenderRepaintBoundary>(
          find.byType(RepaintBoundary).first,
        );
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(
            '${Platform.environment['SCREENSHOT_DIR']}/machine-selected-phone.png',
          ).writeAsBytes(data!.buffer.asUint8List());
          image.dispose();
        });
      }
      await t.enterText(
        find.byKey(const Key('profile-name')),
        'synthetic profile',
      );
      await t.ensureVisible(find.byKey(const Key('terms-confirm')));
      if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
          t
                  .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                  .onPressed ==
              null) {
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
      }
      await t.tap(find.byKey(const Key('terms-confirm')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('expiry-dialog')), findsOneWidget);
      await t.tap(find.byKey(const Key('expiry-30')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('token-secret')), findsOneWidget);
      expect(rec.calls.where((c) => c.$1.endsWith('profile/create')).length, 1);
      expect(rec.calls.firstWhere((c) => c.$1.endsWith('profile/create')).$2, {
        'name': 'synthetic profile',
        'mode': hasSelection ? 'allow' : 'all',
        'entryIds': hasSelection ? ['e1'] : <String>[],
      });
    });
  }

  for (final fails in [false, true]) {
    testWidgets(
      'machine token share uses exact token with safe fallback $fails',
      (t) async {
        final shared = <String>[], copied = <String>[];
        await open(
          t,
          {
            '/v1/manage/machine/profiles/list': '{"profiles":[{"profileId":"p1","name":"Synthetic device","mode":"all","createdAt":1,"revokedAt":null,"entryIds":[],"tokens":[]}]}',
            '/v1/manage/machine/token/create': '{"token":"synthetic_test_token","tokenId":"t1","expiresAt":null}',
          },
          copied,
          share: (value) async {
            shared.add(value);
            if (fails) throw UnsupportedError('synthetic share failure');
          },
        );
        await t.tap(find.byKey(const Key('new-token-p1')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('expiry-0')));
        await t.pumpAndSettle();
        expect(shared, isEmpty);
        await t.tap(find.byKey(const Key('secret-share')));
        await t.pumpAndSettle();
        expect(shared, ['synthetic_test_token']);
        expect(copied, fails ? ['synthetic_test_token'] : isEmpty);
        if (fails) {
          expect(find.textContaining('token was copied'), findsOneWidget);
        }
        if (!fails && Platform.environment['SCREENSHOT_DIR'] != null) {
          t.view.physicalSize = const Size(390, 844);
          await t.pumpAndSettle();
          final boundary = t.renderObject<RenderRepaintBoundary>(
            find.byType(RepaintBoundary).first,
          );
          await t.runAsync(() async {
            final image = await boundary.toImage();
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            await File(
              '${Platform.environment['SCREENSHOT_DIR']}/machine-token-share-phone.png',
            ).writeAsBytes(data!.buffer.asUint8List());
            image.dispose();
          });
        }
      },
    );
  }

  testWidgets(
    'machine profile then token: delegated entries selectable, never available',
    (t) async {
      final copied = <String>[];
      final rec = await open(t, {
        '/v1/manage/machine/entries/list': '{"entries":[{"entryId":"e1","label":"Mozilla","account":"me","owned":true},{"entryId":"d1","label":"Netflix","account":"","owned":false}]}',
        '/v1/manage/machine/profile/create': '{"profileId":"p1"}',
        '/v1/manage/machine/token/create':
            '{"token":"mt_secret","tokenId":"t1","expiresAt":null}',
      }, copied);
      await t.tap(find.byKey(const Key('profile-button')));
      await t.pumpAndSettle();
      if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
          t
                  .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                  .onPressed ==
              null) {
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
      }
      await t.tap(find.byKey(const Key('terms-confirm')));
      await t.pumpAndSettle();
      expect(
        find.byKey(const Key('terms-error')),
        findsOneWidget,
        reason: 'name required',
      );
      await t.enterText(find.byKey(const Key('profile-name')), 'ci box');
      await t.tap(find.byKey(const Key('mode-allow')));
      await t.pumpAndSettle();
      expect(
        find.text('Shared with you'),
        findsOneWidget,
        reason: 'delegated entry is offered and labelled',
      );
      await t.tap(find.byKey(const Key('pick-d1')));
      await t.pumpAndSettle();
      if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
          t
                  .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                  .onPressed ==
              null) {
        await t.tap(find.byKey(const Key('mode-all')));
        await t.pumpAndSettle();
      }
      await t.tap(find.byKey(const Key('terms-confirm')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('delegate-switch')), findsNothing);
      expect(rec.calls.firstWhere((c) => c.$1.endsWith('profile/create')).$2, {
        'name': 'ci box',
        'mode': 'allow',
        'entryIds': ['d1'],
      });
      expect(find.byKey(const Key('expiry-365')), findsOneWidget);
      expect(find.text('Never expires'), findsOneWidget);
      await t.tap(find.byKey(const Key('expiry-0')));
      await t.pumpAndSettle();
      final token = rec.calls.firstWhere((c) => c.$1.endsWith('token/create'));
      expect(token.$2, {'profileId': 'p1', 'ttlSeconds': null});
      expect(find.byKey(const Key('token-secret')), findsOneWidget);
      await t.tap(find.byKey(const Key('secret-done')));
      await t.pumpAndSettle();
      expect(
        find.text('mt_secret'),
        findsNothing,
        reason: 'secret not kept on the page',
      );
    },
  );

  for (final kind in ['invite', 'token']) {
    for (final flowWidth in [320.0, 390.0]) {
      testWidgets(
        '$kind creation keeps one route through loading and result at $flowWidth',
        (t) async {
          final rec = await open(
            t,
            {
              '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
              '/v1/manage/sharing/invite/create':
                  '{"token":"synthetic_link","inviteId":"i1","expiresAt":9}',
              '/v1/manage/machine/profiles/list': '{"profiles":[{"profileId":"p1","name":"Synthetic machine","mode":"all","createdAt":1,"revokedAt":null,"entryIds":[],"tokens":[]}]}',
              '/v1/manage/machine/token/create':
                  '{"token":"synthetic_token","tokenId":"t1","expiresAt":null}',
            },
            [],
            dark: true,
          );
          t.view.physicalSize = Size(flowWidth, 844);
          await t.pumpAndSettle();
          rec.createGate = Completer<void>();
          final opener = find.byKey(
            Key(kind == 'invite' ? 'invite-button' : 'new-token-p1'),
          );
          await t.ensureVisible(opener);
          await t.tap(opener);
          await t.pumpAndSettle();
          final inputKey = Key(
            kind == 'invite' ? 'terms-dialog' : 'expiry-dialog',
          );
          final route = ModalRoute.of(t.element(find.byKey(inputKey)));
          Future<void> shot(String phase) async {
            if (Platform.environment['SCREENSHOT_DIR'] == null) return;
            final boundary = t.renderObject<RenderRepaintBoundary>(
              find.byType(RepaintBoundary).first,
            );
            await t.runAsync(() async {
              final image = await boundary.toImage();
              final data = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              await File(
                '${Platform.environment['SCREENSHOT_DIR']}/$kind-$phase-$flowWidth.png',
              ).writeAsBytes(data!.buffer.asUint8List());
              image.dispose();
            });
          }

          await shot('input');
          if (kind == 'invite') {
            await t.tap(find.byKey(const Key('mode-all')));
            await t.pumpAndSettle();
          }
          await t.tap(
            find.byKey(Key(kind == 'invite' ? 'terms-confirm' : 'expiry-30')),
          );
          await t.pump();
          await t.pump(const Duration(milliseconds: 200));
          expect(find.byKey(const Key('creation-loading')), findsOneWidget);
          expect(
            ModalRoute.of(t.element(find.byKey(const Key('creation-loading')))),
            same(route),
          );
          await shot('loading');
          await t.binding.handlePopRoute();
          await t.pump();
          expect(find.byKey(const Key('creation-loading')), findsOneWidget);
          expect(
            rec.calls.where((c) => c.$1.endsWith('$kind/create')).length,
            1,
          );
          rec.createGate!.complete();
          await t.pumpAndSettle();
          final resultKey = Key(
            kind == 'invite' ? 'invite-link' : 'token-secret',
          );
          expect(find.byKey(resultKey), findsOneWidget);
          expect(ModalRoute.of(t.element(find.byKey(resultKey))), same(route));
          await shot('result');
          expect(t.takeException(), isNull);
        },
      );
    }
  }
  for (final width in [320.0, 390.0]) {
    testWidgets('machine token list expands at $width', (t) async {
      await open(
        t,
        {
          '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
          '/v1/manage/machine/profiles/list': '{"profiles":[{"profileId":"p1","name":"Synthetic machine","mode":"all","createdAt":1,"revokedAt":null,"entryIds":[],"tokens":[{"tokenId":"t1","createdAt":1700000000000,"expiresAt":null,"revokedAt":null},{"tokenId":"t2","createdAt":1700000000000,"expiresAt":1700000001000,"revokedAt":null},{"tokenId":"t3","createdAt":1700000000000,"expiresAt":null,"revokedAt":2}]}]}',
        },
        [],
        dark: true,
      );
      t.view.physicalSize = Size(width, 1000);
      await t.pumpAndSettle();
      Future<void> capture(String state) async {
        if (Platform.environment['SCREENSHOT_DIR'] == null) return;
        final boundary = t.renderObject<RenderRepaintBoundary>(
          find.byType(RepaintBoundary).first,
        );
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(
            '${Platform.environment['SCREENSHOT_DIR']}/tokens-$state-$width.png',
          ).writeAsBytes(data!.buffer.asUint8List());
          image.dispose();
        });
      }

      await t.ensureVisible(find.text('2 tokens'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('token-t1')), findsNothing);
      expect(find.text('Revoke token'), findsNothing);
      expect(find.byKey(const Key('new-token-p1')), findsOneWidget);
      await capture('collapsed');
      await t.tap(find.text('2 tokens'));
      await t.pumpAndSettle();
      for (final id in ['t1', 't2']) {
        expect(find.byKey(Key('token-$id')), findsOneWidget);
      }
      expect(find.text('Revoke'), findsNWidgets(2));
      expect(find.byKey(const Key('token-revoke-t3')), findsNothing);
      expect(find.byKey(const Key('token-t3')), findsNothing);
      await t.ensureVisible(find.byKey(const Key('profile-revoke-p1')));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      await capture('expanded');
      await t.ensureVisible(find.text('2 tokens'));
      await t.tap(find.text('2 tokens'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('token-t1')), findsNothing);
    });
  }

  testWidgets(
    'existing profiles hydrate from the API; token and profile revoke are separate',
    (t) async {
      final rec = await open(t, {
        '/v1/manage/machine/profiles/list': '{"profiles":[{"profileId":"p1","name":"ci box","mode":"all","createdAt":1700000000000,"revokedAt":null,"entryIds":[],"tokens":[{"tokenId":"t1","createdAt":1700000000000,"expiresAt":null,"revokedAt":null},{"tokenId":"t2","createdAt":1700000000000,"expiresAt":1700000001000,"revokedAt":null}]},{"profileId":"p2","name":"old","mode":"all","createdAt":1,"revokedAt":5,"entryIds":[],"tokens":[]}]}',
      }, []);
      expect(find.byKey(const Key('profile-p1')), findsOneWidget);
      expect(find.byKey(const Key('profile-p2')), findsNothing);
      expect(find.text('old'), findsNothing);
      expect(find.text('2 tokens'), findsOneWidget);
      expect(find.byKey(const Key('token-t1')), findsNothing);
      await t.tap(find.text('2 tokens'));
      await t.pumpAndSettle();
      expect(find.textContaining('never expires'), findsOneWidget);
      expect(find.textContaining('Expired'), findsOneWidget);
      expect(
        find.byKey(const Key('new-token-p2')),
        findsNothing,
        reason: 'revoked profile offers no new token',
      );
      await t.ensureVisible(find.byKey(const Key('token-revoke-t1')));
      await t.tap(find.byKey(const Key('token-revoke-t1')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('token-revoke-yes')));
      await t.pumpAndSettle();
      expect(rec.calls.firstWhere((c) => c.$1.endsWith('token/revoke')).$2, {
        'profileId': 'p1',
        'tokenId': 't1',
      });
      expect(rec.calls.any((c) => c.$1.endsWith('profile/revoke')), isFalse);
      await t.ensureVisible(find.byKey(const Key('profile-revoke-p1')));
      await t.tap(find.byKey(const Key('profile-revoke-p1')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('profile-revoke-yes')));
      await t.pumpAndSettle();
      expect(rec.calls.firstWhere((c) => c.$1.endsWith('profile/revoke')).$2, {
        'profileId': 'p1',
      });
    },
  );

  testWidgets('invite dialog shows QR and 3-day copy', (t) async {
    await open(t, {
      '/v1/manage/sharing/contacts/list': '{"contacts":[]}',
      '/v1/manage/sharing/invite/create': '{"token":"tok1234567890abcdefABCDEF1234567890","inviteId":"i1","expiresAt":9}',
    }, []);
    await t.tap(find.byKey(const Key('invite-button')));
    await t.pumpAndSettle();
    if (find.byKey(const Key('terms-confirm')).evaluate().isNotEmpty &&
        t
                .widget<FilledButton>(find.byKey(const Key('terms-confirm')))
                .onPressed ==
            null) {
      await t.tap(find.byKey(const Key('mode-all')));
      await t.pumpAndSettle();
    }
    await t.tap(find.byKey(const Key('terms-confirm')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('invite-link')), findsOneWidget);
    expect(find.byType(QrView), findsOneWidget);
    expect(find.textContaining('expires in 3 days'), findsOneWidget);
    if (!_shots) return;
    await expectLater(
      find.byKey(const Key('invite-link')),
      matchesGoldenFile('goldens/sharing_invite_qr.png'),
    );
  });
}

class FakeContacts implements ContactEmailSource {
  FakeContacts({this.permission = false, this.results = const []});
  final bool permission;
  final List<ContactEmailSuggestion> results;
  final queries = <String>[];
  @override
  Future<bool> needsPermission() async => permission;
  @override
  Future<List<ContactEmailSuggestion>> suggest(String query) async {
    queries.add(query);
    return results;
  }
}

class _DelayedContacts implements ContactEmailSource {
  final requests = <String, Completer<List<ContactEmailSuggestion>>>{};
  @override
  Future<bool> needsPermission() async => false;
  @override
  Future<List<ContactEmailSuggestion>> suggest(String query) =>
      (requests[query] = Completer<List<ContactEmailSuggestion>>()).future;
}

class _ThrowingContacts implements ContactEmailSource {
  @override
  Future<bool> needsPermission() => throw MissingPluginException('no host');
  @override
  Future<List<ContactEmailSuggestion>> suggest(String query) =>
      throw MissingPluginException('no host');
}

void shareByEmailTests() {
  group('share by email', () {
    Future<(Recording, ContactEmailSource)> openEmail(
      WidgetTester t,
      ContactEmailSource source,
    ) async {
      final rec = Recording({});
      t.view.physicalSize = const Size(900, 1600);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        RepaintBoundary(
          child: MaterialApp(
            theme: otpandaTheme(),
            home: Scaffold(
              body: SharingPage(
                client: SharingClient(rec),
                entries: entries,
                copy: (s) async {},
                contacts: source,
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      return (rec, source);
    }

    testWidgets('typed email shares with generic confirmation', (t) async {
      final (rec, _) = await openEmail(t, FakeContacts());
      await t.tap(find.byKey(const Key('share-email-button')));
      await t.pumpAndSettle();
      await t.enterText(
        find.byKey(const Key('share-email-field')),
        'person@example.test',
      );
      await t.tap(find.byKey(const Key('share-email-next')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('mode-all')));
      await t.pumpAndSettle();
      await t.tap(find.text('Share'));
      await t.pumpAndSettle();
      final call = rec.calls.firstWhere(
        (c) => c.$1 == '/v1/manage/sharing/share-by-email',
      );
      expect(call.$2, {
        'email': 'person@example.test',
        'mode': 'all',
        'entryIds': <String>[],
        'canDelegate': false,
      });
      expect(find.byKey(const Key('share-email-sent')), findsOneWidget);
      expect(find.textContaining('single-use invite'), findsOneWidget);
    });

    testWidgets(
      'late suggestions cannot replace the current query or picked address',
      (t) async {
        final source = _DelayedContacts();
        final (rec, _) = await openEmail(t, source);
        await t.tap(find.byKey(const Key('share-email-button')));
        await t.pumpAndSettle();
        final field = find.byKey(const Key('share-email-field'));
        expect(source.requests.keys, ['']);
        await t.enterText(field, 'new');
        source.requests['']!.complete(const [
          ContactEmailSuggestion('old@example.test', 'Old'),
        ]);
        await t.pump();
        expect(find.text('Old'), findsNothing);
        await t.pump(const Duration(milliseconds: 251));
        source.requests['new']!.complete(const [
          ContactEmailSuggestion('new@example.test', 'New'),
        ]);
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('suggestion-new@example.test')));
        await t.pumpAndSettle();
        expect(t.widget<TextField>(field).controller!.text, 'new@example.test');
        expect(find.byKey(const Key('suggestion-list')), findsNothing);
        expect(
          rec.calls.where((c) => c.$1.endsWith('share-by-email')),
          isEmpty,
        );
      },
    );

    testWidgets('contact suggestions fill the field', (t) async {
      final source = FakeContacts(
        results: const [ContactEmailSuggestion('dana@example.test', 'Dana')],
      );
      await openEmail(t, source);
      await t.tap(find.byKey(const Key('share-email-button')));
      await t.pumpAndSettle();
      expect(
        find.byKey(const Key('suggestion-dana@example.test')),
        findsOneWidget,
      );
      await t.tap(find.byKey(const Key('suggestion-dana@example.test')));
      await t.pumpAndSettle();
      expect(find.text('dana@example.test'), findsWidgets);
      expect(
        find.byKey(const Key('suggestion-dana@example.test')),
        findsNothing,
      );
    });

    testWidgets('many suggestions scroll inside a short dialog, no overflow', (
      t,
    ) async {
      final source = FakeContacts(
        results: [
          for (var i = 1; i <= 40; i++)
            ContactEmailSuggestion('p$i@example.test', 'Person $i'),
        ],
      );
      await openEmail(t, source);
      // A short screen, like an open keyboard leaves.
      t.view.physicalSize = const Size(360, 420);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.tap(find.byKey(const Key('share-email-button')));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.byKey(const Key('suggestion-list')), findsOneWidget);
      expect(
        find.byKey(const Key('suggestion-p1@example.test')),
        findsOneWidget,
      );
      // The last allowed one is reachable by scrolling; the cap holds.
      await t.scrollUntilVisible(
        find.byKey(const Key('suggestion-p30@example.test')),
        80,
        scrollable: find.descendant(
          of: find.byKey(const Key('suggestion-list')),
          matching: find.byType(Scrollable),
        ),
      );
      expect(t.takeException(), isNull);
      expect(
        find.byKey(const Key('suggestion-p30@example.test')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('suggestion-p31@example.test')),
        findsNothing,
      );
      // The dialog buttons stay on screen.
      expect(find.byKey(const Key('share-email-next')), findsOneWidget);
    });

    testWidgets(
      'suggestion shows the contact name first and the address below it',
      (t) async {
        final source = FakeContacts(
          results: const [
            ContactEmailSuggestion('dana@example.test', 'Dana Levi'),
            ContactEmailSuggestion('plain@example.test', 'plain@example.test'),
            ContactEmailSuggestion('blank@example.test', '  '),
            ContactEmailSuggestion('none@example.test', null),
          ],
        );
        await openEmail(t, source);
        await t.tap(find.byKey(const Key('share-email-button')));
        await t.pumpAndSettle();
        final dana = find.byKey(const Key('suggestion-dana@example.test'));
        final primary = find.descendant(
          of: dana,
          matching: find.byKey(const Key('suggestion-primary')),
        );
        final secondary = find.descendant(
          of: dana,
          matching: find.byKey(const Key('suggestion-secondary')),
        );
        expect(t.widget<Text>(primary).data, 'Dana Levi');
        expect(t.widget<Text>(secondary).data, 'dana@example.test');
        expect(t.getTopLeft(primary).dy, lessThan(t.getTopLeft(secondary).dy));
        // A contact with no name (Android reports the address as its name, or
        // nothing) shows the address once, never twice.
        for (final e in ['plain', 'blank', 'none']) {
          final row = find.byKey(Key('suggestion-$e@example.test'));
          expect(
            find.descendant(of: row, matching: find.text('$e@example.test')),
            findsOneWidget,
            reason: e,
          );
          expect(
            find.descendant(
              of: row,
              matching: find.byKey(const Key('suggestion-secondary')),
            ),
            findsNothing,
            reason: e,
          );
        }
        // Tapping any row still fills the address, not the name.
        await t.tap(dana);
        await t.pumpAndSettle();
        expect(
          t
              .widget<TextField>(find.byKey(const Key('share-email-field')))
              .controller!
              .text,
          'dana@example.test',
        );
      },
    );

    for (final dark in [false, true]) {
      for (final w in [320.0, 390.0, 1280.0]) {
        testWidgets('suggestion pixels ${dark ? 'dark' : 'light'} $w', (
          t,
        ) async {
          for (final f in [
            ('Figtree', [400, 500, 600, 700]),
            ('BricolageGrotesque', [700, 800]),
          ]) {
            final l = FontLoader(f.$1);
            for (final n in f.$2) {
              l.addFont(
                Future.value(
                  ByteData.sublistView(
                    File('assets/fonts/${f.$1}-$n.ttf').readAsBytesSync(),
                  ),
                ),
              );
            }
            await l.load();
          }
          var root = File(Platform.resolvedExecutable).parent;
          const rel =
              'bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';
          while (!File('${root.path}/$rel').existsSync()) {
            root = root.parent;
          }
          final icons = FontLoader('MaterialIcons')
            ..addFont(
              Future.value(
                ByteData.sublistView(
                  File('${root.path}/$rel').readAsBytesSync(),
                ),
              ),
            );
          await icons.load();
          final source = FakeContacts(
            results: const [
              ContactEmailSuggestion('dana.levi@example.test', 'Dana Levi'),
              ContactEmailSuggestion(
                'a-very-long-address-for-wrapping@example.test',
                'A Contact With A Rather Long Display Name',
              ),
              ContactEmailSuggestion(
                'plain@example.test',
                'plain@example.test',
              ),
            ],
          );
          final rec = Recording({});
          t.view.physicalSize = Size(w * 2, 760 * 2);
          t.view.devicePixelRatio = 2;
          addTearDown(t.view.reset);
          await t.pumpWidget(
            RepaintBoundary(
              key: const Key('shot'),
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: dark ? otpandaDarkTheme() : otpandaTheme(),
                home: Scaffold(
                  body: SharingPage(
                    client: SharingClient(rec),
                    entries: entries,
                    copy: (s) async {},
                    contacts: source,
                  ),
                ),
              ),
            ),
          );
          await t.pumpAndSettle();
          await t.tap(find.byKey(const Key('share-email-button')));
          await t.pumpAndSettle();
          await t.enterText(find.byKey(const Key('share-email-field')), 'd');
          await t.pump(const Duration(seconds: 1));
          await t.pumpAndSettle();
          expect(find.byKey(const Key('suggestion-primary')), findsNWidgets(3));
          await t.runAsync(() async {
            final img = await t
                .renderObject<RenderRepaintBoundary>(
                  find.byKey(const Key('shot')),
                )
                .toImage(pixelRatio: 1);
            final d = await img.toByteData(format: ui.ImageByteFormat.png);
            Directory('build/test-evidence').createSync(recursive: true);
            File(
              'build/test-evidence/contact-suggestions-${dark ? 'dark' : 'light'}-${w.toInt()}.png',
            ).writeAsBytesSync(d!.buffer.asUint8List());
          });
        });
      }
    }

    testWidgets('bridge failure leaves manual entry without suggestions', (
      t,
    ) async {
      final source = _ThrowingContacts();
      await openEmail(t, source);
      await t.tap(find.byKey(const Key('share-email-button')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('share-email-suggest')), findsNothing);
      await t.enterText(find.byKey(const Key('share-email-field')), 'a@b.co');
      await t.pump(const Duration(milliseconds: 300));
      expect(t.takeException(), isNull);
      expect(find.byKey(const Key('share-email-next')), findsOneWidget);
    });

    testWidgets('permission needed shows an explicit affordance first', (
      t,
    ) async {
      final source = FakeContacts(permission: true);
      await openEmail(t, source);
      await t.tap(find.byKey(const Key('share-email-button')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('share-email-suggest')), findsOneWidget);
      expect(source.queries, isEmpty, reason: 'no contact read before the ask');
      await t.tap(find.byKey(const Key('share-email-suggest')));
      await t.pumpAndSettle();
      expect(source.queries, isNotEmpty);
      expect(find.byKey(const Key('share-email-suggest')), findsNothing);
    });
  });
  testWidgets(
    'panel keeps one state across rebuilds, so it fetches once (#438)',
    (t) async {
      final rec = Recording({});
      final tick = ValueNotifier<int>(0);
      addTearDown(tick.dispose);
      await t.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: ValueListenableBuilder<int>(
            valueListenable: tick,
            builder: (_, _, _) => Scaffold(
              body: SharingPage(
                // Same key the codes page builds each second; ids is a new
                // list every build.
                key: sharingPanelKey(('owner', 'key', 1), ['e2', 'e1']),
                client: SharingClient(rec),
                entries: entries,
                initialEntryIds: {'e1', 'e2'},
                copy: (_) async {},
                share: (_) async {},
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final first = rec.calls.length;
      expect(first, greaterThan(0));
      for (var i = 1; i <= 5; i++) {
        tick.value = i;
        await t.pump(const Duration(seconds: 1));
        await t.pumpAndSettle();
      }
      expect(
        rec.calls.length,
        first,
        reason: 'rebuilds must not recreate the panel and refetch',
      );
      expect(
        sharingPanelKey('a', ['b', 'a']) == sharingPanelKey('a', ['a', 'b']),
        isTrue,
      );
      expect(
        sharingPanelKey('a', ['a']) == sharingPanelKey('a', ['a', 'b']),
        isFalse,
      );
    },
  );
}
