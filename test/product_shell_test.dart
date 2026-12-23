import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:otpanda_client/copy_hint.dart';
import 'package:otpanda_client/organization_contract.dart';

import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'dart:convert';
import 'dart:io';
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/adaptive_panel.dart';
import 'package:otpanda_client/account_details_page.dart';
import 'package:otpanda_client/main.dart';
import 'package:otpanda_client/branding.dart';
import 'package:otpanda_client/product_shell.dart';

import 'package:otpanda_client/avatar_cache.dart';
import 'package:otpanda_client/profile_header.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/service_logo.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/tile_display_preference.dart';

class _NullAvatarStore implements AvatarStore {
  const _NullAvatarStore();
  @override
  Future<CachedAvatar?> read(String key) async => null;
  @override
  Future<void> write(String key, Uint8List bytes) async {}
}

class FakeTransport implements BrowserSessionBridge {
  String state = 'restored';
  @override
  String get status => state;
  @override
  Future<void> get ready async {}
  @override
  void clear() {
    state = 'idle';
  }

  @override
  void logout() {
    clear();
  }

  @override
  Future<void> start(String mode) async {}
  @override
  Future<void> passkey() async {}
  @override
  Future<SessionResponse> organize(String method, String body) async =>
      const SessionResponse(404, '{}');
  @override
  Future<SessionResponse> copied(String id, int at) async =>
      const SessionResponse(404, '{}');
  final Map<String, SessionResponse> routes;
  int calls = 0;
  Future<SessionResponse> Function(String)? handler;
  FakeTransport(this.routes);
  @override
  Future<SessionResponse> read(String path) async {
    calls++;
    if (handler != null) return handler!(path);
    return routes[path] ?? const SessionResponse(500, '{}');
  }
}

class ManagedFake extends FakeTransport
    implements EntryManagementBridge, EntryDeleteBridge {
  final calls2 = <String>[];
  Object? failWith;
  int? failAfter;
  ManagedFake(super.routes);
  Future<void> _do(String c) async {
    calls2.add(c);
    if (failAfter != null && calls2.length > failAfter!) throw StateError('x');
    if (failWith != null) throw failWith!;
  }

  @override
  Future<void> renameEntry(String id, String label) => _do('rename $id $label');
  @override
  Future<void> updateAccount(String id, String? a) => _do('account $id $a');
  @override
  Future<void> deleteEntry(String id) => _do('delete $id');
}

class RemovalFake extends ManagedFake implements EntryRemovalBridge {
  RemovalFake(super.routes);
  @override
  Future<void> removeSharedEntry(String id) => _do('remove $id');
}

class RenameOnlyFake extends FakeTransport implements EntryManagementBridge {
  RenameOnlyFake(super.routes);
  @override
  Future<void> renameEntry(String id, String label) async {}
  @override
  Future<void> updateAccount(String id, String? a) async {}
}

class AssignFake extends FakeTransport implements AssignmentBridge {
  final prepared = <String>[];
  String st = 'idle';
  AssignFake(super.routes);
  @override
  Future<String> assignmentPrepare(String target) async {
    prepared.add(target);
    throw StateError('stop here');
  }

  @override
  Future<String> assignmentConfirm() async => 'idle';
  @override
  Future<String> assignmentReconcile() async => 'idle';
  @override
  String get assignmentState => st;
  @override
  void assignmentDismiss() {}
}

SessionResponse ok(Object o) => SessionResponse(200, jsonEncode(o));
const now = 1000000;
Map<String, SessionResponse> routes({
  List entries = const [],
  List codes = const [],
}) => {
  '/v1/manage/session': ok({'ownerId': 'o', 'expiresAt': now + 600000}),
  '/v1/manage/entries': ok({'entries': entries}),
  '/v1/manage/active-codes': ok({'records': codes}),
  '/v1/manage/sources': ok({'sources': []}),
  '/v1/manage/unassigned': ok({'records': []}),
};

Future<void> pump(
  WidgetTester t,
  FakeTransport tr, {
  bool out = false,
  bool dark = false,
  bool assignmentEnabled = false,
  bool entryEditEnabled = true,
  CopyHintStore? copyHintStore,
  Future<void> Function(ReceivedCode)? onCopyAssigned,
  OrganizationStore? organization,
  bool showTags = false,
  TileDisplayPreference? tileDisplayPreference,
  String? navigation,
  ValueChanged<String>? onNavigate,
  ValueChanged<Set<String>>? onShareEntries,
  Widget Function(Set<String>, VoidCallback)? sharePanelBuilder,
  Future<TagSaveResult> Function()? saveQuietly,
  Future<bool> Function()? save,
  bool panelScope = false,
  int Function()? clock,
}) async {
  t.view.physicalSize = const Size(360, 800);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  final controller = ReadWorkspaceController(bridge: tr, clock: clock ?? () => now);
  addTearDown(controller.dispose);
  await controller.refresh();
  await t.pumpWidget(
    MaterialApp(
      theme: dark ? otpandaDarkTheme() : otpandaTheme(),
      home: maybeScope(
        panelScope,
        ProductShell(
          showHeaderBrand:
              true, // Existing shell layout/goldens exercise web chrome.
        controller: controller,
        onShareEntries: onShareEntries,
        sharePanelBuilder: sharePanelBuilder,
        navigation: navigation,
        onNavigate: onNavigate,
        organization: organization,
        saveOrganizationQuietly: saveQuietly == null ? null : (_) => saveQuietly(),
          saveOrganization: save == null ? null : (_) => save(),
        showTileTags: showTags,
        tileDisplayPreference: tileDisplayPreference,
        copyHintStore: copyHintStore,
        assignmentEnabled: assignmentEnabled,
        entryEditEnabled: entryEditEnabled,
        onCopyAssigned: onCopyAssigned ?? (_) async {},
        onCopyPrivate: (_) async {},
        clock: clock ?? () => now,
          onSignedOut: () {},
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
}

Widget maybeScope(bool panelScope, Widget child) =>
    panelScope ? AdaptivePanelScope(child: child) : child;

class _DeviceTagsStore implements TileDisplayStore {
  var saved = false;
  var fail = false;
  Completer<void>? saveGate;

  @override
  Future<bool> showTags() async => saved;

  @override
  Future<void> setShowTags(bool enabled) async {
    await saveGate?.future;
    if (fail) throw StateError('not saved');
    saved = enabled;
  }
}

void main() {
  testWidgets('Codes tag rows follow only the committed device preference', (t) async {
    final storage = _DeviceTagsStore();
    final pref = TileDisplayPreference(storage);
    addTearDown(pref.dispose);
    final org = OrganizationStore();
    final tr = FakeTransport(routes(entries: [
      {'entry_id': 'alpha', 'service_name': 'Example', 'account_name': 'demo', 'capabilities': {'manage': true}},
    ]));
    await pump(t, tr, organization: org, tileDisplayPreference: pref);
    expect(find.text('Add tags'), findsNothing);
    storage.saveGate = Completer<void>();
    final write = pref.setShowTags(true);
    await t.pump();
    expect(find.text('Add tags'), findsNothing);
    storage.saveGate!.complete();
    await write;
    await t.pumpAndSettle();
    expect(find.text('Add tags'), findsOneWidget);
    storage.fail = true;
    await expectLater(pref.setShowTags(false), throwsStateError);
    await t.pumpAndSettle();
    expect(find.text('Add tags'), findsOneWidget);
    storage.fail = false;
    await pref.setShowTags(false);
    await t.pumpAndSettle();
    expect(find.text('Add tags'), findsNothing);
  });

  for (final width in [320.0, 360.0, 390.0, 391.0, 412.0, 430.0, 1100.0, 1920.0]) {
    testWidgets(
      'Share remains beside Delete at $width and preserves exact selection',
      (t) async {
        final selected = <Set<String>>[];
        final tr = RemovalFake(
          routes(
            entries: [
              {
                'entry_id': 'a',
                'service_name': 'Alpha',
                'account_name': 'me',
                'capabilities': {'manage': true},
              },
              {
                'entry_id': 'b',
                'service_name': 'Beta',
                'account_name': 'other',
                'capabilities': {'manage': true},
              },
            ],
          ),
        );
        await pump(
          t,
          tr,
          dark: width == 391,
          onShareEntries: selected.add,
          sharePanelBuilder: (ids, close) =>
              SizedBox(key: const Key('sharing-panel'), child: Text('$ids')),
        );
        t.view.physicalSize = Size(width, 800);
        await t.pumpAndSettle();
        await t.longPress(find.text('Alpha'));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('selection-share')), findsOneWidget);
        expect(find.byKey(const Key('selection-delete')), findsOneWidget);
        expect(find.byIcon(Icons.people_outline), findsOneWidget);
        if (width < 700) {
          final controls = [
            find.byTooltip('Clear selection'),
            find.byTooltip('Pin'),
            find.byTooltip('Tags'),
            find.byTooltip('Share'),
            find.byTooltip('Delete'),
            find.byTooltip('Details'),
          ];
          final rects = controls.map(t.getRect).toList();
          for (final r in rects) {
            expect(r.center.dy, closeTo(rects.first.center.dy, 0.01));
            expect(r.height, 48);
            expect(r.width, 44);
          }
          final count = t.getRect(find.text('1'));
          expect(count.left, closeTo(rects.first.right, 0.01));
          expect(rects[1].left, greaterThan(count.right));
          for (var i = 2; i < rects.length; i++) {
            expect(rects[i].left, closeTo(rects[i - 1].right, 0.01));
          }
        }

        if (Platform.environment['SCREENSHOT_DIR'] != null) {
          final boundary = t.renderObject<RenderRepaintBoundary>(
            find.byType(RepaintBoundary).first,
          );
          await t.runAsync(() async {
            final image = await boundary.toImage();
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            await File(
              '${Platform.environment['SCREENSHOT_DIR']}/share-toolbar-$width.png',
            ).writeAsBytes(data!.buffer.asUint8List());
            image.dispose();
          });
        }
        await t.tap(find.byKey(const Key('selection-share')));
        await t.pumpAndSettle();
        if (width > 700) {
          // Desktop opens the sharing screen in the side panel instead:
          // floating with an overlay on medium screens, docked on very wide
          // ones.
          expect(selected, isEmpty);
          expect(find.byKey(const Key('sharing-panel')), findsOneWidget);
          expect(find.text('{a}'), findsOneWidget);
          if (adaptivePanelModeFor(width) == AdaptivePanelMode.docked) {
            expect(
              find.byKey(const Key('details-right-panel')),
              findsOneWidget,
            );
            expect(find.byKey(const Key('adaptive-side-panel')), findsNothing);
          } else {
            expect(find.byKey(const Key('details-right-panel')), findsNothing);
            expect(
              find.byKey(const Key('adaptive-side-panel')),
              findsOneWidget,
            );
          }
        } else {
          // Mobile opens the sharing screen full screen through the same
          // details route, never the settings page.
          expect(selected, isEmpty);
          expect(find.byKey(const Key('sharing-panel')), findsOneWidget);
          expect(find.text('{a}'), findsOneWidget);
        }
        expect(tr.calls2, isEmpty);
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets('Share falls back to onShareEntries without a panel builder', (
    t,
  ) async {
    final selected = <Set<String>>[];
    final tr = RemovalFake(
      routes(
        entries: [
          {
            'entry_id': 'a',
            'service_name': 'Alpha',
            'account_name': 'me',
            'capabilities': {'manage': true},
          },
        ],
      ),
    );
    await pump(t, tr, onShareEntries: selected.add);
    t.view.physicalSize = const Size(390, 800);
    await t.pumpAndSettle();
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('selection-share')));
    await t.pumpAndSettle();
    expect(selected, [
      {'a'},
    ]);
    expect(t.takeException(), isNull);
  });
  for (final width in [1100.0, 1920.0]) {
    testWidgets('details panel follows the adaptive rules at $width', (
      t,
    ) async {
      final tr = RemovalFake(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Alpha',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
        ),
      );
      await pump(t, tr);
      t.view.physicalSize = Size(width, 800);
      await t.pumpAndSettle();
      await t.longPress(find.text('Alpha'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Details'));
      await t.pumpAndSettle();
      expect(find.byType(AccountDetailsPage), findsOneWidget);
      final screenshotDir = Platform.environment['SCREENSHOT_DIR'];
      if (screenshotDir != null) {
        final boundary = t.renderObject<RenderRepaintBoundary>(
          find.byType(RepaintBoundary).first,
        );
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$screenshotDir/codes-details-$width.png').writeAsBytes(
            data!.buffer.asUint8List(),
          );
          image.dispose();
        });
      }
      if (adaptivePanelModeFor(width) == AdaptivePanelMode.docked) {
        // Very wide: docked, no overlay, main content stays interactive.
        expect(find.byKey(const Key('details-right-panel')), findsOneWidget);
        expect(find.byKey(const Key('adaptive-side-panel')), findsNothing);
        await t.tapAt(const Offset(20, 400));
        await t.pumpAndSettle();
        expect(find.byType(AccountDetailsPage), findsOneWidget);
      } else {
        // Medium: floating over a blocking overlay; a tap outside closes.
        expect(find.byKey(const Key('details-right-panel')), findsNothing);
        expect(find.byKey(const Key('adaptive-side-panel')), findsOneWidget);
        await t.tapAt(const Offset(20, 400));
        await t.pumpAndSettle();
        expect(find.byType(AccountDetailsPage), findsNothing);
      }
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('one side panel at a time: a docking flow replaces the details and the details replace it back', (
    t,
  ) async {
    final tr = RemovalFake(
      routes(
        entries: [
          {
            'entry_id': 'a',
            'service_name': 'Alpha',
            'account_name': 'me',
            'capabilities': {'manage': true},
          },
        ],
      ),
    );
    await pump(t, tr, panelScope: true);
    t.view.physicalSize = const Size(1920, 800);
    await t.pumpAndSettle();
    final host = AdaptivePanelScope.maybeOf(
      t.element(find.byType(ProductShell)),
      listen: false,
    )!;

    // Open the details view, then dock a flow: the flow replaces them.
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Details'));
    await t.pumpAndSettle();
    expect(find.byType(AccountDetailsPage), findsOneWidget);
    host.open<void>(
      (_) => const AdaptivePanel(
        title: 'Docked flow',
        child: Text('Docked body'),
      ),
    ).ignore();
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.text('Docked body'), findsOneWidget);
    expect(find.byType(AccountDetailsPage), findsNothing);

    // Opening details again replaces the docked flow. The selection from
    // before is still active, so no second long-press (that would toggle it
    // off).
    await t.tap(find.byTooltip('Details'));
    await t.pumpAndSettle();
    expect(find.byType(AccountDetailsPage), findsOneWidget);
    expect(find.text('Docked body'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('docked panel keeps its draft and current barrier on resize', (
    t,
  ) async {
    await pump(t, FakeTransport(routes()), panelScope: true);
    t.view.physicalSize = const Size(1920, 800);
    await t.pump();
    final host = AdaptivePanelScope.maybeOf(
      t.element(find.byType(ProductShell)),
      listen: false,
    )!;
    Future<void> settle() async {
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
    }

    const field = Key('dock-draft');
    final first = host.open<String>(
      (_) => const AdaptivePanel(
        title: 'Keep this panel open',
        child: TextField(key: field),
      ),
      dismissible: false,
    );
    await settle();
    expect(find.byKey(const Key('details-right-panel')), findsOneWidget);
    await t.enterText(find.byKey(field), 'Synthetic draft');
    t.view.physicalSize = const Size(1100, 800);
    await settle();
    expect(find.byKey(const Key('adaptive-side-panel')), findsOneWidget);
    await t.tapAt(const Offset(20, 400));
    await settle();
    expect(find.text('Synthetic draft'), findsOneWidget);
    final dir = Platform.environment['SCREENSHOT_DIR'];
    if (dir != null) {
      final boundary = t.renderObject<RenderRepaintBoundary>(
        find.byType(RepaintBoundary).first,
      );
      await t.runAsync(() async {
        final image = await boundary.toImage();
        try {
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$dir/riverpod-docked-panel-resized.png').writeAsBytes(
            data!.buffer.asUint8List(),
          );
        } finally {
          image.dispose();
        }
      });
    }
    final second = host.open<String>(
      (_) => const AdaptivePanel(
        title: 'Replacement panel',
        child: Text('New panel body'),
      ),
    );
    await settle();
    expect(await first, isNull);
    expect(find.text('Synthetic draft'), findsNothing);
    expect(find.text('New panel body'), findsOneWidget);
    await t.tapAt(const Offset(20, 400));
    await settle();
    expect(find.text('New panel body'), findsNothing);
    expect(await second, isNull);
    expect(t.takeException(), isNull);
  });

  for (final width in [1100.0, 1920.0]) {
    testWidgets('details panel follows the adaptive rules at $width', (
      t,
    ) async {
      final tr = RemovalFake(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Alpha',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
        ),
      );
      await pump(t, tr);
      t.view.physicalSize = Size(width, 800);
      await t.pumpAndSettle();
      await t.longPress(find.text('Alpha'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Details'));
      await t.pumpAndSettle();
      expect(find.byType(AccountDetailsPage), findsOneWidget);
      if (adaptivePanelModeFor(width) == AdaptivePanelMode.docked) {
        // Very wide: docked, no overlay, main content stays interactive.
        expect(find.byKey(const Key('details-right-panel')), findsOneWidget);
        expect(find.byKey(const Key('adaptive-side-panel')), findsNothing);
        await t.tapAt(const Offset(20, 400));
        await t.pumpAndSettle();
        expect(find.byType(AccountDetailsPage), findsOneWidget);
      } else {
        // Medium: floating over a blocking overlay; a tap outside closes.
        expect(find.byKey(const Key('details-right-panel')), findsNothing);
        expect(find.byKey(const Key('adaptive-side-panel')), findsOneWidget);
        await t.tapAt(const Offset(20, 400));
        await t.pumpAndSettle();
        expect(find.byType(AccountDetailsPage), findsNothing);
      }
      expect(t.takeException(), isNull);
    });
  }


  setUpAll(() async {
    if (Platform.isLinux && Platform.environment['TEST_NO_FONTS'] != '1') {
      for (final family in ['Figtree', 'BricolageGrotesque']) {
        final loader = FontLoader(family);
        for (final weight
            in (family == 'Figtree' ? [400, 500, 600, 700] : [700, 800])) {
          final name = family == 'Figtree' ? 'Figtree' : 'BricolageGrotesque';
          loader.addFont(
            Future.value(
              ByteData.sublistView(
                File('assets/fonts/$name-$weight.ttf').readAsBytesSync(),
              ),
            ),
          );
        }
        await loader.load();
      }
      final icons = FontLoader('MaterialIcons')
        ..addFont(
          Future.value(
            ByteData.sublistView(
              File(
                '${Platform.environment['FLUTTER_ROOT'] ?? '/downloads/otpanda/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
              ).readAsBytesSync(),
            ),
          ),
        );
      await icons.load();
      final mono = FontLoader('CodeMono')
        ..addFont(
          Future.value(
            ByteData.sublistView(
              File('assets/fonts/CodeMono-Regular.ttf').readAsBytesSync(),
            ),
          ),
        );
      await mono.load();
    }
  });

  testWidgets(
    'shared routed Details is read-only even with management-capable transport',
    (t) async {
      final tr = ManagedFake(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Shared',
              'account_name': 'viewer',
              'capabilities': {'manage': false},
            },
          ],
        ),
      );
      await pump(t, tr, navigation: 'accounts/YQ');
      expect(find.byKey(const Key('account-details')), findsOneWidget);
      expect(find.byKey(const Key('entry-edit')), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(find.byKey(const Key('entry-save')), findsNothing);
      expect(find.byKey(const Key('entry-delete')), findsNothing);
      expect(tr.calls2, isEmpty);
    },
  );
  testWidgets(
    'a controlled detail route never reuses a replacement workspace',
    (t) async {
      ReadWorkspaceController workspace(String service) =>
          ReadWorkspaceController(
            bridge: FakeTransport(
              routes(
                entries: [
                  {
                    'entry_id': 'a',
                    'service_name': service,
                    'account_name': 'me',
                    'capabilities': {'manage': true},
                  },
                ],
              ),
            ),
            clock: () => now,
          );
      final first = workspace('Original service');
      final replacement = workspace('Replacement service');
      addTearDown(first.dispose);
      addTearDown(replacement.dispose);
      await first.refresh();
      await replacement.refresh();
      final log = <String>[];
      Future<void> mount(
        ReadWorkspaceController controller,
        String route,
      ) async {
        await t.pumpWidget(
          MaterialApp(
            home: ProductShell(
              controller: controller,
              navigation: route,
              onNavigate: log.add,
              onSignedOut: () {},
              onCopyAssigned: (_) async {},
              onCopyPrivate: (_) async {},
              clock: () => now,
            ),
          ),
        );
        await t.pumpAndSettle();
      }

      await mount(first, 'accounts/YQ');
      final detail = find.byKey(const Key('account-details'));
      expect(detail, findsOneWidget);
      await mount(replacement, 'accounts/YQ');
      expect(detail, findsNothing);
      expect(log, ['codes']);
      await mount(replacement, 'codes');
      await mount(replacement, 'accounts/YQ');
      expect(detail, findsOneWidget);
      expect(
        find.descendant(of: detail, matching: find.text('Replacement service')),
        findsWidgets,
      );
      expect(log, ['codes']);
    },
  );

  testWidgets('missing routed account returns home once after completed load', (
    t,
  ) async {
    final log = <String>[];
    await pump(
      t,
      FakeTransport(routes()),
      navigation: 'accounts/bWlzc2luZw',
      onNavigate: log.add,
    );
    await t.pump(const Duration(seconds: 3));
    expect(log, ['codes']);
    expect(find.byKey(const Key('account-details')), findsNothing);
  });
  testWidgets(
    'missing unassigned route returns home once when code and review absent',
    (t) async {
      final log = <String>[];
      await pump(
        t,
        FakeTransport(routes()),
        navigation: 'unassigned-details/c3Jj/ZXZlbnQ',
        onNavigate: log.add,
      );
      await t.pump(const Duration(seconds: 3));
      expect(log, ['codes']);
      expect(find.byKey(const Key('unassigned-details')), findsNothing);
    },
  );
  testWidgets(
    '32-character code and placeholder fit narrow screen without changing length',
    (t) async {
      final entry = {
        'entry_id': 'e',
        'service_name': 'Acme',
        'account_name': 'me',
        'digits': 32,
        'capabilities': {'manage': true},
      };
      await pump(t, FakeTransport(routes(entries: [entry])));
      expect(find.text('-' * 32), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      await pump(
        t,
        FakeTransport(
          routes(
            entries: [entry],
            codes: [
              {
                'entryId': 'e',
                'code': '1' * 32,
                'receivedAt': now - 1,
                'expiresAt': now + 60000,
              },
            ],
          ),
        ),
      );
      expect(find.text('1' * 32), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'first-use copy hint disappears only after success and stays gone',
    (t) async {
      final pref = TestCopyHint();
      final tr = FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'e',
              'service_name': 'Acme',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'e',
              'code': '123456',
              'receivedAt': now - 1000,
              'expiresAt': now + 60000,
            },
          ],
        ),
      );
      var allowCopy = false;
      await pump(
        t,
        tr,
        copyHintStore: pref,
        onCopyAssigned: (_) async {
          if (!allowCopy) throw StateError('test clipboard unavailable');
        },
      );
      expect(find.text('Tap a card to copy'), findsOneWidget);
      await t.tap(find.text('Acme'));
      await t.pump();
      expect(find.text('Copied'), findsNothing);
      expect(find.text('Tap a card to copy'), findsOneWidget);
      expect(pref.seen, isFalse);
      allowCopy = true;
      await t.tap(find.text('Acme'));
      await t.pump();
      expect(find.text('Copied'), findsOneWidget);
      expect(find.text('Tap a card to copy'), findsNothing);
      expect(pref.seen, true);
      await t.pumpWidget(const SizedBox());
      await t.pump();
      await pump(t, tr, copyHintStore: pref);
      expect(find.text('Tap a card to copy'), findsNothing);
    },
  );

  testWidgets('rapid copies show only the latest tile for its full interval', (
    t,
  ) async {
    final tr = FakeTransport(
      routes(
        entries: [
          for (final id in ['Alpha', 'Beta'])
            {
              'entry_id': id,
              'service_name': id,
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
        ],
        codes: [
          {
            'entryId': 'Alpha',
            'code': '123456',
            'receivedAt': now - 1,
            'expiresAt': now + 60000,
          },
          {
            'entryId': 'Beta',
            'code': '654321',
            'receivedAt': now - 1,
            'expiresAt': now + 60000,
          },
        ],
      ),
    );
    await pump(t, tr, copyHintStore: TestCopyHint());
    Finder copiedOn(String service) => find.descendant(
      of: find.ancestor(of: find.text(service), matching: find.byType(Card)),
      matching: find.text('Copied'),
    );
    await t.tap(find.text('Alpha'));
    await t.pump();
    expect(copiedOn('Alpha'), findsOneWidget);
    await t.pump(const Duration(milliseconds: 900));
    await t.tap(find.text('Beta'));
    await t.pump();
    expect(copiedOn('Alpha'), findsNothing);
    expect(copiedOn('Beta'), findsOneWidget);
    final screenshotDir = Platform.environment['SCREENSHOT_DIR'];
    if (screenshotDir != null) {
      await t.runAsync(() async {
        final boundary = t.renderObject<RenderRepaintBoundary>(
          find.byType(RepaintBoundary).first,
        );
        final image = await boundary.toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('$screenshotDir/codes-copy-feedback.png')
            .writeAsBytes(data!.buffer.asUint8List());
        image.dispose();
      });
    }
    await t.pump(const Duration(milliseconds: 600));
    expect(copiedOn('Beta'), findsOneWidget);
    await t.pump(const Duration(milliseconds: 800));
    expect(find.text('Copied'), findsNothing);
  });

  testWidgets('stale preference read cannot reopen tutorial after copy', (
    t,
  ) async {
    final pref = _DelayedCopyHint();
    final tr = FakeTransport(
      routes(
        entries: [
          {
            'entry_id': 'e',
            'service_name': 'Acme',
            'account_name': 'me',
            'capabilities': {'manage': true},
          },
        ],
        codes: [
          {
            'entryId': 'e',
            'code': '123456',
            'receivedAt': now - 1,
            'expiresAt': now + 60000,
          },
        ],
      ),
    );
    await pump(t, tr, copyHintStore: pref);
    expect(find.byKey(const Key('copy-tutorial-banner')), findsNothing);
    await t.tap(find.text('Acme'));
    await t.pump();
    expect(find.text('Copied'), findsOneWidget);
    expect(pref.seen, isTrue);
    pref.read.complete(false);
    await t.pump(const Duration(milliseconds: 1400));
    expect(find.text('Copied'), findsNothing);
    expect(find.byKey(const Key('copy-tutorial-banner')), findsNothing);
  });

  testWidgets('tutorial can be dismissed and stays dismissed on this device', (
    t,
  ) async {
    final pref = TestCopyHint();
    final tr = FakeTransport(
      routes(
        entries: [
          {
            'entry_id': 'e',
            'service_name': 'Acme',
            'account_name': 'me',
            'capabilities': {'manage': true},
          },
        ],
        codes: [
          {
            'entryId': 'e',
            'code': '123456',
            'receivedAt': now - 1000,
            'expiresAt': now + 60000,
          },
        ],
      ),
    );
    await pump(t, tr, copyHintStore: pref);
    expect(find.byKey(const Key('copy-tutorial-banner')), findsOneWidget);
    await t.tap(find.byKey(const Key('dismiss-copy-tutorial')));
    await t.pump();
    expect(find.byKey(const Key('copy-tutorial-banner')), findsNothing);
    expect(pref.seen, true);
    await t.pumpWidget(const SizedBox());
    await pump(t, tr, copyHintStore: pref);
    expect(find.byKey(const Key('copy-tutorial-banner')), findsNothing);
  });

  testWidgets(
    'no tutorial for empty or placeholder, appears when copyable code arrives',
    (t) async {
      final pref = TestCopyHint();
      final tr = FakeTransport(routes(entries: [], codes: []));
      await pump(t, tr, copyHintStore: pref);
      expect(find.byKey(const Key('copy-tutorial-banner')), findsNothing);
      expect(pref.seen, false);
      tr.routes.addAll(
        routes(
          entries: [
            {
              'entry_id': 'e',
              'service_name': 'Acme',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
          codes: [],
        ),
      );
      await t.pumpWidget(const SizedBox());
      await pump(t, tr, copyHintStore: pref);
      expect(find.byKey(const Key('copy-tutorial-banner')), findsNothing);
      expect(pref.seen, false);
      tr.routes.addAll(
        routes(
          entries: [
            {
              'entry_id': 'e',
              'service_name': 'Acme',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'e',
              'code': '123456',
              'receivedAt': now - 1000,
              'expiresAt': now + 60000,
            },
          ],
        ),
      );
      await t.pumpWidget(const SizedBox());
      await pump(t, tr, copyHintStore: pref);
      expect(find.byKey(const Key('copy-tutorial-banner')), findsOneWidget);
      expect(find.text('START HERE'), findsNothing);
      expect(pref.seen, false);
    },
  );

  testWidgets(
    'wide copy button and whole tile both copy, mobile alone has hint',
    (t) async {
      final pref = TestCopyHint();
      final tr = FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'e',
              'service_name': 'Acme',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'e',
              'code': '123456',
              'receivedAt': now - 1000,
              'expiresAt': now + 60000,
            },
          ],
        ),
      );
      await pump(t, tr, copyHintStore: pref);
      expect(find.byIcon(Icons.copy_outlined), findsNothing);
      expect(find.text('Tap a card to copy'), findsOneWidget);
      // The header brand image decodes on the real IO thread; wait for it so
      // the first golden never races the codec (#143 flake).
      await t.runAsync(
        () => precacheImage(
          MemoryImage(ottyImage),
          t.element(find.byType(ProductShell)),
        ),
      );
      await t.pumpAndSettle();
      if (Platform.isLinux) {
        await expectLater(
          find.byType(ProductShell),
          matchesGoldenFile('goldens/responsive-copy-mobile.png'),
        );
      }
      t.view.physicalSize = const Size(320, 740);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      if (Platform.isLinux) {
        await expectLater(
          find.byType(ProductShell),
          matchesGoldenFile('goldens/copy-tutorial-narrow.png'),
        );
      }
      t.platformDispatcher.textScaleFactorTestValue = 1.6;
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      if (Platform.isLinux) {
        await expectLater(
          find.byType(ProductShell),
          matchesGoldenFile('goldens/copy-tutorial-large-text.png'),
        );
      }
      t.platformDispatcher.clearTextScaleFactorTestValue();
      await t.pumpAndSettle();
      // #432: the selection affordance follows the platform, and widget tests
      // default to Android. The desktop golden expects desktop checkboxes,
      // so switch the platform along with the size.
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      t.view.physicalSize = const Size(1200, 900);
      await t.pumpAndSettle();
      expect(find.byIcon(Icons.copy_outlined), findsOneWidget);
      expect(find.text('Tap a card to copy'), findsNothing);
      if (Platform.isLinux) {
        await expectLater(
          find.byType(ProductShell),
          matchesGoldenFile('goldens/responsive-copy-desktop.png'),
        );
      }
      await t.tap(find.byIcon(Icons.copy_outlined));
      await t.pump();
      expect(find.text('Copied'), findsOneWidget);
      expect(pref.seen, true);
      await t.pump(const Duration(seconds: 2));
      await t.tap(find.text('Acme'));
      await t.pump();
      expect(find.text('Copied'), findsOneWidget);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      t.view.physicalSize = const Size(390, 844);
      await t.pumpAndSettle();
      expect(find.byIcon(Icons.copy_outlined), findsNothing);
      expect(find.text('Tap a card to copy'), findsNothing);
      await t.pumpWidget(const SizedBox());
      await pump(t, tr, copyHintStore: TestCopyHint());
      expect(find.text('Tap a card to copy'), findsOneWidget);
    },
  );
  testWidgets(
    'hint refresh failure retains visible code without transient warning',
    (t) async {
      var time = now;
      final tr = FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'e',
              'service_name': 'Example',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'e',
              'code': '123456',
              'receivedAt': now,
              'expiresAt': now + 300000,
            },
          ],
        ),
      );
      final c = ReadWorkspaceController(bridge: tr, clock: () => time);
      await c.refresh();
      await t.pumpWidget(
        MaterialApp(
          home: ProductShell(
            controller: c,
            clock: () => time,
            onSignedOut: () {},
            onCopyAssigned: (_) async {},
            onCopyPrivate: (_) async {},
          ),
        ),
      );
      expect(find.byTooltip('Copy code'), findsNothing);
      time += 30000;
      final pending = Completer<SessionResponse>();
      tr.handler = (_) => pending.future;
      final poll = c.refresh();
      await t.pump();
      expect(find.byTooltip('Copy code'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      pending.complete(const SessionResponse(503, '{}'));
      await poll;
      await t.pump();
      expect(find.byTooltip('Copy code'), findsNothing);
      expect(find.textContaining('Connection interrupted'), findsNothing);
      expect(
        find.textContaining('Connection to the server was lost'),
        findsNothing,
      );
      c.dispose();
    },
  );

  for (final width in [701.0, 800.0, 1000.0, 1100.0]) {
    testWidgets('account tiles keep the same side padding at $width', (t) async {
      final org = OrganizationStore()..reconcileEntries(['a', 'b', 'c']);
      final tr = RemovalFake(
        routes(
          entries: [
            for (final id in ['a', 'b', 'c'])
              {
                'entry_id': id,
                'service_name': 'Svc $id',
                'account_name': 'me',
                'capabilities': {'manage': true},
              },
          ],
          codes: const [],
        ),
      );
      await pump(t, tr, organization: org);
      t.view.physicalSize = Size(width, 800);
      await t.pumpAndSettle();
      final grid = t.getRect(find.byType(Wrap).first);
      expect(grid.left, greaterThanOrEqualTo(12));
      expect(grid.right, lessThanOrEqualTo(width - 12));
    });
  }

  for (final width in [320.0, 390.0, 701.0, 800.0, 1100.0, 1600.0, 391.0]) {
    testWidgets('selection header preserves code position at $width', (
      t,
    ) async {
      final org = OrganizationStore()..reconcileEntries(['a', 'b']);
      org.setPinned('a', true);
      final tr = RemovalFake(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Alpha',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
            {
              'entry_id': 'b',
              'service_name': 'Beta',
              'account_name': 'other',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'a',
              'code': '123456',
              'receivedAt': now - 180000,
              'expiresAt': now + 60000,
            },
            {
              'entryId': 'b',
              'code': '654321',
              'receivedAt': now - 180000,
              'expiresAt': now + 60000,
            },
          ],
        ),
      );
      await pump(t, tr, organization: org, dark: width == 391);
      t.view.physicalSize = Size(width, 800);
      await t.pumpAndSettle();
      final initialError = t.takeException();
      if (initialError != null) throw initialError;
      final before = t.getTopLeft(find.text('Alpha'));
      final codeBefore = t.getTopLeft(find.text('123 456'));
      final headerBefore = t.getSize(find.byKey(const Key('product-top-bar')));
      Future<void> capture(String state) async {
        if (Platform.environment['SCREENSHOT_DIR'] == null) return;
        final boundary = t.renderObject<RenderRepaintBoundary>(
          find.byType(RepaintBoundary).first,
        );
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(
            '${Platform.environment['SCREENSHOT_DIR']}/toolbar-$width-$state.png',
          ).writeAsBytes(data!.buffer.asUint8List());
          image.dispose();
        });
      }

      await capture('before');
      await t.longPress(find.text('Alpha'));
      await t.pumpAndSettle();
      expect(t.getTopLeft(find.text('Alpha')), before);
      expect(t.getTopLeft(find.text('123 456')), codeBefore);
      expect(t.getSize(find.byKey(const Key('product-top-bar'))), headerBefore);
      final desktop = width > 700;
      if (desktop) {
        // Floating labeled toolbar at the bottom centre. Header, search and
        // filters stay where they were.
        expect(find.byType(TextField), findsOneWidget);
        expect(find.byTooltip('Account & security'), findsOneWidget);
        expect(find.byTooltip(RegExp('Sort accounts')), findsOneWidget);
        final bar = t.getRect(find.byKey(const Key('selection-toolbar')));
        final screen = t.view.physicalSize / t.view.devicePixelRatio;
        expect((bar.center.dx - screen.width / 2).abs() < 1, true);
        expect(bar.bottom <= screen.height - 8, true);
        expect(bar.bottom > screen.height - 40, true);
        expect(bar.width <= screen.width - 32 + 0.5, true);
        expect(bar.top > t.getRect(find.text('Alpha')).bottom, true);
        expect(find.text('Unpin'), findsOneWidget);
        expect(find.text('Tags'), findsOneWidget);
        expect(find.text('Share'), findsOneWidget);
        expect(find.text('Details'), findsOneWidget);
        expect(find.text('2 selected'), findsNothing);
        expect(find.text('1 selected'), findsOneWidget);
        expect(find.byType(FloatingActionButton), findsNothing);
      } else {
        expect(find.byTooltip('Unpin'), findsOneWidget);
        expect(find.text('Tags'), findsNothing);
        expect(find.byType(TextButton), findsNothing);
        final clear = t.getRect(find.byTooltip('Clear selection'));
        final countRect = t.getRect(find.text('1'));
        final pinRect = t.getRect(find.byTooltip('Unpin'));
        final tagsRect = t.getRect(find.byTooltip('Tags'));
        final shareRect = t.getRect(find.byTooltip('Share'));
        final deleteRect = t.getRect(find.byTooltip('Delete'));
        final detailsRect = t.getRect(find.byTooltip('Details'));
        expect((countRect.left - clear.right).abs(), lessThan(1));
        expect(pinRect.left, greaterThan(countRect.right));
        expect(tagsRect.left, closeTo(pinRect.right, 0.5));
        expect(shareRect.left, closeTo(tagsRect.right, 0.5));
        expect(deleteRect.left, closeTo(shareRect.right, 0.5));
        expect(detailsRect.left, closeTo(deleteRect.right, 0.5));
        expect(
          detailsRect.right,
          closeTo(
            t.getRect(find.byKey(const Key('selection-toolbar'))).right,
            0.5,
          ),
        );
      }
      await capture('selected');
      await t.tap(desktop ? find.text('Unpin') : find.byTooltip('Unpin'));
      await t.pumpAndSettle();
      expect(org.preferencesFor('a').pinned, false);
      expect(
        desktop ? find.text('Pin') : find.byTooltip('Pin'),
        findsOneWidget,
      );
      await capture('unpinned');
      await t.tap(find.byTooltip('Clear selection'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('selection-toolbar')), findsNothing);
      expect(t.getTopLeft(find.text('Alpha')), before);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets(
    'desktop floating selection toolbar never covers the last card; Escape and Clear dismiss it',
    (t) async {
      final org = OrganizationStore()
        ..reconcileEntries([for (var i = 0; i < 30; i++) 'e$i']);
      final tr = ManagedFake(
        routes(
          entries: [
            for (var i = 0; i < 30; i++)
              {
                'entry_id': 'e$i',
                'service_name': 'Svc${i.toString().padLeft(2, '0')}',
                'account_name': 'me',
                'capabilities': {'manage': true},
              },
          ],
          codes: [
            for (var i = 0; i < 30; i++)
              {
                'entryId': 'e$i',
                'code': '123456',
                'receivedAt': now - 180000,
                'expiresAt': now + 60000,
              },
          ],
        ),
      );
      await pump(t, tr, organization: org);
      t.view.physicalSize = const Size(701, 700);
      await t.pumpAndSettle();
      await t.longPress(find.text('Svc00'));
      await t.pumpAndSettle();
      final bar = find.byKey(const Key('selection-toolbar'));
      expect(bar, findsOneWidget);
      expect(find.text('Unpin'), findsNothing);
      expect(find.text('Pin'), findsOneWidget);
      await t.drag(
        find
            .byWidgetPredicate(
              (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
            )
            .first,
        const Offset(0, -20000),
      );
      await t.pumpAndSettle();
      expect(t.getRect(find.text('Svc29')).bottom <= t.getRect(bar).top, true);
      expect(t.takeException(), isNull);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(bar, findsNothing);
      await t.longPress(find.text('Svc29'));
      await t.pumpAndSettle();
      expect(bar, findsOneWidget);
      await t.tap(find.byTooltip('Clear selection'));
      await t.pumpAndSettle();
      expect(bar, findsNothing);
    },
  );

  testWidgets(
    'actual mobile hold selects, toolbar tags creates inline, timer remains bottom',
    (t) async {
      final org = OrganizationStore()..reconcileEntries(['a']);
      final tr = ManagedFake(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Alpha',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'a',
              'code': '123456',
              'receivedAt': now - 180000,
              'expiresAt': now + 60000,
            },
          ],
        ),
      );
      await pump(t, tr, organization: org, showTags: true);
      expect(find.byType(PopupMenuButton<String>), findsNothing);
      expect(find.byTooltip('Copy code'), findsNothing);
      final beforeSelection = t.getTopLeft(find.text('Alpha'));
      await t.longPress(find.text('Alpha'));
      await t.pumpAndSettle();
      expect(t.getTopLeft(find.text('Alpha')), beforeSelection);
      expect(find.bySemanticsLabel(RegExp('1 selected')), findsOneWidget);
      expect(find.byType(Checkbox), findsNothing);
      expect(
        t.widget<IconButton>(find.byKey(const Key('edit-a'))).onPressed,
        isNotNull,
      );
      expect(
        t
            .widget<IconButton>(find.byKey(const Key('selection-share')))
            .onPressed,
        isNull,
      );
      expect(find.byIcon(Icons.share_outlined), findsNothing);
      expect(find.byIcon(Icons.people_outline), findsOneWidget);
      expect(find.byTooltip('Pin'), findsOneWidget);
      await t.tap(find.byTooltip('Pin'));
      await t.pumpAndSettle();
      expect(find.byTooltip('Unpin'), findsOneWidget);
      expect(find.byKey(const Key('unpin-icon')), findsOneWidget);
      expect(t.getTopLeft(find.text('Alpha')), beforeSelection);
      await t.tap(find.byTooltip('Unpin'));
      await t.pumpAndSettle();
      expect(find.byTooltip('Pin'), findsOneWidget);
      await t.tap(find.byTooltip('Tags'));
      await t.pumpAndSettle();
      await t.enterText(find.widgetWithText(TextField, 'New tag'), 'Work');
      await t.pump();
      await t.tap(find.byTooltip('Create tag'));
      await t.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Work'),
        ),
        findsOneWidget,
      );
      expect(
        find.text('Work'),
        findsNWidgets(2),
        reason: 'the tile also updates while the dialog is open',
      );
      expect(org.preferencesFor('a').tagIds, isNotEmpty, reason: 'saved at once');
      expect(find.text('Apply'), findsNothing);
      expect(find.text('Cancel'), findsNothing);
      await t.tap(find.text('Done'));
      await t.pumpAndSettle();
      expect(org.preferencesFor('a').tagIds, isNotEmpty);
      expect(find.byIcon(Icons.sell_outlined), findsNWidgets(2));
      expect(find.text('Manage tags'), findsNothing);
      expect(t.takeException(), isNull);
      if (Platform.environment['SCREENSHOT_DIR'] != null) {
        final boundary = t.renderObject<RenderRepaintBoundary>(
          find.byType(RepaintBoundary).first,
        );
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(
            '${Platform.environment['SCREENSHOT_DIR']}/ui-mobile-selection-tags.png',
          ).writeAsBytes(data!.buffer.asUint8List());
          image.dispose();
        });
      }
      await t.tap(find.byTooltip('Clear selection'));
      await t.pumpAndSettle();
      await t.drag(find.byType(ListView).first, const Offset(0, 100));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('account-sort-button')), findsOneWidget);
      await t.tap(find.byKey(const Key('account-sort-button')));
      await t.pumpAndSettle();
      expect(find.text('Frequently used'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('unified Codes has no tab navigation', (t) async {
    await pump(t, FakeTransport(routes()));
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.text('Sources'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('genuine empty account shows empty state, no demo data', (
    t,
  ) async {
    await pump(t, FakeTransport(routes()));
    expect(find.text('No codes yet'), findsOneWidget);
    expect(find.text('Northstar'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('loaded entry shows its active code', (t) async {
    await pump(
      t,
      FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'e1',
              'service_name': 'Acme',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'e1',
              'code': '123456',
              'receivedAt': now - 1000,
              'expiresAt': now + 60000,
            },
          ],
        ),
      ),
    );
    expect(find.text('Acme'), findsOneWidget);
    expect(find.text('123 456'), findsOneWidget);
  });

  testWidgets('dash placeholder follows the entry digit grouping (#366)', (
    t,
  ) async {
    await pump(
      t,
      FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'e1',
              'service_name': 'Eight Live',
              'digits': 8,
              'capabilities': {'manage': true},
            },
            {
              'entry_id': 'e2',
              'service_name': 'Eight Waiting',
              'digits': 8,
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'e1',
              'code': '12345678',
              'receivedAt': now - 1000,
              'expiresAt': now + 60000,
            },
          ],
        ),
      ),
    );
    // The code groups 4+4; the codeless entry's dashes group the same way.
    final code = find.text('1234 5678');
    final dashes = find.text('---- ----');
    expect(code, findsOneWidget);
    expect(dashes, findsOneWidget);
    // Same monospace font, size and grouping: identical width, so the
    // placeholder holds exactly the space the code will take.
    expect(t.getSize(dashes).width, t.getSize(code).width);
    if (Platform.isLinux) {
      await expectLater(
        find.byType(ProductShell),
        matchesGoldenFile('goldens/placeholder-grouping-mobile.png'),
      );
    }
  });

  testWidgets('name-only tile shows its name vertically centered (#364)', (
    t,
  ) async {
    await pump(
      t,
      FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'e1',
              'service_name': 'Solo Name',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'e1',
              'code': '123456',
              'receivedAt': now - 1000,
              'expiresAt': now + 60000,
            },
          ],
        ),
      ),
    );
    final name = find.text('Solo Name');
    expect(name, findsOneWidget);
    final avatar = find.byType(ServiceAvatar);
    expect(avatar, findsOneWidget);
    // The name's vertical center sits on the avatar's, not at the tile's top.
    expect(
      (t.getCenter(name).dy - t.getCenter(avatar).dy).abs(),
      lessThan(2.0),
    );
  });

  testWidgets('name-only tile golden (#364)', (t) async {
    await pump(
      t,
      FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'e1',
              'service_name': 'Solo Name',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'e1',
              'code': '123456',
              'receivedAt': now - 1000,
              'expiresAt': now + 60000,
            },
          ],
        ),
      ),
    );
    if (Platform.isLinux) {
      await expectLater(
        find.byType(ProductShell),
        matchesGoldenFile('goldens/one-field-tile-mobile.png'),
      );
    }
  });

  // The account-only case (empty name, account set) cannot arrive from the
  // server: the contract rejects empty names and the UI refuses to save one.
  // codeTile still promotes a lone account to the title defensively; the
  // centering half is covered by the name-only test above.

  testWidgets('fresh received codes sit on top, highlighted; old ones do not', (
    t,
  ) async {
    final r = routes(
      entries: [
        for (final (id, n) in [('a', 'Alpha'), ('b', 'Bravo')])
          {
            'entry_id': id,
            'service_name': n,
            'account_name': 'me',
            'capabilities': {'manage': true},
          },
      ],
      codes: [
        {
          'entryId': 'a',
          'code': '111111',
          'receivedAt': now - 600000 + 590000 - 500000,
          'expiresAt': now + 60000,
        },
        {
          'entryId': 'b',
          'code': '222222',
          'receivedAt': now - 3000,
          'expiresAt': now + 60000,
        },
      ],
    );
    r['/v1/manage/sources'] = ok({
      'sources': [
        {'source_id': 's', 'kind': 'gmail', 'label': 'me@example.test'},
      ],
    });
    r['/v1/manage/unassigned'] = ok({
      'records': [
        {
          'sourceId': 's',
          'eventId': 'v',
          'code': '333333',
          'receivedAt': now - 2000,
          'expiresAt': now + 60000,
        },
      ],
    });
    await pump(t, FakeTransport(r));
    expect(find.text('New arrivals'), findsOneWidget);
    expect(
      find.byKey(const Key('fresh-Unassigned code-333333')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('fresh-Bravo-222222')), findsOneWidget);
    // The older code is listed normally, once, below the fresh ones.
    expect(find.byKey(const Key('fresh-Alpha-111111')), findsNothing);
    expect(find.text('111 111'), findsOneWidget);
    expect(find.text('222 222'), findsOneWidget);
    final top = t.getTopLeft(find.text('333 333')).dy;
    expect(top, lessThan(t.getTopLeft(find.text('111 111')).dy));
    expect(
      t.getTopLeft(find.text('222 222')).dy,
      lessThan(t.getTopLeft(find.text('111 111')).dy),
    );
  });

  testWidgets(
    'New arrivals fades at the display boundary without rereading',
    (t) async {
      var time = now;
      final tr = FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Example',
              'account_name': 'demo@example.test',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'a',
              'code': '654321',
              'receivedAt': now - 119500,
              'expiresAt': now + 60000,
            },
          ],
        ),
      );
      await pump(t, tr, clock: () => time);
      final reads = tr.calls;
      expect(find.text('New arrivals'), findsOneWidget);
      time = now + 499;
      await t.pump(const Duration(seconds: 1));
      await t.pump();
      expect(find.byKey(const Key('fresh-Example-654321')), findsOneWidget);
      time = now + 500;
      await t.pump(const Duration(seconds: 1));
      await t.pump();
      expect(find.text('New arrivals'), findsNothing);
      expect(find.byKey(const Key('fresh-Example-654321')), findsNothing);
      expect(find.text('654 321'), findsOneWidget);
      expect(tr.calls, reads);
      final dir = Platform.environment['SCREENSHOT_DIR'];
      if (dir != null) {
        final boundary = t.renderObject<RenderRepaintBoundary>(
          find.byType(RepaintBoundary).first,
        );
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          File('$dir/otp669-codes-after-recency.png').writeAsBytesSync(
            bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
          );
          image.dispose();
        });
      }
    },
  );

  testWidgets('only unassigned codes still show on the Codes tab', (t) async {
    final r = routes();
    r['/v1/manage/sources'] = ok({
      'sources': [
        {'source_id': 's', 'kind': 'gmail', 'label': 'me@example.test'},
      ],
    });
    r['/v1/manage/unassigned'] = ok({
      'records': [
        {
          'sourceId': 's',
          'eventId': 'v',
          'code': '444444',
          'receivedAt': now - 2000,
          'expiresAt': now + 60000,
        },
      ],
    });
    await pump(t, FakeTransport(r));
    expect(find.text('No codes yet'), findsNothing);
    expect(find.text('444 444'), findsOneWidget);
  });

  testWidgets('no highlight without recent received codes', (t) async {
    await pump(
      t,
      FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Alpha',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
          codes: [
            {
              'entryId': 'a',
              'code': '555555',
              'receivedAt': now - 200000,
              'expiresAt': now + 60000,
            },
          ],
        ),
      ),
    );
    expect(find.text('New arrivals'), findsNothing);
    expect(find.text('555 555'), findsOneWidget);
  });

  testWidgets('failed read is not shown as an empty account', (t) async {
    await pump(t, FakeTransport({}));
    expect(find.text('Could not load your codes'), findsOneWidget);
    expect(find.text('No codes yet'), findsNothing);
    expect(find.text('Try again'), findsNothing);
    expect(find.textContaining('retry automatically'), findsWidgets);
  });

  testWidgets('429 offers manual retry without auto-retrying', (t) async {
    final tr = FakeTransport({
      '/v1/manage/session': const SessionResponse(429, '{}'),
    });
    await pump(t, tr);
    expect(find.text('Too many requests'), findsOneWidget);
    final calls = tr.calls;
    await t.pump(const Duration(seconds: 5));
    expect(tr.calls, calls);
  });

  testWidgets(
    '401 clears authority and offers sign-in without empty-account claim',
    (t) async {
      final bridge = FakeTransport({
        '/v1/manage/session': const SessionResponse(401, '{}'),
      });
      await pump(t, bridge);
      expect(bridge.status, 'idle');
      expect(find.text('No codes yet'), findsNothing);
      expect(find.text('Acme'), findsNothing);
      expect(find.text('123 456'), findsNothing);
    },
  );
  testWidgets('background-cleared data never claims the account is empty', (
    t,
  ) async {
    final bridge = FakeTransport(routes());
    final controller = ReadWorkspaceController(
      bridge: bridge,
      clock: () => now,
    );
    addTearDown(controller.dispose);
    await controller.refresh();
    controller.suspend();
    controller.resume();
    await t.pumpWidget(
      MaterialApp(
        home: ProductShell(
          controller: controller,
          clock: () => now,
          onSignedOut: () {},
          onCopyAssigned: (_) async {},
          onCopyPrivate: (_) async {},
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Updating your codes automatically'), findsOneWidget);
    expect(find.text('No codes yet'), findsNothing);
    expect(bridge.calls, 6);
  });

  Map<String, SessionResponse> twoEntries({bool manage = true}) => routes(
    entries: [
      {
        'entry_id': 'a',
        'service_name': 'Alpha',
        'account_name': 'me',
        'capabilities': {'manage': manage},
      },
    ],
  );

  testWidgets(
    'direct account details is full-page and inaccessible IDs return home',
    (t) async {
      final log = <String>[];
      await pump(
        t,
        ManagedFake(twoEntries()),
        navigation: 'accounts/YQ',
        onNavigate: log.add,
      );
      expect(find.byKey(const Key('account-details')), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Added'), findsNothing); // no invented date
      expect(find.text('Type'), findsNothing);
      expect(find.text('Tags'), findsOneWidget);
      await t.tap(find.byTooltip('Back to codes'));
      expect(log.last, 'codes');
      await pump(
        t,
        ManagedFake(twoEntries()),
        navigation: 'accounts/bWlzc2luZw',
        onNavigate: log.add,
      );
      expect(log.last, 'codes');
      expect(find.byKey(const Key('account-details')), findsNothing);
    },
  );

  testWidgets('entries: no edit controls without the capability or ownership', (
    t,
  ) async {
    await pump(t, FakeTransport(twoEntries()));
    expect(find.byKey(const Key('edit-a')), findsNothing);
    await pump(t, ManagedFake(twoEntries(manage: false)));
    expect(find.byKey(const Key('edit-a')), findsNothing);
    await pump(t, ManagedFake(twoEntries()), entryEditEnabled: false);
    expect(find.byKey(const Key('edit-a')), findsNothing);
  });

  testWidgets(
    'entries: a long label ellipsizes and keeps a gap before the status',
    (t) async {
      final r = routes(
        entries: [
          {
            'entry_id': 'a',
            'service_name':
                'A very long service name that cannot possibly fit on one line',
            'account_name': 'someone.with.a.long.address@example.test',
            'capabilities': {'manage': true},
          },
        ],
      );
      await pump(t, ManagedFake(r));
      final status = t.getTopLeft(find.text('--- ---'));
      final title = find.textContaining('A very long service');
      expect(t.getTopRight(title).dx + 8, lessThanOrEqualTo(status.dx));
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('entries: rename and account change, then list reloads', (
    t,
  ) async {
    final tr = ManagedFake(twoEntries());
    await pump(t, tr);
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('edit-a')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('entry-save')), findsNothing);
    await t.tap(find.byKey(const Key('entry-edit')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('entry-name')), 'Alpha Two');
    await t.enterText(find.byKey(const Key('entry-account')), '');
    await t.pump();
    await t.tap(find.byKey(const Key('entry-save')));
    await t.pumpAndSettle();
    expect(tr.calls2, ['rename a Alpha Two', 'account a null']);
    expect(find.byKey(const Key('account-details')), findsNothing);
    // Shown at once: the test clock never reopens the read gate, so no reload
    // could have supplied it.
    expect(find.text('Alpha Two'), findsOneWidget);
    expect(find.text('Alpha'), findsNothing);
    expect(find.text('me'), findsNothing);
    expect(tr.calls, 6);
  });

  for (final width in [320.0, 701.0, 1100.0]) {
    testWidgets(
      'selection delete confirms scoped owner and receiver actions $width',
      (t) async {
        final tr = RemovalFake(
          routes(
            entries: [
              {
                'entry_id': 'a',
                'service_name': 'Alpha',
                'capabilities': {'manage': true},
              },
              {
                'entry_id': 'b',
                'service_name': 'Beta',
                'capabilities': {'manage': false},
              },
            ],
          ),
        );
        await pump(t, tr);
        t.view.physicalSize = Size(width, 800);
        await t.pumpAndSettle();
        await t.longPress(find.text('Alpha'));
        await t.pumpAndSettle();
        await t.longPress(find.text('Beta'));
        await t.pumpAndSettle();
        if (Platform.environment['SCREENSHOT_DIR'] != null) {
          final boundary = t.renderObject<RenderRepaintBoundary>(
            find.byType(RepaintBoundary).first,
          );
          await t.runAsync(() async {
            final image = await boundary.toImage();
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            await File(
              '${Platform.environment['SCREENSHOT_DIR']}/delete-$width-toolbar.png',
            ).writeAsBytes(data!.buffer.asUint8List());
            image.dispose();
          });
        }
        await t.tap(find.byKey(const Key('selection-delete')));
        await t.pumpAndSettle();
        if (Platform.environment['SCREENSHOT_DIR'] != null) {
          final boundary = t.renderObject<RenderRepaintBoundary>(
            find.byType(RepaintBoundary).last,
          );
          await t.runAsync(() async {
            final image = await boundary.toImage();
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            await File(
              '${Platform.environment['SCREENSHOT_DIR']}/delete-$width-confirm.png',
            ).writeAsBytes(data!.buffer.asUint8List());
            image.dispose();
          });
        }
        expect(
          find.textContaining('Source connections will stay connected.'),
          findsOneWidget,
        );
        expect(
          find.textContaining('and other recipients keep'),
          findsOneWidget,
        );
        expect(tr.calls2, isEmpty);
        await t.tap(find.text('Cancel'));
        await t.pumpAndSettle();
        expect(tr.calls2, isEmpty);
        await t.tap(find.byKey(const Key('selection-delete')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('selection-delete-confirm')));
        await t.pumpAndSettle();
        expect(tr.calls2, ['delete a', 'remove b']);
        expect(find.text('Alpha'), findsNothing);
        expect(find.text('Beta'), findsNothing);
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'bulk confirmation cannot delete through a replacement controller',
    (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      RemovalFake bridge() => RemovalFake(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Alpha',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
        ),
      );
      final original = bridge(), replacement = bridge();
      final first = ReadWorkspaceController(bridge: original, clock: () => now);
      final second = ReadWorkspaceController(
        bridge: replacement,
        clock: () => now,
      );
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      await first.refresh();
      await second.refresh();
      Future<void> mount(ReadWorkspaceController controller) async {
        await t.pumpWidget(
          MaterialApp(
            home: ProductShell(
              controller: controller,
              onSignedOut: () {},
              onCopyAssigned: (_) async {},
              onCopyPrivate: (_) async {},
              clock: () => now,
            ),
          ),
        );
        await t.pumpAndSettle();
      }

      Future<void> review() async {
        await t.longPress(find.text('Alpha'));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('selection-delete')));
        await t.pumpAndSettle();
        expect(find.text('Delete selected accounts?'), findsOneWidget);
      }

      Future<void> confirm() async {
        await t.tap(find.byKey(const Key('selection-delete-confirm')));
        await t.pumpAndSettle();
      }

      await mount(first);
      await review();
      await mount(second);
      await confirm();
      expect(original.calls2, isEmpty);
      expect(replacement.calls2, isEmpty);
      await review();
      await confirm();
      expect(original.calls2, isEmpty);
      expect(replacement.calls2, ['delete a']);
    },
  );

  testWidgets(
    'bulk removal reviews the shown labels and refuses a later rename',
    (t) async {
      final tr = RemovalFake(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Alpha',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
        ),
      );
      final controller = ReadWorkspaceController(bridge: tr, clock: () => now);
      addTearDown(controller.dispose);
      await controller.refresh();
      await t.pumpWidget(
        MaterialApp(
          home: ProductShell(
            controller: controller,
            onSignedOut: () {},
            onCopyAssigned: (_) async {},
            onCopyPrivate: (_) async {},
            clock: () => now,
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.longPress(find.text('Alpha'));
      await t.pumpAndSettle();
      final open = find.byKey(const Key('selection-delete'));
      final confirm = find.byKey(const Key('selection-delete-confirm'));
      await t.tap(open);
      await t.pumpAndSettle();
      expect(
        find.textContaining('Alpha (me): delete owned account'),
        findsOneWidget,
      );

      controller.applyEntryEdit('a', service: 'Renamed');
      await t.pumpAndSettle();
      expect(
        find.textContaining('Alpha (me): delete owned account'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Renamed (me): delete owned account'),
        findsNothing,
      );
      await t.tap(confirm);
      await t.pumpAndSettle();
      expect(tr.calls2, isEmpty);
      expect(
        find.text(
          'The selected accounts changed. Review the selection before trying again.',
        ),
        findsOneWidget,
      );

      ScaffoldMessenger.of(t.element(find.byType(ProductShell)))
          .removeCurrentSnackBar();
      await t.pumpAndSettle();
      await t.tap(open);
      await t.pumpAndSettle();
      expect(
        find.textContaining('Renamed (me): delete owned account'),
        findsOneWidget,
      );
      await t.tap(confirm);
      await t.pumpAndSettle();
      expect(tr.calls2, ['delete a']);
    },
  );

  testWidgets('partial selection failure hides only confirmed removals', (
    t,
  ) async {
    final tr = RemovalFake(
      routes(
        entries: [
          {
            'entry_id': 'a',
            'service_name': 'Alpha',
            'capabilities': {'manage': true},
          },
          {
            'entry_id': 'b',
            'service_name': 'Beta',
            'capabilities': {'manage': false},
          },
        ],
      ),
    )..failAfter = 1;
    await pump(t, tr);
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.longPress(find.text('Beta'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('selection-delete')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('selection-delete-confirm')));
    await t.pumpAndSettle();
    expect(tr.calls2, ['delete a', 'remove b']);
    expect(find.text('Alpha'), findsNothing);
    expect(find.text('Beta'), findsOneWidget);
    expect(find.textContaining('1 confirmed.'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  Future<void> openDelete(
    WidgetTester t,
    OrganizationStore org,
    Future<TagSaveResult> Function() save,
  ) async {
    final tr = ManagedFake(
      routes(
        entries: [
          {
            'entry_id': 'a',
            'service_name': 'Alpha',
            'capabilities': {'manage': true},
          },
        ],
      ),
    );
    await pump(t, tr, organization: org, saveQuietly: save);
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Tags'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Delete Work'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(FilledButton, 'Delete'));
    await t.pumpAndSettle();
  }

  testWidgets('a refused tag delete rolls back and says so inside the dialog', (
    t,
  ) async {
    final org = OrganizationStore()..reconcileEntries(['a']);
    org.createTag('work', 'Work');
    org.setTags('a', ['work']);
    var saves = 0;
    final restored = org.document();
    await openDelete(t, org, () async {
      saves++;
      org.restore(
        {'revision': org.revision, ...restored, 'ranking': <Object>[]},
        ['a'],
      );
      return const TagSaveResult(
        TagSaveState.refreshedConflict,
        "The server didn't accept the change",
      );
    });
    expect(saves, 2, reason: 'retried once on the reloaded tags');
    expect(find.byKey(const Key('tags-failure')), findsOneWidget);
    expect(find.textContaining("Couldn't delete the tag Work"), findsOneWidget);
    // The server detail sits behind the error card's Details expansion.
    await t.tap(find.text('Details'));
    await t.pumpAndSettle();
    expect(
      find.textContaining("The server didn't accept the change"),
      findsOneWidget,
    );
    expect(find.text('Work'), findsWidgets, reason: 'tag is back, not hidden');
    expect(org.tags.map((x) => x.label), ['Work']);
    expect(
      find.textContaining("Couldn't save your pins and tags"),
      findsNothing,
    );
  });

  testWidgets('an offline tag delete rolls back locally and the card closes', (
    t,
  ) async {
    final org = OrganizationStore()..reconcileEntries(['a']);
    org.createTag('work', 'Work');
    org.setTags('a', ['work']);
    // The save fails and the post-failure reload cannot reach the server
    // either, so the store still holds the failed change: the dialog itself
    // must restore the pre-change snapshot.
    await openDelete(
      t,
      org,
      () async => const TagSaveResult(
        TagSaveState.unconfirmed,
        'No confirmation from the server',
      ),
    );
    expect(find.byKey(const Key('tags-failure')), findsOneWidget);
    expect(
      find.textContaining("Couldn't confirm the tag change"),
      findsOneWidget,
    );
    expect(org.tags.map((x) => x.label), ['Work'], reason: 'rolled back');
    expect(org.preferencesFor('a').tagIds, {'work'});
    expect(find.text('Work'), findsWidgets, reason: 'tag is back, not hidden');
    // The error card closes from its X (#405).
    await t.tap(find.byTooltip('Dismiss'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('tags-failure')), findsNothing);
  });

  testWidgets('a failed pin save reverts the pin toggle', (t) async {
    final org = OrganizationStore()..reconcileEntries(['a']);
    final tr = ManagedFake(
      routes(
        entries: [
          {
            'entry_id': 'a',
            'service_name': 'Alpha',
            'capabilities': {'manage': true},
          },
        ],
      ),
    );
    var saves = 0;
    await pump(t, tr, organization: org, save: () async {
      saves++;
      return false;
    });
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Pin'));
    await t.pumpAndSettle();
    expect(saves, 1);
    expect(org.preferencesFor('a').pinned, false, reason: 'rolled back');
    expect(find.byTooltip('Pin'), findsOneWidget);
  });

  testWidgets('a failed pin save does not undo reloaded org changes', (t) async {
    final org = OrganizationStore()..reconcileEntries(['a']);
    final tr = ManagedFake(routes(entries: [
      {'entry_id': 'a', 'service_name': 'Alpha', 'capabilities': {'manage': true}},
    ]));
    await pump(t, tr, organization: org, save: () async {
      expect(org.preferencesFor('a').pinned, isTrue);
      org.restore({
        'revision': 2,
        'tags': [{'id': 'other', 'label': 'Other device'}],
        'entries': [{'entryId': 'a', 'pinned': false, 'tagIds': ['other']}],
        'ranking': [],
      }, ['a']);
      return false;
    });
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Pin'));
    await t.pumpAndSettle();
    expect(org.preferencesFor('a').pinned, isFalse);
    expect(org.tags.map((tag) => tag.label), ['Other device']);
    expect(org.preferencesFor('a').tagIds, {'other'});
    expect(org.revision, 2);
  });

  testWidgets('a refused tag delete preserves concurrent organization edits', (
    t,
  ) async {
    final org = OrganizationStore()..reconcileEntries(['a']);
    org.createTag('work', 'Work');
    org.setTags('a', ['work']);
    var saves = 0;
    await openDelete(t, org, () async {
      saves++;
      org.restore(
        {
          'revision': 1,
          'tags': [
            {'id': 'work', 'label': 'Work'},
            {'id': 'other', 'label': 'Other device'},
          ],
          'entries': [
            {
              'entryId': 'a',
              'pinned': true,
              'tagIds': ['work', 'other'],
            },
          ],
          'ranking': [],
        },
        ['a'],
      );
      return const TagSaveResult(
        TagSaveState.refreshedConflict,
        'The server did not accept the change',
      );
    });
    expect(saves, 2);
    expect(find.byKey(const Key('tags-failure')), findsOneWidget);
    expect(org.tags.map((tag) => tag.label), ['Work', 'Other device']);
    expect(org.preferencesFor('a').pinned, isTrue);
    expect(org.preferencesFor('a').tagIds, {'work', 'other'});
  });

  testWidgets('a confirmed pin save keeps the toggle', (t) async {
    final org = OrganizationStore()..reconcileEntries(['a']);
    final tr = ManagedFake(
      routes(
        entries: [
          {
            'entry_id': 'a',
            'service_name': 'Alpha',
            'capabilities': {'manage': true},
          },
        ],
      ),
    );
    var saves = 0;
    await pump(t, tr, organization: org, save: () async {
      saves++;
      return true;
    });
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Pin'));
    await t.pumpAndSettle();
    expect(saves, 1);
    expect(org.preferencesFor('a').pinned, true);
  });

  testWidgets('an offline tag create rolls back locally and says so', (
    t,
  ) async {
    final org = OrganizationStore()..reconcileEntries(['a']);
    final tr = ManagedFake(
      routes(
        entries: [
          {
            'entry_id': 'a',
            'service_name': 'Alpha',
            'capabilities': {'manage': true},
          },
        ],
      ),
    );
    await pump(
      t,
      tr,
      organization: org,
      saveQuietly: () async => const TagSaveResult(
        TagSaveState.unconfirmed,
        'No confirmation from the server',
      ),
    );
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Tags'));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('new-tag-0')), 'Work');
    await t.pump();
    await t.tap(find.byTooltip('Create tag'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('tags-failure')), findsOneWidget);
    expect(
      find.textContaining("Couldn't confirm the tag change"),
      findsOneWidget,
    );
    expect(
      t.widget<IconButton>(find.byWidgetPredicate((w) => w is IconButton && w.tooltip == 'Create tag')).onPressed,
      isNull,
    );
    expect(org.tags, isEmpty, reason: 'rolled back');
    // No tag row was added; the typed name stays in the input for a retry.
    expect(find.widgetWithText(CheckboxListTile, 'Work'), findsNothing);
  });

  testWidgets('a stale copy is retried once and the delete then succeeds', (
    t,
  ) async {
    final org = OrganizationStore()..reconcileEntries(['a']);
    org.createTag('work', 'Work');
    org.setTags('a', ['work']);
    var saves = 0;
    final restored = org.document();
    await openDelete(t, org, () async {
      saves++;
      if (saves == 1) {
        org.restore(
          {'revision': org.revision + 1, ...restored, 'ranking': <Object>[]},
          ['a'],
        );
        return const TagSaveResult(
          TagSaveState.refreshedConflict,
          "The server didn't accept the change",
        );
      }
      return const TagSaveResult(TagSaveState.saved);
    });
    expect(saves, 2);
    expect(find.byKey(const Key('tags-failure')), findsNothing);
    expect(org.tags, isEmpty);
  });

  for (final closeWith in ['Done']) {
    testWidgets('a confirmed tag delete is saved at once, then $closeWith', (
      t,
    ) async {
      final org = OrganizationStore()..reconcileEntries(['a']);
      org.createTag('work', 'Work');
      org.setTags('a', ['work']);
      final tr = ManagedFake(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Alpha',
              'capabilities': {'manage': true},
            },
          ],
        ),
      );
      await pump(t, tr, organization: org);
      await t.longPress(find.text('Alpha'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Tags'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Delete Work'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, 'Delete'));
      await t.pumpAndSettle();
      expect(find.text('Work'), findsNothing);
      expect(org.tags, isEmpty, reason: 'deleted before the dialog closes');
      await t.tap(find.text(closeWith));
      await t.pumpAndSettle();
      expect(org.tags, isEmpty);
      expect(org.preferencesFor('a').tagIds, isEmpty);
    });
  }

  for (final scenario in ['single', 'same', 'mixed']) {
    testWidgets('mixed tag info only for actual mixed selection: $scenario', (
      t,
    ) async {
      final org = OrganizationStore()..reconcileEntries(['a', 'b']);
      org.createTag('work', 'Work');
      org.setTags('a', ['work']);
      if (scenario == 'same') org.setTags('b', ['work']);
      final tr = ManagedFake(
        routes(
          entries: [
            {
              'entry_id': 'a',
              'service_name': 'Alpha',
              'capabilities': {'manage': true},
            },
            {
              'entry_id': 'b',
              'service_name': 'Beta',
              'capabilities': {'manage': true},
            },
          ],
        ),
      );
      await pump(t, tr, organization: org);
      await t.longPress(find.text('Alpha'));
      await t.pumpAndSettle();
      if (scenario != 'single') {
        await t.longPress(find.text('Beta'));
        await t.pumpAndSettle();
      }
      await t.tap(find.byTooltip('Tags'));
      await t.pumpAndSettle();
      expect(
        find.text(
          scenario == 'single'
              ? 'Manage tags for Alpha'
              : 'Manage tags for 2 accounts',
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('mixed-tags-info')),
        scenario == 'mixed' ? findsOneWidget : findsNothing,
      );
      if (Platform.environment['SCREENSHOT_DIR'] != null) {
        await t.runAsync(() async {
          final view = t.binding.renderViews.first;
          final image = await (view.debugLayer! as OffsetLayer).toImage(
            Offset.zero & view.size,
          );
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(
            '${Platform.environment['SCREENSHOT_DIR']}/tags-$scenario-info.png',
          ).writeAsBytes(data!.buffer.asUint8List());
          image.dispose();
        });
      }
      if (scenario == 'mixed') {
        expect(
          find.descendant(
            of: find.byKey(const Key('mixed-tags-info')),
            matching: find.byIcon(Icons.info_outline),
          ),
          findsOneWidget,
        );
        await t.tap(find.text('Work'));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('mixed-tags-info')), findsNothing);
      }
      await t.tap(find.text('Done'));
      await t.pumpAndSettle();
      expect(org.preferencesFor('a').tagIds, contains('work'));
      // Ticking the mixed tag saved at once for both accounts.
      expect(
        org.preferencesFor('b').tagIds.contains('work'),
        scenario == 'same' || scenario == 'mixed',
      );
      expect(t.takeException(), isNull);
    });
  }

  testWidgets(
    'entries: a confirmed rename shows at once on Codes and in search',
    (t) async {
      final r = twoEntries();
      final tr = ManagedFake(r);
      await pump(t, tr);
      await t.longPress(find.text('Alpha'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('edit-a')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('entry-edit')));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const Key('entry-name')), 'Gamma');
      await t.pump();
      await t.tap(find.byKey(const Key('entry-save')));
      await t.pumpAndSettle();
      expect(find.text('Gamma'), findsOneWidget);
      // Unified page stays on Codes after the edit. No tab navigation.
      await t.pumpAndSettle();
      expect(find.text('Gamma'), findsOneWidget);
      expect(find.text('Alpha'), findsNothing);
      await t.tap(find.byTooltip('Clear selection'));
      await t.pumpAndSettle();
      final field = find.descendant(
        of: find.byKey(const Key('product-top-bar')),
        matching: find.byType(TextField),
      );
      await t.enterText(field, 'gamma');
      await t.pumpAndSettle();
      expect(find.text('Gamma'), findsOneWidget);
      await t.enterText(field, 'alpha');
      await t.pumpAndSettle();
      expect(find.text('Gamma'), findsNothing);
    },
  );

  testWidgets(
    'entries: only the confirmed half shows when the second call fails',
    (t) async {
      final tr = ManagedFake(twoEntries());
      await pump(t, tr);
      await t.longPress(find.text('Alpha'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('edit-a')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('entry-edit')));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const Key('entry-name')), 'Delta');
      await t.enterText(find.byKey(const Key('entry-account')), 'you');
      await t.pump();
      tr.failAfter = 1;
      await t.tap(find.byKey(const Key('entry-save')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('entry-error')), findsOneWidget);
      expect(tr.calls2, ['rename a Delta', 'account a you']);
      await t.tap(find.byKey(const Key('entry-cancel')));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Back to codes'));
      await t.pumpAndSettle();
      expect(find.text('Delta'), findsOneWidget);
      expect(find.text('me'), findsOneWidget);
      expect(find.text('you'), findsNothing);
    },
  );

  test('a read that started before a confirmed edit cannot bring the old label back', () async {
    var clock = now;
    final gate = Completer<void>();
    var stale = false;
    final tr = FakeTransport(twoEntries())
      ..handler = (path) async {
        if (stale && path.endsWith('entries')) await gate.future;
        return twoEntries()[path] ?? const SessionResponse(500, '{}');
      };
    final c = ReadWorkspaceController(bridge: tr, clock: () => clock);
    await c.refresh();
    expect(c.store.entries.single.service, 'Alpha');
    clock += 20000;
    stale = true;
    final inFlight = c.refresh();
    await Future<void>.delayed(Duration.zero);
    c.applyEntryEdit('a', service: 'Omega');
    expect(c.store.entries.single.service, 'Omega');
    gate.complete();
    await inFlight;
    expect(c.store.entries.single.service, 'Omega');
    // A later read that began after the edit now carries the server value.
    clock += 20000;
    stale = false;
    await c.refresh();
    expect(c.store.entries.single.service, 'Alpha');
    c.dispose();
  });

  test(
    'a confirmed edit for an entry the list does not have changes nothing',
    () async {
      final tr = FakeTransport(twoEntries());
      final c = ReadWorkspaceController(bridge: tr, clock: () => now);
      await c.refresh();
      final rev = c.publishedRevision;
      c.applyEntryEdit('nope', service: 'X');
      expect(c.store.entries.single.service, 'Alpha');
      expect(c.publishedRevision, greaterThanOrEqualTo(rev));
      c.dispose();
    },
  );

  testWidgets('entries: empty name cannot be saved', (t) async {
    await pump(t, ManagedFake(twoEntries()));
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('edit-a')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('entry-edit')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('entry-name')), '  ');
    await t.pump();
    expect(
      t.widget<FilledButton>(find.byKey(const Key('entry-save'))).onPressed,
      isNull,
    );
  });

  testWidgets('entries: delete asks first, Cancel deletes nothing', (t) async {
    final tr = ManagedFake(twoEntries());
    await pump(t, tr);
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('edit-a')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('entry-edit')));
    await t.pumpAndSettle();
    await t.ensureVisible(find.byKey(const Key('entry-delete')));
    await t.tap(find.byKey(const Key('entry-delete')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('entry-delete-confirm')), findsOneWidget);
    await t.tap(find.text('Cancel').last);
    await t.pumpAndSettle();
    expect(tr.calls2, isEmpty);
    await t.ensureVisible(find.byKey(const Key('entry-delete')));
    await t.tap(find.byKey(const Key('entry-delete')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('entry-delete-yes')));
    await t.pumpAndSettle();
    expect(tr.calls2, ['delete a']);
    expect(find.byKey(const Key('account-details')), findsNothing);
  });

  testWidgets('entries: failed change stays open, says unconfirmed, no retry', (
    t,
  ) async {
    final tr = ManagedFake(twoEntries())..failWith = StateError('x');
    await pump(t, tr);
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('edit-a')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('entry-edit')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('entry-name')), 'Beta');
    await t.pump();
    await t.tap(find.byKey(const Key('entry-save')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('entry-error')), findsOneWidget);
    expect(find.byKey(const Key('account-details')), findsOneWidget);
    expect(tr.calls2, ['rename a Beta']);
  });

  Map<String, SessionResponse> withPrivateCode() {
    final r = twoEntries();
    r['/v1/manage/sources'] = ok({
      'sources': [
        {'source_id': 's', 'kind': 'gmail', 'label': 'me@example.test'},
      ],
    });
    r['/v1/manage/unassigned'] = ok({
      'records': [
        {
          'sourceId': 's',
          'eventId': 'v',
          'code': '666666',
          'receivedAt': now - 2000,
          'expiresAt': now + 60000,
        },
      ],
    });
    return r;
  }

  testWidgets('assign: hidden unless enabled and the bridge supports it', (
    t,
  ) async {
    await pump(t, AssignFake(withPrivateCode()));
    expect(find.byKey(const Key('assign-v')), findsNothing);
    await pump(t, FakeTransport(withPrivateCode()), assignmentEnabled: true);
    expect(find.byKey(const Key('assign-v')), findsNothing);
    expect(find.text('666 666'), findsOneWidget);
  });

  testWidgets('assign: picks an owned entry, then only asks to prepare it', (
    t,
  ) async {
    final tr = AssignFake(withPrivateCode());
    await pump(t, tr, assignmentEnabled: true);
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    await t.tap(find.byKey(const Key('assign-v')));
    await t.pumpAndSettle();
    expect(copied, isNull);
    expect(find.text('Copied'), findsNothing);
    expect(find.byKey(const Key('assign-picker')), findsOneWidget);
    await t.tap(find.byKey(const Key('assign-picker-cancel')));
    await t.pumpAndSettle();
    expect(tr.prepared, isEmpty);
    await t.tap(find.byKey(const Key('assign-v')));
    await t.pumpAndSettle();
    // Choosing a target assigns nothing by itself.
    expect(tr.prepared, isEmpty);
    await t.tap(find.byKey(const Key('assign-to-a')));
    await t.pumpAndSettle();
    expect(tr.prepared, hasLength(1));
    final sent = jsonDecode(tr.prepared.single) as Map;
    expect(sent, {'sourceId': 's', 'eventId': 'v', 'entryId': 'a'});
  });

  testWidgets('search lives in the top bar; no in-page title', (t) async {
    final semantics = t.ensureSemantics();
    await pump(
      t,
      FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'e1',
              'service_name': 'Acme',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
            {
              'entry_id': 'e2',
              'service_name': 'Zed',
              'account_name': 'me',
              'capabilities': {'manage': true},
            },
          ],
        ),
      ),
    );
    final bar = find.byKey(const Key('product-top-bar'));
    final field = find.descendant(of: bar, matching: find.byType(TextField));
    expect(field, findsOneWidget);
    expect(find.text('Your codes'), findsNothing);
    // Mobile: icon, search, account only.
    expect(
      find.descendant(of: bar, matching: find.text('OTPanda')),
      findsNothing,
    );
    expect(find.text('Search accounts'), findsOneWidget);
    expect(find.text('Search services or accounts'), findsNothing);
    expect(
      find.bySemanticsLabel(RegExp('Search services or accounts')),
      findsOneWidget,
    );
    await t.enterText(field, 'acme');
    await t.pumpAndSettle();
    expect(find.text('Acme'), findsOneWidget);
    expect(find.text('Zed'), findsNothing);
    await t.tap(find.byKey(const Key('search-clear')));
    await t.pumpAndSettle();
    expect(find.text('Zed'), findsOneWidget);
    expect(t.widget<TextField>(field).controller!.text, '');
    // Unified page retains the search until the explicit clear action.
    await t.enterText(field, 'zed');
    await t.pumpAndSettle();
    expect(find.text('Zed'), findsOneWidget);
    expect(find.text('Acme'), findsNothing);
    semantics.dispose();
  });

  testWidgets('desktop top bar keeps the wordmark beside the search', (
    t,
  ) async {
    await pump(t, FakeTransport(routes()));
    t.view.physicalSize = const Size(1280, 720);
    await t.pumpAndSettle();
    final bar = find.byKey(const Key('product-top-bar'));
    expect(
      find.descendant(of: bar, matching: find.text('OTPanda')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: bar, matching: find.byType(TextField)),
      findsOneWidget,
    );
  });

  testWidgets('desktop top bar aligns the search with the content below', (
    t,
  ) async {
    await pump(t, FakeTransport(routes()));
    t.view.physicalSize = const Size(1600, 900);
    await t.pumpAndSettle();
    final bar = find.byKey(const Key('product-top-bar'));
    final field = find.descendant(of: bar, matching: find.byType(TextField));
    expect(field, findsOneWidget);
    // The body is a centered 1100-wide grid: a 232-wide nav column, the
    // content column, then a 24-wide right gap. The header mirrors it.
    const gridLeft = (1600 - 1100) / 2;
    const gridRight = gridLeft + 1100;
    // The search fills the content column from its left edge.
    expect(t.getTopLeft(field).dx, gridLeft + 180);
    // The brand aligns with the first nav tile below it.
    final logo = find.descendant(of: bar, matching: find.byType(Image));
    expect(t.getTopLeft(logo).dx, gridLeft + 24);
    // The account button ends at the content column's right edge.
    final account = find.descendant(of: bar, matching: find.byType(IconButton));
    expect(account, findsOneWidget);
    expect(t.getTopRight(account).dx, gridRight - 24);
    // Narrower desktop: the grid stops centering and hugs the left edge.
    t.view.physicalSize = const Size(800, 900);
    await t.pumpAndSettle();
    expect(t.getTopLeft(field).dx, 180);
    expect(t.getTopLeft(logo).dx, 24);
  });

  // The sources are read from the composed header right after the first
  // frame. No further frame is pumped, so the test never depends on when the
  // test HTTP client fails an image request.
  Future<List<String>> headerAvatarUrls(
    WidgetTester t, {
    String? picture,
  }) async {
    final requests = <String>[];
    ProfileAvatar.debugStore = const _NullAvatarStore();
    ProfileAvatar.debugLoader = (url) async {
      requests.add(url);
      return null;
    };
    addTearDown(() {
      ProfileAvatar.debugLoader = null;
      ProfileAvatar.debugStore = null;
    });
    final tr = FakeTransport(routes());
    final controller = ReadWorkspaceController(bridge: tr, clock: () => now);
    addTearDown(controller.dispose);
    await controller.refresh();
    await t.pumpWidget(
      MaterialApp(
        theme: otpandaTheme(),
        home: ProductShell(
          controller: controller,
          profileEmail: 'person@example.com',
          profilePicture: picture,
          onCopyAssigned: (_) async {},
          onCopyPrivate: (_) async {},
          clock: () => now,
          onSignedOut: () {},
        ),
      ),
    );
    final avatar = find.byType(ProfileAvatar);
    expect(avatar, findsOneWidget);
    await t.pumpAndSettle();
    return requests;
  }

  testWidgets('home header avatar falls back to Gravatar like Settings', (
    t,
  ) async {
    expect(await headerAvatarUrls(t), [gravatarUrl('person@example.com')]);
  });

  testWidgets('home header avatar tries the Google picture first', (t) async {
    const g = 'https://lh3.googleusercontent.com/a/example=s96-c';
    expect((await headerAvatarUrls(t, picture: g)).first, g);
  });

  // #432: the selection affordance follows the device's primary input,
  // never the viewport width.
  for (final width in [390.0, 1100.0]) {
    testWidgets(
      'desktop platform at $width shows checkboxes and has no hold-to-select',
      (t) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final tr = RemovalFake(
          routes(
            entries: [
              {
                'entry_id': 'a',
                'service_name': 'Alpha',
                'account_name': 'me',
                'capabilities': {'manage': true},
              },
            ],
          ),
        );
        await pump(t, tr);
        t.view.physicalSize = Size(width, 800);
        await t.pumpAndSettle();
        expect(find.byType(Checkbox), findsWidgets);
        await t.longPress(find.text('Alpha'));
        await t.pumpAndSettle();
        expect(find.bySemanticsLabel(RegExp('1 selected')), findsNothing);
        await t.tap(find.byType(Checkbox).first, warnIfMissed: true);
        await t.pumpAndSettle();
        expect(find.bySemanticsLabel(RegExp('1 selected')), findsOneWidget);
      },
    );
    testWidgets(
      'touch-primary device at $width keeps hold-to-select and no checkboxes',
      (t) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final tr = RemovalFake(
          routes(
            entries: [
              {
                'entry_id': 'a',
                'service_name': 'Alpha',
                'account_name': 'me',
                'capabilities': {'manage': true},
              },
            ],
          ),
        );
        await pump(t, tr);
        t.view.physicalSize = Size(width, 800);
        await t.pumpAndSettle();
        expect(find.byType(Checkbox), findsNothing);
        await t.longPress(find.text('Alpha'));
        await t.pumpAndSettle();
        expect(find.bySemanticsLabel(RegExp('1 selected')), findsOneWidget);
      },
    );
  }
}

class TestCopyHint implements CopyHintStore {
  bool seen = false;
  @override
  Future<bool> copiedBefore() async => seen;
  @override
  Future<void> markCopied() async {
    seen = true;
  }
}


class _DelayedCopyHint extends TestCopyHint {
  final read = Completer<bool>();
  @override
  Future<bool> copiedBefore() => read.future;
}
