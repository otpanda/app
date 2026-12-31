import 'package:otpanda_client/main.dart' show otpandaTheme;

import 'dart:io';

import 'package:otpanda_client/sharing_contract.dart';
import 'package:otpanda_client/sharing_page.dart';
import 'package:otpanda_client/management_contract.dart';

import 'dart:convert';
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/account_details_page.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/native/offline_setup_progress.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/extension_connect.dart';
import 'package:otpanda_client/google_link.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/otp_error.dart';
import 'package:otpanda_client/settings_hub.dart';
import 'package:otpanda_client/read_workspace_controller.dart';

import 'theme_screens_test.dart' show fonts, shot;

class Bridge
    implements
        BrowserSessionBridge,
        SessionViewBridge,
        RealtimeBridge,
        EntryManagementBridge {
  @override
  Future<void> renameEntry(String id, String label) async {}
  @override
  Future<void> updateAccount(String id, String? account) async {}
  void Function(String)? contentHint;
  @override
  void Function() realtimeSubscribe(void Function(String) listener) {
    contentHint = listener;
    return () => contentHint = null;
  }

  @override
  int restoredView = 0;
  @override
  void setView(int view) {
    restoredView = view;
  }

  @override
  String status = 'idle';
  final readPaths = <String>[];
  int reads = 0, prompts = 0, logouts = 0;
  bool denied = false;
  int? clockNow;
  int lifetime = 60000;
  int copyReceipts = 0, organizationWrites = 0, organizationReads = 0;
  Completer<SessionResponse>? pendingReceipt, pendingSession;
  bool conflict = false, organizationDenied = false, organizationThrows = false;
  int attemptedOrganizationWrites = 0;
  bool organizationReloadFailsAfterWrite = false;
  int rejectedPostWriteOrganizationReads = 0;
  Map<String, dynamic> cloud = {
    'revision': 0,
    'tags': [],
    'entries': [],
    'ranking': [],
  };
  List<Map<String, Object>> sources = [], inbox = [];
  List<Map<String, Object>> entries = [], codes = [];
  @override
  Future<void> get ready async {}
  final startedModes = <String>[];
  @override
  Future<void> start(String mode) async {
    startedModes.add(mode);
  }

  @override
  Future<void> passkey() async {
    prompts++;
    status = 'sign-in-required';
  }

  @override
  void clear() {
    status = 'idle';
  }

  @override
  void logout() {
    logouts++;
    status = 'idle';
  }

  @override
  Future<SessionResponse> organize(String method, String body) async {
    if (organizationDenied) return const SessionResponse(401, '{}');
    if (method == 'GET') {
      organizationReads++;
      if (organizationReloadFailsAfterWrite && organizationWrites != 0) {
        rejectedPostWriteOrganizationReads++;
        return const SessionResponse(503, '{}');
      }
    }
    if (method == 'PUT') {
      attemptedOrganizationWrites++;
      if (organizationThrows) throw StateError('lost response after dispatch');
      if (conflict) return const SessionResponse(409, '{}');
      final data = jsonDecode(body) as Map<String, dynamic>;
      organizationWrites++;
      cloud = {
        ...(data['document'] as Map<String, dynamic>),
        'revision': (cloud['revision'] as int) + 1,
        'ranking': cloud['ranking'],
      };
    }
    return SessionResponse(200, jsonEncode(cloud));
  }

  @override
  Future<SessionResponse> copied(String entryId, int createdAt) async {
    copyReceipts++;
    if (pendingReceipt != null) return pendingReceipt!.future;
    return const SessionResponse(200, '{"accepted":true}');
  }

  @override
  Future<SessionResponse> read(String path) async {
    reads++;
    readPaths.add(path);
    if (path == '/v1/manage/session' && pendingSession != null) {
      return pendingSession!.future;
    }
    if (path.endsWith('/sources')) {
      return SessionResponse(200, jsonEncode({'sources': sources}));
    }
    if (path.endsWith('/unassigned')) {
      return SessionResponse(200, jsonEncode({'records': inbox}));
    }
    if (denied) {
      status = 'sign-in-required';
      return const SessionResponse(401, '{}');
    }
    return SessionResponse(
      200,
      jsonEncode(switch (path) {
        '/v1/manage/session' => {
          'ownerId': 'synthetic',
          'expiresAt':
              (clockNow ?? DateTime.now().millisecondsSinceEpoch) + lifetime,
        },
        '/v1/manage/entries' => {'entries': entries},
        '/v1/manage/active-codes' => {'records': codes},
        _ => {'records': []},
      }),
    );
  }
}

class _OrganizationContinuityFixture extends Bridge
    implements SessionContinuityBridge {
  Completer<SessionResponse>? firstOrganization;
  bool allOrganizationReadsUnavailable = false;
  VoidCallback? onOrganizationGet;
  @override
  Future<SessionResponse> organize(String method, String body) {
    if (method == 'GET') {
      onOrganizationGet?.call();
      if (allOrganizationReadsUnavailable) {
        organizationReads++;
        return Future.value(const SessionResponse(503, '{}'));
      }
    }
    if (method == 'GET' &&
        organizationReads == 0 &&
        firstOrganization != null) {
      organizationReads++;
      return firstOrganization!.future;
    }
    return super.organize(method, body);
  }

  @override
  Future<void> maintain() async {}
  int accessExpiry = 999999;
  @override
  int get accessExpiresAt => accessExpiry;
}

class _GatedOrganizationReads extends Bridge {
  final requests = <Completer<SessionResponse>>[];
  @override
  Future<SessionResponse> organize(String method, String body) {
    if (method != 'GET') return super.organize(method, body);
    final next = Completer<SessionResponse>();
    requests.add(next);
    return next.future;
  }
}

class ExtensionBridge extends Bridge implements ExtensionConnectBridge {
  @override
  String extensionIntent = 'chrome';
  int connects = 0, cancels = 0;
  String reason = '';
  Completer<String>? reply;
  @override
  Future<String> connectExtension() async {
    connects++;
    return reply == null ? reason : await reply!.future;
  }

  @override
  void cancelExtension() {
    cancels++;
    extensionIntent = '';
  }
}

Future<void> signOut(WidgetTester t) async {
  await t.tap(find.byTooltip('Account & security'));
  await t.pumpAndSettle();
  await t.scrollUntilVisible(
    find.byKey(const Key('browser-sign-out')),
    300,
    scrollable: find.byType(Scrollable).first,
  );
  await t.ensureVisible(find.byKey(const Key('browser-sign-out')));
  await t.pumpAndSettle();
  await t.tap(find.byKey(const Key('browser-sign-out')));
}

double readingOrder(WidgetTester t, Finder f) {
  final p = t.getTopLeft(f);
  return p.dy * 10000 + p.dx;
}

class InviteHostBridge extends Bridge implements SharingInviteBridge {
  bool automatic = false;
  @override
  bool get inviteAutoAccept {
    final yes = automatic;
    automatic = false;
    return yes;
  }

  @override
  bool openInvite(String token) => false;
  bool pending = true;
  int accepts = 0;
  @override
  bool get invitePending => pending;
  @override
  void dismissInvite() {
    pending = false;
  }

  @override
  Future<SessionResponse> acceptPendingInvite() async {
    pending = false;
    accepts++;
    return const SessionResponse(
      200,
      '{"ok":true,"mode":"all","canDelegate":false}',
    );
  }
}

/// The API answers used, invalid, expired and revoked invites with the same
/// 404; this stub replies with that status at the bridge boundary.
class UsedInviteBridge extends InviteHostBridge {
  UsedInviteBridge(this.replyStatus);
  final int replyStatus;
  @override
  Future<SessionResponse> acceptPendingInvite() async {
    pending = false;
    accepts++;
    return SessionResponse(replyStatus, '{}');
  }
}

class OwnerHostBridge extends Bridge implements SharingManagementBridge {
  final transport = ShellSharingTransport();
  var showSharing = true;
  var shareEpoch = 1;
  @override
  bool get sharingAvailable => showSharing;
  @override
  int get sharingEpoch => shareEpoch;
  @override
  Future<SessionResponse> sharingPost(
    String p,
    Map<String, Object?> b,
    int epoch,
  ) => transport.request(p, 'POST', b);
}

/// Returns the real online Pin receipt, then controls only the readback.
class PinReadbackBridge extends Bridge {
  PinReadbackBridge(this.readback, {this.hasReceipt = true});
  final String readback;
  final bool hasReceipt;
  var readbackAttempts = 0;
  final pendingReadback = Completer<SessionResponse>();

  @override
  Future<SessionResponse> organize(String method, String body) async {
    if (method == 'GET' && organizationWrites != 0) {
      readbackAttempts++;
      if (readback == 'newer pin') return super.organize(method, body);
      if (readback == 'wait') return pendingReadback.future;
      if (readback == 'throw') throw StateError('readback transport failed');
      return SessionResponse(readback == 'denied' ? 401 : 503, '{}');
    }
    final response = await super.organize(method, body);
    if (method != 'PUT' || response.status != 200) return response;
    if (readback == 'newer pin' && organizationWrites == 1) {
      // A newer field winner keeps the opposite pin in the committed
      // projection. The API omits an entry with no pins or tag memberships.
      final row = (cloud['entries'] as List).single as Map;
      cloud['entries'] = [
        if (row['pinned'] == false) {...row, 'pinned': true},
      ];
    }
    return SessionResponse(
      200,
      jsonEncode({'ok': true, if (hasReceipt) 'revision': cloud['revision']}),
    );
  }
}

class _PinReadbackWithGoogleNotice extends PinReadbackBridge
    implements GoogleConnectBridge {
  _PinReadbackWithGoogleNotice() : super('unavailable');

  @override
  bool get googleConnectAvailable => true;

  @override
  Future<String> connectGoogle() async => 'already_linked';

  @override
  String takeGoogleLinkResult() => 'connected';

  @override
  Future<SessionResponse> read(String path) {
    if (path == '/v1/manage/account') {
      return Future.value(
        const SessionResponse(
          200,
          '{"email":"person@example.com","passkeys":1,"google":true,"recoveryDevices":0}',
        ),
      );
    }
    return super.read(path);
  }
}

/// Simulates outcomes at the request boundary, not at the dialog callback.
class TagDialogBridge extends Bridge {
  TagDialogBridge(this.scenario);
  final String scenario;
  final sentRevisions = <int>[];
  var cached = false;
  Completer<void>? holdWrite;
  var failCheck = false;
  var conflictOnDeliberateEdit = false;

  @override
  Future<SessionResponse> organize(String method, String body) async {
    if (method == 'GET' && failCheck) return const SessionResponse(503, '{}');
    if (method == 'GET' && cached) {
      return CachedOrganizationResponse(jsonEncode({...cloud, 'revision': 3}));
    }
    if (method != 'PUT') return super.organize(method, body);
    sentRevisions.add((jsonDecode(body) as Map)['revision'] as int);
    if (attemptedOrganizationWrites == 0 &&
        (scenario == 'new revision' ||
            scenario == 'lost retry reply' ||
            scenario == 'cached revision' ||
            scenario == 'epoch change' ||
            scenario == 'selection change')) {
      attemptedOrganizationWrites++;
      if (scenario == 'cached revision') {
        cached = true;
      } else {
        cloud = {
          ...cloud,
          'revision': 3,
          'tags': [
            ...cloud['tags'] as List,
            {'id': 'other', 'label': 'Other device'},
          ],
        };
      }
      await holdWrite?.future;
      return const SessionResponse(409, '{}');
    }
    if (scenario == 'queued') {
      attemptedOrganizationWrites++;
      return const QueuedTagWriteResponse();
    }
    if (conflictOnDeliberateEdit) {
      attemptedOrganizationWrites++;
      cloud = {...cloud, 'revision': 4};
      return const SessionResponse(409, '{}');
    }
    if (scenario == 'lost retry reply') {
      attemptedOrganizationWrites++;
      throw StateError('outcome of retried write unknown');
    }
    organizationReloadFailsAfterWrite = scenario == 'failed reload';
    final result = await super.organize(method, body);
    await holdWrite?.future;
    if (scenario == 'lost reply' ||
        scenario == 'closed during save' ||
        scenario == 'deliberate conflict') {
      throw StateError('reply lost after commit');
    }
    return result;
  }
}

class _DeferredReadyBrowser extends Bridge {
  final pendingReady = Completer<void>();
  @override
  Future<void> get ready => pendingReady.future;
}

void main() {
  setUpAll(() async {
    for (final f in ['Figtree', 'BricolageGrotesque']) {
      final l = FontLoader(f);
      for (final w in f == 'Figtree' ? [400, 500, 600, 700] : [700, 800]) {
        l.addFont(
          Future.value(
            ByteData.sublistView(
              File('assets/fonts/$f-$w.ttf').readAsBytesSync(),
            ),
          ),
        );
      }
      await l.load();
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
    if (Platform.environment['THEME_SHOTS'] != null) {
      final google = FontLoader('GoogleSans')
        ..addFont(Future.value(ByteData.sublistView(
          File('assets/fonts/GoogleSans.ttf').readAsBytesSync(),
        )));
      await google.load();
    }
  });
  testWidgets('an old organization read cannot clear the replacement scope progress', (t) async {
    t.view.physicalSize = const Size(390, 820);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final b = _GatedOrganizationReads()..status = 'restored'..clockNow = 100000;
    Widget host(int scope, String route) => RepaintBoundary(key: const Key('shot-root'), child: MaterialApp(debugShowCheckedModeBanner: false, theme: otpandaTheme(), home: BrowserAccountPage(
      bridge: b, sharingIdentity: scope, navigation: route,
      clock: () => 100000, accountOnly: true, workspaceEnabled: true,
    )));
    await t.pumpWidget(host(1, 'codes'));
    await t.pumpAndSettle();
    expect(b.requests, hasLength(1));
    await t.pumpWidget(host(1, 'settings'));
    await t.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await t.pumpWidget(host(2, 'settings'));
    await t.pump();
    expect(b.requests, hasLength(2));
    b.requests.first.complete(const SessionResponse(503, '{}'));
    await t.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    final visual = Platform.environment['THEME_SHOTS'];
    if (visual != null) {
      await t.pump(const Duration(milliseconds: 600));
      await shot(t, 'browser-org-scope-progress');
    }
    b.requests.last.complete(const SessionResponse(200, '{"revision":0,"tags":[],"entries":[],"ranking":[]}'));
    await t.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('a retired Codes selection does not carry into another Sharing scope', (t) async {
    final b = OwnerHostBridge()..status = 'restored'..clockNow = 100000;
    String? next;
    Widget host(int scope, String? route) => MaterialApp(theme: otpandaTheme(), home: BrowserAccountPage(
      bridge: b, sharingIdentity: scope, navigation: route,
      onNavigate: (id) => next = id,
      clock: () => 100000, accountOnly: true, workspaceEnabled: true,
    ));
    ProductShell shell() => t.widget<ProductShell>(find.byType(ProductShell));
    await t.pumpWidget(host(1, 'codes'));
    await t.pumpAndSettle();
    final retired = shell().onShareEntries!;
    retired({'e1'});
    expect(next, 'settings/sharing');
    await t.pumpWidget(host(1, next));
    await t.pumpAndSettle();
    expect(t.widget<SharingPage>(find.byType(SharingPage)).initialEntryIds, {'e1'});
    next = null;
    await t.pumpWidget(host(2, 'codes'));
    await t.pumpAndSettle();
    retired({'wrong'});
    expect(next, isNull);
    await t.pumpWidget(host(2, 'settings/sharing'));
    await t.pumpAndSettle();
    expect(t.widget<SharingPage>(find.byType(SharingPage)).initialEntryIds, isNull);
  });

  testWidgets(
    'a confirmed edit during a sibling build updates the row without rebuilding the Codes host',
    (t) async {
      final bridge = Bridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..entries = [
          {
            'entry_id': 'fixture',
            'service_name': 'Old service label',
            'capabilities': {'manage': true},
          },
        ];
      late ReadWorkspaceController workspace;
      final didConfirm = ValueNotifier(false);
      addTearDown(didConfirm.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: Stack(
            children: [
              BrowserAccountPage(
                bridge: bridge,
                workspaceEnabled: true,
                clock: () => 100000,
                onWorkspaceReady: (value) => workspace = value,
              ),
              ValueListenableBuilder<bool>(
                valueListenable: didConfirm,
                builder: (_, confirmed, _) {
                  if (confirmed) {
                    workspace.applyEntryEdit(
                      'fixture',
                      service: 'New service label',
                    );
                  }
                  return const SizedBox.shrink();
                },
              ),
            ],
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Old service label'), findsOneWidget);
      final route = t.widget<ProductShell>(find.byType(ProductShell));
      final reads = bridge.reads;
      didConfirm.value = true;
      await t.pump();
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.text('New service label'), findsOneWidget);
      expect(find.text('Old service label'), findsNothing);
      expect(t.widget<ProductShell>(find.byType(ProductShell)), same(route));
      expect(
        bridge.reads,
        reads,
        reason: 'a presentation update needs no new read',
      );
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('Codes route rebuilds on real clock inputs, not equal ticks', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final bridge = OwnerHostBridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [
        {
          'entry_id': 'a',
          'service_name': 'Alpha',
          'capabilities': {'manage': true},
        },
      ];
    final navigations = <String>[];
    late ReadWorkspaceController workspace;
    await t.pumpWidget(
      RepaintBoundary(
        key: const Key('shot-root'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: otpandaTheme(),
          home: BrowserAccountPage(
            bridge: bridge,
            workspaceEnabled: true,
            clock: () => bridge.clockNow!,
            onNavigate: navigations.add,
            onWorkspaceReady: (value) => workspace = value,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    final shareButton = find.byKey(const Key('selection-share'));
    expect(t.widget<IconButton>(shareButton).onPressed, isNotNull);
    if (Platform.environment['THEME_SHOTS'] != null) {
      await shot(t, 'otp669-route-builder-sharing-on');
    }
    ProductShell codes() => t.widget<ProductShell>(find.byType(ProductShell));
    final first = codes();
    expect(first.sharePanelBuilder, isNotNull);
    var ordinaryTicks = 0;
    workspace.addListener(() {
      if (workspace.clockOnlyNotification) ordinaryTicks++;
    });
    final firstReads = bridge.reads;
    void tick() {
      final count = ordinaryTicks;
      workspace.tick();
      expect(ordinaryTicks, count + 1);
    }

    tick();
    await t.pumpAndSettle();
    expect(codes(), same(first));

    bridge.shareEpoch++;
    tick();
    await t.pumpAndSettle();
    final replacement = codes();
    expect(replacement, isNot(same(first)));
    expect(replacement.sharePanelBuilder, isNotNull);
    first.onShareEntries!({'a'});
    expect(navigations, isEmpty, reason: 'an old route input is not authority');

    bridge.showSharing = false;
    tick();
    await t.pumpAndSettle();
    expect(codes().sharePanelBuilder, isNull);
    expect(t.widget<IconButton>(shareButton).onPressed, isNull);
    expect(find.text('Alpha'), findsOneWidget);
    if (Platform.environment['THEME_SHOTS'] != null) {
      await shot(t, 'otp669-route-builder-sharing-off');
    }
    final shareUnavailable = codes();
    bridge.showSharing = true;
    bridge.shareEpoch++;
    workspace.applyEntryEdit('a', service: 'Renamed Alpha');
    await t.pumpAndSettle();
    expect(codes(), isNot(same(shareUnavailable)));
    expect(t.widget<IconButton>(shareButton).onPressed, isNotNull);
    expect(find.text('Renamed Alpha'), findsOneWidget);
    if (Platform.environment['THEME_SHOTS'] != null) {
      await shot(t, 'otp669-confirmed-label-and-sharing-binding');
    }
    replacement.onShareEntries!({'a'});
    expect(navigations, isEmpty);
    expect(bridge.reads, firstReads);
    expect(bridge.transport.paths, isEmpty);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('both Sharing surfaces follow confirmed owned workspace rows', (
    t,
  ) async {
    t.view.physicalSize = const Size(1200, 820);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final bridge = OwnerHostBridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [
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
        {
          'entry_id': 'other',
          'service_name': 'Shared to me',
          'capabilities': {'manage': false},
        },
      ];
    late ReadWorkspaceController controller;
    final duringBuild = ValueNotifier<VoidCallback?>(null);
    addTearDown(duringBuild.dispose);
    Widget host(String? navigation) => RepaintBoundary(
      key: const Key('shot-root'),
      child: MaterialApp(
        theme: otpandaTheme(),
        debugShowCheckedModeBanner: false,
        home: Stack(
          children: [
            BrowserAccountPage(
              bridge: bridge,
              workspaceEnabled: true,
              clock: () => 100000,
              navigation: navigation,
              onWorkspaceReady: (value) => controller = value,
            ),
            ValueListenableBuilder<VoidCallback?>(
              valueListenable: duringBuild,
              builder: (_, change, _) {
                change?.call();
                return const SizedBox.shrink();
              },
            ),
          ],
        ),
      ),
    );
    List<String> rows() => t
        .widget<SharingPage>(find.byType(SharingPage))
        .entries
        .map((e) => '${e.id}:${e.service}')
        .toList();

    await t.pumpWidget(host(null));
    await t.pumpAndSettle();
    await t.longPress(find.text('Alpha'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('selection-share')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('sharing-panel')), findsOneWidget);
    expect(rows(), ['a:Alpha', 'b:Beta']);
    final reads = bridge.transport.paths.length;
    final route = t.widget<ProductShell>(find.byType(ProductShell));
    controller.applyEntryEdit('b', service: 'Renamed');
    await t.pumpAndSettle();
    expect(rows(), ['a:Alpha', 'b:Renamed']);
    expect(t.widget<ProductShell>(find.byType(ProductShell)), same(route));
    expect(bridge.transport.paths, hasLength(reads));
    await t.tap(find.byKey(const Key('invite-button')));
    await t.pumpAndSettle();
    final dialog = find.byKey(const Key('terms-dialog'));
    expect(dialog, findsOneWidget);
    Finder option(String label) =>
        find.descendant(of: dialog, matching: find.text(label));
    expect(option('Renamed'), findsOneWidget);
    expect(option('Shared to me'), findsNothing);
    if (Platform.environment['THEME_SHOTS'] != null) {
      await shot(t, 'browser-sharing-workspace-projection');
    }
    await t.tap(option('Cancel'));
    await t.pumpAndSettle();

    await t.pumpWidget(host('settings/sharing'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('sharing-panel')), findsNothing);
    expect(rows(), ['a:Alpha', 'b:Renamed']);
    final settingsReads = bridge.transport.paths.length;
    controller.applyEntryEdit('b', service: 'Settings rename');
    await t.pumpAndSettle();
    expect(rows(), ['a:Alpha', 'b:Settings rename']);
    duringBuild.value = () => controller.applyEntryRemoval('a');
    await t.pump();
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(rows(), ['b:Settings rename']);
    expect(bridge.transport.paths, hasLength(settingsReads));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('verified shell mounts owner sharing only with capability', (
    t,
  ) async {
    final narrow = Platform.environment['NARROW_SHARING'] == '1';
    if (narrow) {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
    }
    final b = Bridge()..status = 'restored';
    final transport = ShellSharingTransport();
    final client = SharingClient(transport);
    await t.pumpWidget(
      MaterialApp(
        theme: otpandaTheme(),
        home: BrowserAccountPage(
          bridge: b,
          workspaceEnabled: true,
          accountOnly: true,
          navigation: 'settings/sharing',
          sharingClient: client,
          sharingIdentity: 1,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(transport.paths, contains('/v1/manage/sharing/contacts/list'));
    expect(transport.paths, contains('/v1/manage/machine/profiles/list'));
    if (Platform.environment['GOLDENS'] == '1') {
      await expectLater(
        find.byType(BrowserAccountPage),
        matchesGoldenFile(
          narrow
              ? 'goldens/sharing_shell_owner_mobile.png'
              : 'goldens/sharing_shell_owner.png',
        ),
      );
    }
  });

  testWidgets(
    'host invite consumes once automatically after session identity resolves',
    (t) async {
      final narrow = Platform.environment['NARROW_SHARING'] == '1';
      if (narrow) {
        t.view.physicalSize = const Size(390, 844);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
      }
      final b = InviteHostBridge()..status = 'restored';
      String? route;
      await t.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            accountOnly: true,
            navigation: 'invite',
            onNavigate: (r) => route = r,
          ),
        ),
      );
      await t.pumpAndSettle();
      if (Platform.environment['GOLDENS'] == '1') {
        await expectLater(
          find.byType(BrowserAccountPage),
          matchesGoldenFile(
            narrow
                ? 'goldens/sharing_host_accept_mobile.png'
                : 'goldens/sharing_host_accept.png',
          ),
        );
      }
      expect(b.accepts, 1);
      expect(b.pending, false);
      expect(find.byKey(const Key('accept-success')), findsOneWidget);
      await t.tap(find.byKey(const Key('accept-done')));
      await t.pumpAndSettle();
      expect(route, 'codes');
    },
  );

  testWidgets(
    'signup invite waits for restored owner metadata and keeps acceptance success',
    (t) async {
      final b = InviteHostBridge()
        ..status = 'restored'
        ..automatic = true
        ..pendingSession = Completer<SessionResponse>();
      await t.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            accountOnly: true,
            navigation: 'invite',
          ),
        ),
      );
      await t.pump(const Duration(milliseconds: 500));
      expect(b.accepts, 0);
      expect(b.automatic, true);
      b.pendingSession!.complete(
        SessionResponse(
          200,
          jsonEncode({
            'ownerId': 'new-synthetic',
            'expiresAt': DateTime.now().millisecondsSinceEpoch + 60000,
          }),
        ),
      );
      await t.pumpAndSettle();
      expect(b.accepts, 1);
      expect(find.byKey(const Key('accept-success')), findsOneWidget);
      await t.pump(const Duration(seconds: 2));
      expect(b.accepts, 1);
      expect(find.byKey(const Key('accept-success')), findsOneWidget);
    },
  );

  testWidgets(
    'restored invite with a stubbed 404 shows an honest error and never enters codes',
    (t) async {
      final b = UsedInviteBridge(404)
        ..status = 'restored'
        ..automatic = true;
      String? route;
      await t.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            accountOnly: true,
            navigation: 'invite',
            onNavigate: (r) => route = r,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(b.accepts, 1);
      expect(b.pending, false);
      expect(
        find.text(
          'This invite link is invalid, expired or revoked. Ask the owner for a new one.',
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('accept-retry')), findsNothing);
      expect(find.byKey(const Key('accept-done')), findsNothing);
      expect(find.byKey(const Key('accept-success')), findsNothing);
      await t.pump(const Duration(seconds: 2));
      expect(b.accepts, 1);
      expect(route, isNull);
    },
  );

  testWidgets(
    'mounted tokenless invite entry explains the tab no longer holds the link without accepting or navigating',
    (t) async {
      final b = UsedInviteBridge(404)
        ..status = 'restored'
        ..pending = false;
      String? route;
      await t.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            accountOnly: true,
            navigation: 'invite',
            onNavigate: (r) => route = r,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(b.accepts, 0);
      expect(
        find.text(
          'Open the original invite link again. This tab no longer holds it. If you already accepted, check your codes.',
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('accept-done')), findsNothing);
      expect(find.byKey(const Key('accept-success')), findsNothing);
      await t.pump(const Duration(seconds: 2));
      expect(b.accepts, 0);
      expect(route, isNull);
    },
  );

  testWidgets(
    'browser owner Settings obtains explicit host capability without injected client',
    (t) async {
      final b = OwnerHostBridge()..status = 'restored';
      await t.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            accountOnly: true,
            navigation: 'settings/sharing',
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(b.transport.paths, contains('/v1/manage/sharing/invite/list'));
      expect(find.byKey(const Key('invite-button')), findsOneWidget);
    },
  );
  for (final fails in [false, true]) {
    testWidgets(
      'dispatched cloud tag PUT with lost response stays unknown and cannot resend',
      (t) async {
        final b = Bridge()
          ..status = 'restored'
          ..clockNow = 100000
          ..organizationThrows = true
          ..entries = [
            {
              'entry_id': 'a',
              'service_name': 'Account',
              'capabilities': {'manage': true},
            },
          ]
          ..cloud = {
            'revision': 0,
            'tags': [
              {'id': 'work', 'label': 'Work'},
            ],
            'entries': [
              {
                'entryId': 'a',
                'pinned': false,
                'tagIds': ['work'],
              },
            ],
            'ranking': [],
          };
        await t.pumpWidget(
          MaterialApp(
            home: BrowserAccountPage(
              bridge: b,
              accountOnly: true,
              workspaceEnabled: true,
              entryEditEnabled: true,
              clock: () => 100000,
              navigation: 'accounts/YQ',
            ),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('entry-edit')));
        await t.pumpAndSettle();
        await t.tap(find.byTooltip('Remove Work'));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('entry-save')));
        await t.pumpAndSettle();
        expect(find.textContaining('Could not confirm tags.'), findsWidgets);
        expect(find.textContaining('Tags were not saved.'), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(const Key('entry-error')),
            matching: find.byTooltip('Dismiss'),
          ),
          findsNothing,
          reason: 'do not hide the reason Save is blocked',
        );
        expect(b.attemptedOrganizationWrites, 1);
        expect(
          t.widget<FilledButton>(find.byKey(const Key('entry-save'))).onPressed,
          isNull,
        );
        await t.pump(const Duration(seconds: 2));
        expect(b.attemptedOrganizationWrites, 1);
      },
    );
    testWidgets(
      'real Details bottom Save awaits cloud organization persistence failure=$fails',
      (t) async {
        await t.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => t.binding.setSurfaceSize(null));
        final b = Bridge()
          ..status = 'restored'
          ..clockNow = 100000
          ..conflict = fails
          ..entries = [
            {
              'entry_id': 'a',
              'service_name': 'Account',
              'capabilities': {'manage': true},
            },
          ]
          ..cloud = {
            'revision': 0,
            'tags': [
              {'id': 'work', 'label': 'Work'},
            ],
            'entries': [
              {
                'entryId': 'a',
                'pinned': false,
                'tagIds': ['work'],
              },
            ],
            'ranking': [],
          };
        await t.pumpWidget(
          MaterialApp(
            home: BrowserAccountPage(
              bridge: b,
              accountOnly: true,
              workspaceEnabled: true,
              entryEditEnabled: true,
              clock: () => 100000,
              navigation: 'accounts/YQ',
            ),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('entry-edit')));
        await t.pumpAndSettle();
        await t.tap(find.byTooltip('Remove Work'));
        await t.pumpAndSettle();
        expect(b.organizationWrites, 0);
        await t.tap(find.byKey(const Key('entry-save')));
        await t.pumpAndSettle();
        if (fails) {
          expect(
            find.textContaining('Could not confirm tags.'),
            findsOneWidget,
          );
          expect(b.organizationWrites, 0);
          expect((b.cloud['entries'] as List).single['tagIds'], ['work']);
          final error = find.byKey(const Key('entry-error'));
          final dismiss = find.descendant(
            of: error,
            matching: find.byTooltip('Dismiss'),
          );
          expect(dismiss, findsOneWidget);
          await t.ensureVisible(dismiss);
          await t.tap(dismiss);
          await t.pumpAndSettle();
          expect(error, findsNothing);
          expect(b.attemptedOrganizationWrites, 1);
          expect((b.cloud['entries'] as List).single['tagIds'], ['work']);
          await t.tap(find.byKey(const Key('entry-save')));
          await t.pumpAndSettle();
          expect(
            dismiss,
            findsOneWidget,
            reason: 'the next failure must reappear',
          );
          expect(b.attemptedOrganizationWrites, 2);
          expect((b.cloud['entries'] as List).single['tagIds'], ['work']);
        } else {
          expect(b.organizationWrites, 1);
          expect((b.cloud['entries'] as List).single['tagIds'], isEmpty);
        }
      },
    );
  }
  testWidgets(
    'Details rejects a staged cache draft after identical live content arrives',
    (t) async {
      final admissionChange = ValueNotifier<bool>(false);
      addTearDown(admissionChange.dispose);
      final token = Object();
      final b = _OrganizationContinuityFixture()
        ..status = 'restored'
        ..clockNow = 100000
        ..firstOrganization = (Completer<SessionResponse>()
          ..complete(const SessionResponse(503, '{}')))
        ..entries = [
          {
            'entry_id': 'a',
            'service_name': 'Account',
            'capabilities': {'manage': true},
          },
        ]
        ..cloud = {
          'revision': 5,
          'tags': [
            {'id': 'work', 'label': 'Work'},
          ],
          'entries': [
            {
              'entryId': 'a',
              'pinned': false,
              'tagIds': ['work'],
            },
          ],
          'ranking': [],
        };
      var queued = 0;
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            accountOnly: true,
            workspaceEnabled: true,
            entryEditEnabled: true,
            clock: () => 100000,
            navigation: 'accounts/YQ',
            organizationAdmissionChanges: admissionChange,
            organizationAdmission: () => admissionChange.value
                ? (owner: 'synthetic', token: token)
                : null,
            cachedOrganizationRead: (_) => CachedOrganizationView(
              jsonEncode({...b.cloud, 'revision': 4}),
              ownedEntryIds: {'a'},
              enqueue: (_) async {
                queued++;
                return true;
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final details = find.byType(AccountDetailsPage);
      final device = t.widget<AccountDetailsPage>(details).organization!;
      expect(device.revision, 4);
      await t.tap(find.byKey(const Key('entry-edit')));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Remove Work'));
      await t.pumpAndSettle();
      expect(b.attemptedOrganizationWrites, 0);
      admissionChange.value = true;
      await t.pumpAndSettle();
      final live = t.widget<AccountDetailsPage>(details).organization!;
      expect(live, isNot(same(device)));
      expect(live.revision, 5);
      expect(live.document(), device.document());
      await t.tap(find.byKey(const Key('entry-save')));
      await t.pumpAndSettle();
      expect(
        b.attemptedOrganizationWrites,
        0,
        reason: 'never promote a staged device draft',
      );
      expect(queued, 0, reason: 'the retired draft must be reopened');
      expect(live.preferencesFor('a').tagIds, {'work'});
      expect(device.preferencesFor('a').tagIds, {'work'});
      expect(
        find.textContaining('The tags view was refreshed.'),
        findsOneWidget,
      );
      await t.tap(find.byKey(const Key('entry-cancel')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('entry-edit')));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Remove Work'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('entry-save')));
      await t.pumpAndSettle();
      expect(
        b.attemptedOrganizationWrites,
        1,
        reason: 'the fresh live draft may save',
      );
      expect(b.organizationWrites, 1);
      expect((b.cloud['entries'] as List).single['tagIds'], isEmpty);
      expect(queued, 0);
    },
  );
  testWidgets(
    'Details reports unconfirmed tags when a successful PUT cannot reload',
    (t) async {
      final b = Bridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..organizationReloadFailsAfterWrite = true
        ..entries = [
          {
            'entry_id': 'a',
            'service_name': 'Account',
            'capabilities': {'manage': true},
          },
        ]
        ..cloud = {
          'revision': 0,
          'tags': [
            {'id': 'work', 'label': 'Work'},
          ],
          'entries': [
            {
              'entryId': 'a',
              'pinned': false,
              'tagIds': ['work'],
            },
          ],
          'ranking': [],
        };
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            accountOnly: true,
            workspaceEnabled: true,
            entryEditEnabled: true,
            clock: () => 100000,
            navigation: 'accounts/YQ',
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('entry-edit')));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const Key('entry-name')), 'New title');
      await t.tap(find.byTooltip('Remove Work'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('entry-save')));
      await t.pumpAndSettle();
      expect(b.attemptedOrganizationWrites, 1);
      expect(b.organizationWrites, 1);
      expect(b.rejectedPostWriteOrganizationReads, greaterThanOrEqualTo(1));
      expect((b.cloud['entries'] as List).single['tagIds'], isEmpty);
      expect(find.textContaining('Tags were not saved.'), findsNothing);
      expect(
        find.textContaining(
          'Title saved. Could not confirm tags. The local tag change was undone.',
        ),
        findsOneWidget,
      );
    },
  );
  testWidgets('a pending extension intent needs one explicit Connect press', (
    t,
  ) async {
    final b = ExtensionBridge()
      ..status = 'restored'
      ..reason = 'retry';
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          accountOnly: true,
          workspaceEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Connect browser extension?'), findsOneWidget);
    expect(b.connects, 0, reason: 'showing the dialog never calls begin');
    await t.tap(find.byKey(const Key('extension-connect-confirm')));
    await t.pumpAndSettle();
    expect(b.connects, 1);
    expect(find.byKey(const Key('extension-connect-message')), findsOneWidget);
    await t.tap(find.byKey(const Key('extension-connect-cancel')));
    await t.pumpAndSettle();
    expect(b.cancels, 1);
    expect(b.connects, 1);
    expect(find.text('Connect browser extension?'), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
    expect(t.takeException(), isNull);
  });
  testWidgets(
    'extension confirmation serializes presses and renders scoped failure',
    (t) async {
      final capture = Platform.environment['THEME_SHOTS'] != null;
      if (capture) await fonts(t);
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final b = ExtensionBridge()
        ..status = 'restored'
        ..reply = Completer<String>();
      await t.pumpWidget(
        RepaintBoundary(
          key: const Key('shot-root'),
          child: MaterialApp(
            theme: otpandaTheme(),
            home: BrowserAccountPage(
              bridge: b,
              accountOnly: true,
              workspaceEnabled: true,
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(b.connects, 0);
      final confirm = find.byKey(const Key('extension-connect-confirm'));
      final click = t.widget<FilledButton>(confirm).onPressed!;
      click();
      click();
      await t.pump();
      expect(b.connects, 1);
      expect(t.widget<FilledButton>(confirm).onPressed, isNull);
      b.reply!.complete('expired');
      await t.pumpAndSettle();
      expect(find.textContaining('This request expired.'), findsOneWidget);
      expect(t.widget<FilledButton>(confirm).onPressed, isNotNull);
      if (capture) await shot(t, 'extension-connect-expired-390');
      await t.pumpWidget(const SizedBox.shrink());
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('no extension intent shows no dialog', (t) async {
    final b = ExtensionBridge()
      ..status = 'restored'
      ..extensionIntent = '';
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          accountOnly: true,
          workspaceEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Connect browser extension?'), findsNothing);
    expect(b.connects, 0);
  });
  testWidgets('browser ready failure appears on the first completed frame', (t) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final b = _DeferredReadyBrowser();
    await t.pumpWidget(RepaintBoundary(
      key: const Key('shot-root'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: otpandaTheme(),
        home: BrowserAccountPage(bridge: b, accountOnly: true, loginEnabled: true),
      ),
    ));
    const notice = 'Could not check this browser session.';
    expect(find.text(notice), findsNothing);
    b.pendingReady.completeError(StateError('fixture failure'));
    await t.pump();
    expect(find.text(notice), findsOneWidget);
    expect(b.reads, 0);
    if (Platform.environment['THEME_SHOTS'] != null) {
      final context = t.element(find.byType(BrowserAccountPage));
      await t.runAsync(() async {
        for (final image in t.widgetList<Image>(find.byType(Image))) {
          await precacheImage(image.image, context);
        }
      });
      await t.pumpAndSettle();
      await shot(t, 'browser-account-ready-failure');
    }
  });

  testWidgets('disposed browser wait discards a late ready error', (t) async {
    final b = _DeferredReadyBrowser();
    await t.pumpWidget(MaterialApp(
      home: BrowserAccountPage(bridge: b, accountOnly: true, loginEnabled: true),
    ));
    await t.pumpWidget(const MaterialApp(home: Text('Replacement')));
    b.pendingReady.completeError(StateError('fixture failure'));
    await t.pumpAndSettle();
    expect(find.text('Replacement'), findsOneWidget);
    expect(find.text('Could not check this browser session.'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('account restore opens account without storing account content', (
    t,
  ) async {
    final bridge = Bridge()
      ..status = 'restored'
      ..restoredView = 4;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: bridge,
          accountOnly: true,
          workspaceEnabled: true,
          navigation: 'settings',
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Settings'), findsWidgets);
    expect(find.text('Temporary diagnostics'), findsNothing);
    await t.tap(find.byTooltip('Back to codes'));
    await t.pumpAndSettle();
    expect(bridge.restoredView, 4); // obsolete view slot is no longer written
    expect(find.byKey(const Key('product-top-bar')), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    expect(t.takeException(), isNull);
  });

  testWidgets('account-only accepts server session with lagging client clock', (
    t,
  ) async {
    final b = Bridge()
      ..status = 'restored'
      ..clockNow = 500000;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          accountOnly: true,
          loginEnabled: true,
          clock: () => 100000,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Temporary diagnostics'), findsNothing);
    expect(find.text('Account & security'), findsWidgets);
    expect(b.reads, 2);
    expect(b.organizationReads, 0);
  });
  testWidgets(
    'account-only pause invalidates a pending read without stuck busy or late verified state',
    (t) async {
      final b = Bridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..pendingSession = Completer<SessionResponse>();
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            accountOnly: true,
            loginEnabled: true,
            clock: () => 100000,
          ),
        ),
      );
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      b.pendingSession!.complete(
        const SessionResponse(
          200,
          '{"ownerId":"synthetic","expiresAt":160000}',
        ),
      );
      b.pendingSession = null;
      await t.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text('Temporary diagnostics'), findsNothing);
      expect(b.organizationReads, 0);
    },
  );
  testWidgets('account-only reads session and never data or organization', (
    t,
  ) async {
    final b = Bridge()
      ..status = 'restored'
      ..clockNow = 100000;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          accountOnly: true,
          loginEnabled: true,
          clock: () => 100000,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(b.reads, 2);
    expect(b.organizationReads, 0);
    expect(find.text('Temporary diagnostics'), findsNothing);
    expect(find.text('No active codes in selected entries.'), findsNothing);
    expect(find.text('Refresh real codes'), findsNothing);
    expect(b.reads, 2);
    expect(b.organizationReads, 0);
  });
  testWidgets('account-only expiry clears verified state', (t) async {
    var now = 100000;
    final b = Bridge()
      ..status = 'restored'
      ..clockNow = now
      ..lifetime = 1000;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          accountOnly: true,
          loginEnabled: true,
          clock: () => now,
        ),
      ),
    );
    await t.pumpAndSettle();
    now += 1001;
    await t.pump(const Duration(seconds: 1));
    expect(find.text('Browser access expired. Sign in again.'), findsOneWidget);
    expect(find.text('Account session verified.'), findsNothing);
    expect(b.organizationReads, 0);
  });
  testWidgets(
    'account-only denied read never presents verified or empty code success',
    (t) async {
      final b = Bridge()
        ..status = 'restored'
        ..denied = true;
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            accountOnly: true,
            loginEnabled: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(b.reads, 1);
      expect(b.organizationReads, 0);
      expect(find.text('Account session verified.'), findsNothing);
      expect(find.text('No active codes in selected entries.'), findsNothing);
    },
  );
  testWidgets('signup ready uses explicit create label and manual prompt', (
    t,
  ) async {
    final b = Bridge()..status = 'signup-ready';
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          accountOnly: true,
          workspaceEnabled: true,
          navigation: 'codes',
          loginEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Create my passkey'), findsOneWidget);
    expect(b.prompts, 0);
    await t.tap(find.text('Create my passkey'));
    await t.pumpAndSettle();
    expect(b.prompts, 1);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('clock and retry guidance remains readable at phone width', (
    t,
  ) async {
    t.view.physicalSize = const Size(360, 780);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    for (final status in ['check-clock-or-restart', 'signup-retry-required']) {
      final b = Bridge()..status = status;
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(key: ValueKey(status), bridge: b),
        ),
      );
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(
        find.textContaining(
          status == 'check-clock-or-restart'
              ? 'Check your device date'
              : 'Sign-in did not finish',
        ),
        findsOneWidget,
      );
      await t.pumpWidget(const SizedBox());
    }
  });

  testWidgets('disabled connection is separate and does not launch auth', (
    t,
  ) async {
    final b = Bridge();
    await t.pumpWidget(MaterialApp(home: BrowserAccountPage(bridge: b)));
    await t.pumpAndSettle();
    expect(find.textContaining('not enabled'), findsNothing);
    expect(find.textContaining('not available in this stage'), findsNothing);
    expect(
      find.text(
        'Your codes, wherever you need them. Sign in or get started below.',
      ),
      findsOneWidget,
    );
    expect(
      t
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'Sign in with a passkey'),
          )
          .onPressed,
      isNotNull,
    );
    expect(b.prompts, 0);
    expect(b.reads, 0);
  });
  testWidgets(
    'restored workspace reads once, realtime hint refreshes and server signout clears',
    (t) async {
      var clock = 100000;
      final b = Bridge()
        ..status = 'restored'
        ..clockNow = clock;
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            clock: () => clock,
            accountOnly: true,
            workspaceEnabled: true,
            navigation: 'codes',
            loginEnabled: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(
        b.readPaths.where((p) => p == '/v1/manage/active-codes').length,
        1,
      );
      expect(find.text('Refresh real codes'), findsNothing);
      clock += 31000;
      await t.pump(const Duration(seconds: 1));
      expect(b.contentHint, isNotNull);
      b.contentHint!.call('changed');
      await t.pump(const Duration(seconds: 1));
      await t.pumpAndSettle();
      expect(
        b.readPaths.where((p) => p == '/v1/manage/active-codes').length,
        2,
      );
      await signOut(t);
      await t.pumpAndSettle();
      expect(b.logouts, 1);
      expect(find.text('Clear local access'), findsNothing);
      expect(find.text('Browser session available.'), findsNothing);
    },
  );
  testWidgets('passkey cancellation has retry status and no code reads', (
    t,
  ) async {
    final b = Bridge()..status = 'passkey-ready';
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          accountOnly: true,
          workspaceEnabled: true,
          navigation: 'codes',
          loginEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.text('Continue with passkey'));
    await t.pumpAndSettle();
    expect(b.prompts, 1);
    expect(b.reads, 0);
    expect(find.textContaining('Sign in'), findsWidgets);
  });
  testWidgets('401 stops real data load and updates status', (t) async {
    final b = Bridge()
      ..status = 'restored'
      ..denied = true;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          accountOnly: true,
          workspaceEnabled: true,
          navigation: 'codes',
          loginEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(b.reads, 1);
    expect(find.text('Browser session available.'), findsNothing);
  });
  testWidgets('server signout is the only visible exit action', (t) async {
    final b = Bridge()..status = 'restored';
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          accountOnly: true,
          workspaceEnabled: true,
          navigation: 'codes',
          loginEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    await signOut(t);
    await t.pumpAndSettle();
    expect(b.logouts, 1);
    expect(b.status, 'idle');
    expect(find.text('Browser session available.'), findsNothing);
  });
  Bridge privateBridge(int now) => Bridge()
    ..status = 'restored'
    ..clockNow = now
    ..sources = [
      {'source_id': 'phone', 'kind': 'sms', 'label': 'Personal phone'},
    ]
    ..inbox = [
      {
        'sourceId': 'phone',
        'eventId': 'event',
        'code': '654321',
        'receivedAt': now - 1000,
        'expiresAt': now + 3000,
      },
    ];

  testWidgets(
    'private code shows source and privacy, expires and timer disposes',
    (t) async {
      var clock = 100000;
      final b = privateBridge(clock);
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            clock: () => clock,
            accountOnly: true,
            workspaceEnabled: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('654 321'), findsOneWidget);
      expect(find.text('Only you'), findsOneWidget);
      await t.tap(find.byTooltip('Details'));
      await t.pumpAndSettle();
      expect(find.text('Personal phone'), findsOneWidget);
      await t.tap(find.byTooltip('Back to codes'));
      await t.pumpAndSettle();
      clock += 3000;
      await t.pump(const Duration(seconds: 1));
      expect(find.text('654 321'), findsNothing);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 2));
      expect(t.takeException(), isNull);
    },
  );
  testWidgets('focus retains valid codes and signout removes them', (t) async {
    await t.binding.setSurfaceSize(const Size(800, 1100));
    addTearDown(() => t.binding.setSurfaceSize(null));
    for (final action in ['background', 'signout']) {
      final b = privateBridge(100000);
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            key: UniqueKey(),
            bridge: b,
            clock: () => 100000,
            accountOnly: true,
            workspaceEnabled: true,
            loginEnabled: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('654 321'), findsOneWidget);
      if (action == 'background') {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      } else {
        await signOut(t);
      }
      await t.pumpAndSettle();
      expect(
        find.text('654 321'),
        action == 'background' ? findsOneWidget : findsNothing,
      );
    }
  });
  testWidgets('copy rechecks expiry before clipboard write', (t) async {
    var clock = 100000;
    var copies = 0;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') copies++;
        return null;
      },
    );
    final b = privateBridge(clock);
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          clock: () => clock,
          accountOnly: true,
          workspaceEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    final button = t.widget<IconButton>(
      find.byKey(const ValueKey('copy-button-private/phone/event')),
    );
    button.onPressed!();
    await t.pump();
    expect(copies, 1);
    clock += 3000;
    button.onPressed!();
    await t.pump();
    expect(copies, 1);
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
  });
  testWidgets('session expiry hides a still-live private code', (t) async {
    var clock = 100000;
    final b = privateBridge(clock)..lifetime = 1000;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          clock: () => clock,
          accountOnly: true,
          workspaceEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('654 321'), findsOneWidget);
    clock += 1000;
    await t.pump(const Duration(seconds: 1));
    expect(find.text('654 321'), findsNothing);
    expect(find.text('Browser access expired. Sign in again.'), findsOneWidget);
  });
  testWidgets(
    'authorized assigned code shows shared boundary and expires before copy',
    (t) async {
      var clock = 100000;
      var copied = '';
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      final b = privateBridge(clock)
        ..entries = [
          {
            'entry_id': 'shared',
            'service_name': 'Shared service',
            'account_name': 'viewer',
            'capabilities': {'manage': false},
          },
        ]
        ..codes = [
          {
            'entryId': 'shared',
            'code': '123456',
            'receivedAt': clock - 1000,
            'expiresAt': clock + 2000,
          },
        ];
      await t.binding.setSurfaceSize(const Size(800, 1100));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            clock: () => clock,
            accountOnly: true,
            workspaceEnabled: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('123 456'), findsOneWidget);
      expect(find.text('viewer'), findsWidgets);
      expect(find.text('Only you'), findsOneWidget);
      expect(
        find.text('Personal phone'),
        findsNothing,
      ); // source only in private Details
      final button = t.widget<IconButton>(
        find.byKey(const ValueKey('copy-button-entry/shared/99000')),
      );
      button.onPressed!();
      await t.pump();
      expect(copied, '123456');
      expect(b.copyReceipts, 1);
      copied = '';
      clock += 2000;
      button.onPressed!();
      await t.pump(const Duration(seconds: 1));
      expect(copied, '');
      expect(b.copyReceipts, 1);
      expect(find.text('123 456'), findsNothing);
      expect(find.text('Shared service'), findsOneWidget);
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    },
  );
  testWidgets(
    'admitted offline pins stay editable offline and the save queues',
    (t) async {
      await t.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final b = Bridge()..status = 'session-paused';
      final changes = ValueNotifier<bool>(true);
      addTearDown(changes.dispose);
      final snapshot = NativeWorkspaceSnapshot(
        ownerId: 'synthetic',
        installId: 'install',
        epoch: 2,
        savedAtMs: 100000,
        entries: [
          ManagedEntry('a', 'Alpha', 'one', true),
          ManagedEntry('z', 'Zulu', 'two', true),
        ],
        codes: [],
        sources: [],
        unassigned: [],
      );
      // The cached copy follows the bridge document: a queued save updates
      // it the way the outbox projection would.
      var queueWrites = 0;
      b.cloud = {
        'revision': 4,
        'tags': [],
        'ranking': [],
        'entries': [
          {'entryId': 'z', 'pinned': true, 'tagIds': []},
        ],
      };
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            clock: () => 100000,
            cachedOrganizationChanges: changes,
            cachedOrganizationRead: (owner) =>
                owner == 'synthetic' && changes.value
                ? CachedOrganizationView(
                    jsonEncode(b.cloud),
                    ownedEntryIds: {'a', 'z'},
                    enqueue: (body) async {
                      queueWrites++;
                      b.cloud = {
                        ...(jsonDecode(body)['document']
                            as Map<String, dynamic>),
                        'revision': 4,
                        'ranking': [],
                      };
                      return true;
                    },
                  )
                : null,
            onWorkspaceReady: (c) {
              Future<void>.microtask(
                () => c.hydrateUnlocked(
                  snapshot,
                  owner: 'synthetic',
                  install: 'install',
                  epoch: 2,
                ),
              );
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(
        readingOrder(t, find.text('Zulu')),
        lessThan(readingOrder(t, find.text('Alpha'))),
      );
      expect(find.byIcon(Icons.push_pin), findsOneWidget);
      await t.longPress(find.text('Zulu'));
      await t.pumpAndSettle();
      IconButton action(String tooltip) => t.widget<IconButton>(
        find.byWidgetPredicate((w) => w is IconButton && w.tooltip == tooltip),
      );
      // Pins and tags are never read-only: offline edits stay available.
      expect(action('Unpin').onPressed, isNotNull);
      expect(action('Tags').onPressed, isNotNull);
      expect(b.organizationReads, 0);
      expect(b.organizationWrites, 0);
      // An offline unpin saves through the queue and the view follows.
      action('Unpin').onPressed!();
      await t.pumpAndSettle();
      expect(queueWrites, 1);
      expect(b.attemptedOrganizationWrites, 0);
      final queuedRows = (b.cloud['entries'] as List).whereType<Map>();
      expect(
        queuedRows.every((e) => e['entryId'] != 'z' || e['pinned'] == false),
        isTrue,
      );
      expect(find.byIcon(Icons.push_pin), findsNothing);
      expect(
        readingOrder(t, find.text('Alpha')),
        lessThan(readingOrder(t, find.text('Zulu'))),
      );
      changes.value = false;
      await t.pumpAndSettle();
      expect(find.byIcon(Icons.push_pin), findsNothing);
      expect(
        readingOrder(t, find.text('Alpha')),
        lessThan(readingOrder(t, find.text('Zulu'))),
      );
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'a rollback of queued offline edits warns and shows current pins',
    (t) async {
      final b = Bridge()..status = 'session-paused';
      b.cloud = {
        'revision': 4,
        'tags': [],
        'ranking': [],
        'entries': [
          {'entryId': 'z', 'pinned': true, 'tagIds': []},
        ],
      };
      final rollbacks = ValueNotifier<int>(0);
      addTearDown(rollbacks.dispose);
      final snapshot = NativeWorkspaceSnapshot(
        ownerId: 'synthetic',
        installId: 'install',
        epoch: 2,
        savedAtMs: 100000,
        entries: [
          ManagedEntry('a', 'Alpha', 'one', true),
          ManagedEntry('z', 'Zulu', 'two', true),
        ],
        codes: [],
        sources: [],
        unassigned: [],
      );
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            clock: () => 100000,
            cachedOrganizationRead: (owner) => owner == 'synthetic'
                ? CachedOrganizationView(jsonEncode(b.cloud))
                : null,
            organizationRollbacks: rollbacks,
            onWorkspaceReady: (c) {
              Future<void>.microtask(
                () => c.hydrateUnlocked(
                  snapshot,
                  owner: 'synthetic',
                  install: 'install',
                  epoch: 2,
                ),
              );
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byIcon(Icons.push_pin), findsOneWidget);
      // The server proved a queued edit irreconcilable: the rollback drops the
      // optimistic pin from the projection and the page warns.
      b.cloud = {...b.cloud, 'entries': <Object?>[]};
      rollbacks.value = 1;
      await t.pumpAndSettle();
      expect(find.byIcon(Icons.push_pin), findsNothing);
      expect(find.textContaining('could not be synced'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('Settings presents rollback feedback without replacing its hub', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final bridge = Bridge()..status = 'session-paused';
    final rollbacks = ValueNotifier<int>(0);
    addTearDown(rollbacks.dispose);
    final hasCapture = Platform.environment.containsKey('THEME_SHOTS');
    if (hasCapture) await fonts(t);
    await t.pumpWidget(
      RepaintBoundary(
        key: const Key('shot-root'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: otpandaTheme(),
          home: BrowserAccountPage(
            bridge: bridge,
            clock: () => 100000,
            workspaceEnabled: false,
            organizationRollbacks: rollbacks,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final hub = find.byType(SettingsHub);
    final initial = t.widget<SettingsHub>(hub);
    final readsBefore = List<String>.of(bridge.readPaths);
    final notice = find.widgetWithText(
      OtpError,
      'Some changes made offline could not be synced: the server refused them. What you see now is the current state.',
    );
    expect(notice, findsNothing);
    rollbacks.value++;
    await t.pumpAndSettle();
    expect(notice, findsOneWidget);
    expect(t.widget<OtpError>(notice).notice, isFalse);
    expect(t.widget<SettingsHub>(hub), same(initial));
    if (hasCapture) await shot(t, 'otp669-settings-feedback-present');
    await t.tap(find.descendant(of: notice, matching: find.byTooltip('Dismiss')));
    await t.pumpAndSettle();
    expect(notice, findsNothing);
    expect(t.widget<SettingsHub>(hub), same(initial));
    if (hasCapture) await shot(t, 'otp669-settings-feedback-dismissed');
    rollbacks.value++;
    await t.pumpAndSettle();
    expect(notice, findsOneWidget, reason: 'a new rollback can warn again');
    expect(t.widget<SettingsHub>(hub), same(initial));
    expect(bridge.readPaths, readsBefore);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('restored Codes repaints on an admission-only withdrawal', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final bridge = Bridge()
      ..status = 'restored'
      ..entries = [
        {
          'entry_id': 'z',
          'service_name': 'Zulu',
          'capabilities': {'manage': true},
        },
      ];
    final admission = ValueNotifier(0);
    final notifyInSibling = ValueNotifier(false);
    addTearDown(admission.dispose);
    addTearDown(notifyInSibling.dispose);
    var mayEdit = true, mayPresent = true, queueWrites = 0, cacheReads = 0;
    await t.pumpWidget(
      RepaintBoundary(
        key: const Key('shot-root'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: otpandaTheme(),
          home: Stack(
            children: [
              BrowserAccountPage(
                bridge: bridge,
                clock: () => 100000,
                workspaceEnabled: true,
                organizationAdmissionChanges: admission,
                cachedOrganizationAllowed: (owner) =>
                    mayEdit && owner == 'synthetic',
                cachedOrganizationPresentationAllowed: (owner) =>
                    mayPresent && owner == 'synthetic',
                cachedOrganizationRead: (owner) {
                  cacheReads++;
                  return CachedOrganizationView(
                    jsonEncode({
                      'revision': 1,
                      'tags': [],
                      'ranking': [],
                      'entries': [
                        {'entryId': 'z', 'pinned': true, 'tagIds': []},
                      ],
                    }),
                    ownedEntryIds: const {'z'},
                    preferWhenRestored: true,
                    enqueue: (_) async {
                      queueWrites++;
                      return true;
                    },
                  );
                },
              ),
              ValueListenableBuilder<bool>(
                valueListenable: notifyInSibling,
                builder: (_, notify, _) {
                  if (notify) admission.value++;
                  return const SizedBox.shrink();
                },
              ),
            ],
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final held = t.widget<ProductShell>(find.byType(ProductShell));
    final firstCacheReads = cacheReads;
    final firstCloudReads = bridge.organizationReads;
    expect(find.byIcon(Icons.push_pin), findsOneWidget);
    expect(held.organizationBusy, isFalse);
    if (Platform.environment['THEME_SHOTS'] != null) {
      await shot(t, 'otp669-org-admitted');
    }

    mayEdit = false;
    // This changes only admission, while a sibling is already building.
    notifyInSibling.value = true;
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.push_pin), findsOneWidget);
    expect(
      t.widget<ProductShell>(find.byType(ProductShell)).organizationBusy,
      isTrue,
    );
    expect(t.takeException(), isNull);
    expect(await held.saveOrganization!(held.organization!), isFalse);

    mayPresent = false;
    admission.value++;
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.push_pin), findsNothing);
    expect(
      t.widget<ProductShell>(find.byType(ProductShell)).organization,
      isNull,
    );
    if (Platform.environment['THEME_SHOTS'] != null) {
      await shot(t, 'otp669-org-withdrawn');
    }
    mayEdit = true;
    mayPresent = true;
    admission.value++;
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.push_pin), findsOneWidget);
    expect(
      t.widget<ProductShell>(find.byType(ProductShell)).organizationBusy,
      isFalse,
    );
    expect(queueWrites, 0);
    expect(bridge.attemptedOrganizationWrites, 0);
    expect(cacheReads, firstCacheReads);
    expect(bridge.organizationReads, firstCloudReads);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('native cache denial withdraws held and late organization', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final b = Bridge()..status = 'session-paused';
    final changes = ValueNotifier<int>(0);
    final admissions = ValueNotifier<int>(0);
    addTearDown(changes.dispose);
    addTearDown(admissions.dispose);
    var admitted = true, mayPresent = true;
    Completer<String?>? held;
    final body = jsonEncode({
      'revision': 4,
      'tags': [],
      'ranking': [],
      'entries': [
        {'entryId': 'z', 'pinned': true, 'tagIds': []},
      ],
    });
    await t.pumpWidget(
      RepaintBoundary(
        key: const Key('shot-root'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: otpandaTheme(),
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            clock: () => 100000,
            cachedOrganizationChanges: changes,
            organizationAdmissionChanges: admissions,
            cachedOrganizationPresentationAllowed: (owner) =>
                mayPresent && owner == 'synthetic',
            cachedOrganizationAllowed: (owner) =>
                admitted && owner == 'synthetic',
            cachedOrganizationRead: (_) async {
              final resolved = await (held?.future ?? Future.value(body));
              return resolved == null ? null : CachedOrganizationView(resolved);
            },
            onWorkspaceReady: (c) {
              Future<void>.microtask(
                () => c.hydrateUnlocked(
                  NativeWorkspaceSnapshot(
                    ownerId: 'synthetic',
                    installId: 'install',
                    epoch: 2,
                    savedAtMs: 100000,
                    entries: const [ManagedEntry('z', 'Zulu', 'one', true)],
                    codes: const [],
                    sources: const [],
                    unassigned: const [],
                  ),
                  owner: 'synthetic',
                  install: 'install',
                  epoch: 2,
                ),
              );
            },
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.push_pin), findsOneWidget);
    bool editingDisabled() =>
        t.widget<ProductShell>(find.byType(ProductShell)).organizationBusy;
    expect(editingDisabled(), isFalse);
    final interrupted = held = Completer<String?>();
    changes.value++;
    await t.pump();
    admitted = false;
    // No cache-data notification arrived; the previously dispatched read
    // settled after blur. The still-scoped presentation must survive it.
    interrupted.complete(null);
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.push_pin), findsOneWidget);
    expect(
      editingDisabled(),
      isTrue,
      reason: 'presentation cannot authorize an edit',
    );
    if (Platform.environment['THEME_SHOTS'] != null) {
      await shot(t, 'browser-organization-read-only');
    }
    admitted = true;
    final late = held = Completer<String?>();
    changes.value++;
    await t.pump();
    admitted = false;
    mayPresent = false;
    changes.value++;
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.push_pin), findsNothing);
    expect(editingDisabled(), isTrue);
    late.complete(body);
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.push_pin), findsNothing);
    // A reopened native scope can become current after the runtime cache's
    // last notification. Admission settling alone must refresh offline pins.
    held = null;
    admitted = true;
    mayPresent = true;
    admissions.value++;
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.push_pin), findsOneWidget);
    expect(editingDisabled(), isFalse);
    await t.pumpWidget(const SizedBox());
  });
  for (final canEnqueue in [false, true]) {
    testWidgets(
      'renewed bearer cannot send a delayed cached draft: queue=$canEnqueue',
      (t) async {
        final b = _OrganizationContinuityFixture()
          ..status = 'session-paused'
          ..allOrganizationReadsUnavailable = true;
        final changes = ValueNotifier<int>(0);
        addTearDown(changes.dispose);
        Completer<CachedOrganizationView?>? held;
        int cachedReads = 0;
        final queued = <Map<String, dynamic>>[];
        final view = CachedOrganizationView(
          jsonEncode({
            'revision': 4,
            'tags': [
              {'id': 't', 'label': 'Device tag'},
            ],
            'ranking': [],
            'entries': [
              {
                'entryId': 'z',
                'pinned': true,
                'tagIds': ['t'],
              },
            ],
          }),
          ownedEntryIds: {'z'},
          enqueue: canEnqueue
              ? (draft) async {
                  queued.add(jsonDecode(draft) as Map<String, dynamic>);
                  return true;
                }
              : null,
        );
        await t.pumpWidget(
          MaterialApp(
            home: BrowserAccountPage(
              bridge: b,
              workspaceEnabled: true,
              clock: () => 100000,
              cachedOrganizationChanges: changes,
              cachedOrganizationRead: (_) {
                cachedReads++;
                return held?.future ?? Future.value(view);
              },
              onWorkspaceReady: (controller) {
                Future<void>.microtask(
                  () => controller.hydrateUnlocked(
                    NativeWorkspaceSnapshot(
                      ownerId: 'synthetic',
                      installId: 'install',
                      epoch: 2,
                      savedAtMs: 100000,
                      entries: const [ManagedEntry('z', 'Zulu', 'one', true)],
                      codes: const [],
                      sources: const [],
                      unassigned: const [],
                    ),
                    owner: 'synthetic',
                    install: 'install',
                    epoch: 2,
                  ),
                );
              },
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(find.byIcon(Icons.push_pin), findsOneWidget);
        expect(b.organizationReads, 0);
        final before = cachedReads;
        final delayedRead = Completer<CachedOrganizationView?>();
        held = delayedRead;
        changes.value++;
        await t.pump();
        b.status = 'restored';
        await t.pump(const Duration(seconds: 1));
        await t.pumpAndSettle();
        expect(cachedReads, greaterThan(before));
        expect(delayedRead.isCompleted, isFalse);
        expect(
          b.organizationReads,
          greaterThan(0),
          reason: 'renewed session tried live GET',
        );
        expect(b.allOrganizationReadsUnavailable, isTrue);
        await t.longPress(find.text('Zulu'));
        await t.pumpAndSettle();
        await t.tap(find.byTooltip('Unpin'));
        await t.pumpAndSettle();
        await t.tap(find.byTooltip('Tags'));
        await t.pumpAndSettle();
        await t.tap(find.byTooltip('Rename Device tag'));
        await t.pumpAndSettle();
        await t.enterText(find.byType(TextFormField), 'Still device only');
        await t.tap(find.widgetWithText(FilledButton, 'Save'));
        await t.pumpAndSettle();
        expect(delayedRead.isCompleted, isFalse);
        expect(
          b.attemptedOrganizationWrites,
          0,
          reason: 'neither draft may reach live PUT',
        );
        expect(queued, hasLength(canEnqueue ? 2 : 0));
        if (canEnqueue) {
          expect(queued.first['document']['entries'].single['pinned'], isFalse);
          expect(
            queued.last['document']['tags'].single['label'],
            'Still device only',
          );
          expect(
            find.textContaining('Saved on this device for sync'),
            findsOneWidget,
          );
        } else {
          expect(find.byKey(const Key('tags-failure')), findsOneWidget);
        }
        delayedRead.complete(view);
        await t.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('a running offline setup shows its progress at the top of Codes', (
    t,
  ) async {
    await t.binding.setSurfaceSize(const Size(390, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final bridge = Bridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [
        {
          'entry_id': 'fixture-1',
          'service_name': 'Synthetic service',
          'capabilities': {'manage': true},
        },
      ];
    final setup = OfflineSetupProgressSource();
    addTearDown(setup.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: bridge,
          workspaceEnabled: true,
          clock: () => 100000,
          offlineSetupProgress: setup,
          offlineReadiness: (_) => Future.value(false),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byKey(const Key('offline-setup-card')), findsNothing);
    setup.begin(expectedByUser: true);
    setup.listing(4);
    // The card carries a progress indicator, so it never settles while it runs.
    // Pump until the readiness read lands: the card only speaks for a device
    // that was read and found without its codes.
    for (var i = 0; i < 40; i++) {
      await t.pump(const Duration(milliseconds: 50));
      if (find.byKey(const Key('offline-setup-card')).evaluate().isNotEmpty) {
        break;
      }
    }
    expect(find.byKey(const Key('offline-setup-card')), findsOneWidget);
    expect(
      find.text('Setting up offline codes on this device.'),
      findsOneWidget,
      reason: 'one plain line, not a running commentary on the sync',
    );
    expect(find.textContaining('codes ready'), findsNothing);
    expect(find.byKey(const Key('offline-setup-card-progress')), findsOneWidget);
    setup.saving(4);
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    expect(find.text('Setting up offline codes on this device.'), findsOneWidget);
    setup.finish();
    await t.pumpAndSettle();
    expect(find.byKey(const Key('offline-setup-card')), findsNothing);
  });

  testWidgets('a routine pull on a set-up device shows nothing', (t) async {
    await t.binding.setSurfaceSize(const Size(390, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final bridge = Bridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [
        {
          'entry_id': 'fixture-1',
          'service_name': 'Synthetic service',
          'capabilities': {'manage': true},
        },
      ];
    final setup = OfflineSetupProgressSource();
    addTearDown(setup.dispose);
    // The device already has its codes, and the app pulls in the background on
    // this open: none of that may reach the screen.
    setup.begin(expectedByUser: false);
    setup.listing(15);
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: bridge,
          workspaceEnabled: true,
          clock: () => 100000,
          offlineSetupProgress: setup,
          offlineReadiness: (_) => Future.value(true),
        ),
      ),
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    expect(find.byKey(const Key('offline-setup-card')), findsNothing);
    expect(find.textContaining('15 codes'), findsNothing);
    setup.downloading(3);
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    expect(find.byKey(const Key('offline-setup-card')), findsNothing);
    setup.finish();
    await t.pumpAndSettle();
    expect(find.byKey(const Key('offline-setup-card')), findsNothing);
  });

  testWidgets(
    'a not-ready notice asks for a setup instead of claiming, when it can',
    (t) async {
      await t.binding.setSurfaceSize(const Size(390, 720));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final bridge = Bridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..entries = [
          {
            'entry_id': 'fixture-1',
            'service_name': 'Synthetic service',
            'capabilities': {'manage': true},
          },
        ];
      var requested = 0;
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: bridge,
            workspaceEnabled: true,
            clock: () => 100000,
            offlineReadiness: (_) => Future.value(false),
            requestOfflinePull: () => requested++,
          ),
        ),
      );
      await t.pumpAndSettle();
      // The local answer says not ready; the page asks for a setup rather than
      // putting that claim next to a server that may say the opposite.
      expect(requested, 1);
      expect(find.byKey(const Key('offline-not-ready')), findsNothing);
      // A rebuild keeps the answer: one request per mount, not one per frame.
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: bridge,
            workspaceEnabled: true,
            clock: () => 100000,
            offlineReadiness: (_) => Future.value(false),
            requestOfflinePull: () => requested++,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(requested, 2, reason: 'a fresh mount may ask once more');
    },
  );

  testWidgets('offline readiness checks retain the Codes scroll position', (
    t,
  ) async {
    await t.binding.setSurfaceSize(const Size(390, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final bridge = Bridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [
        for (var i = 0; i < 36; i++)
          {
            'entry_id': 'fixture-$i',
            'service_name': 'Synthetic service $i',
            'capabilities': {'manage': true},
          },
      ];
    final changes = ValueNotifier(0);
    addTearDown(changes.dispose);
    Completer<bool?>? pending;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: bridge,
          workspaceEnabled: true,
          clock: () => 100000,
          cachedOrganizationChanges: changes,
          offlineReadiness: (_) => pending?.future ?? Future.value(false),
        ),
      ),
    );
    await t.pumpAndSettle();
    final banner = find.byKey(const Key('offline-not-ready'));
    expect(banner, findsOneWidget);
    final list = find.descendant(
      of: find.byType(ProductShell),
      matching: find.byType(ListView),
    );
    ScrollPosition position() => t.widget<ListView>(list).controller!.position;
    position().jumpTo(500);
    await t.pumpAndSettle();
    final existing = position();
    expect(existing.pixels, 500);
    final entryReads = bridge.readPaths
        .where((p) => p == '/v1/manage/entries')
        .length;
    final changesSeen = <double>[];
    for (var i = 0; i < 3; i++) {
      final gate = pending = Completer<bool?>();
      changes.value++;
      await t.pump();
      expect(
        banner,
        findsNothing,
        reason: 'uncertainty hides just the warning',
      );
      changesSeen.add(position().pixels);
      pending = null;
      gate.complete(false);
      await t.pumpAndSettle();
      expect(banner, findsOneWidget);
      changesSeen.add(position().pixels);
    }
    expect(changesSeen, List.filled(6, 500), reason: 'the list must not jump');
    expect(position(), same(existing));
    expect(
      bridge.readPaths.where((p) => p == '/v1/manage/entries').length,
      entryReads,
    );
  });

  testWidgets('idle expiry ticks do not recheck native readiness', (t) async {
    final bridge = Bridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [
        for (var i = 0; i < 36; i++)
          {
            'entry_id': 'fixture-$i',
            'service_name': 'Synthetic service $i',
            'capabilities': {'manage': true},
          },
      ];
    final readinessChanged = ValueNotifier(0);
    addTearDown(readinessChanged.dispose);
    Completer<bool?>? pending;
    var reads = 0;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: bridge,
          workspaceEnabled: true,
          clock: () => 100000,
          organizationAdmissionChanges: readinessChanged,
          offlineReadiness: (owner) {
            expect(owner, 'synthetic');
            reads++;
            return pending?.future ?? Future.value(false);
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    final banner = find.byKey(const Key('offline-not-ready'));
    final list = find.descendant(
      of: find.byType(ProductShell),
      matching: find.byType(ListView),
    );
    ScrollPosition position() => t.widget<ListView>(list).controller!.position;
    position().jumpTo(500);
    await t.pumpAndSettle();
    final original = position();
    expect(banner, findsOneWidget);
    final entryReads = bridge.readPaths
        .where((p) => p == '/v1/manage/entries')
        .length;
    final before = reads;
    final gate = pending = Completer<bool?>();
    // Stable owner and registration: only the expiry and code clock advances.
    for (var i = 0; i < 3; i++) {
      await t.pump(const Duration(seconds: 1));
      expect(reads, before, reason: 'a clock tick is not a catalog change');
      expect(banner, findsOneWidget);
      expect(position(), same(original));
      expect(position().pixels, 500);
    }
    readinessChanged.value++;
    await t.pump();
    expect(
      reads,
      before + 1,
      reason: 'a native admission change still rechecks',
    );
    expect(
      banner,
      findsNothing,
      reason: 'old negative proof is no longer current',
    );
    pending = null;
    gate.complete(true);
    await t.pump();
    expect(banner, findsNothing);
    expect(position().pixels, 500);
    expect(
      bridge.readPaths.where((p) => p == '/v1/manage/entries').length,
      entryReads,
    );
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('expired access rechecks readiness once until access changes', (
    t,
  ) async {
    final bridge = _OrganizationContinuityFixture()
      ..status = 'restored'
      ..clockNow = 100000
      ..accessExpiry = 101000
      ..entries = [
        {
          'entry_id': 'fixture',
          'service_name': 'Synthetic service',
          'capabilities': {'manage': true},
        },
      ];
    final admission = ValueNotifier(0);
    addTearDown(admission.dispose);
    late ReadWorkspaceController controller;
    var reads = 0;
    Completer<bool?>? pending;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: bridge,
          workspaceEnabled: true,
          clock: () => bridge.clockNow!,
          onWorkspaceReady: (value) => controller = value,
          organizationAdmissionChanges: admission,
          offlineReadiness: (_) {
            reads++;
            return pending?.future ?? Future.value(false);
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    final banner = find.byKey(const Key('offline-not-ready'));
    expect(banner, findsOneWidget);
    final before = reads;
    Future<void> tick() async {
      bridge.clockNow = bridge.clockNow! + 1000;
      await t.pump(const Duration(seconds: 1));
    }

    final expiry = pending = Completer<bool?>();
    await tick();
    expect(controller.store.sessionExpired(bridge.clockNow!), isTrue);
    expect(controller.sessionEnded, isFalse);
    expect(bridge.status, 'restored');
    expect(reads, before + 1, reason: 'the expiry edge is a real change');
    expect(banner, findsNothing);
    pending = null;
    expiry.complete(false);
    await t.pump();
    expect(banner, findsOneWidget);
    final duringExpiry = pending = Completer<bool?>();
    for (var i = 0; i < 3; i++) {
      await tick();
      expect(reads, before + 1, reason: 'no new access change');
      expect(banner, findsOneWidget);
      expect(find.text('Synthetic service'), findsOneWidget);
    }
    admission.value++;
    await t.pump();
    expect(reads, before + 2, reason: 'real admission still rechecks');
    pending = null;
    duringExpiry.complete(false);
    await t.pump();
    expect(banner, findsOneWidget);

    bridge.accessExpiry = 150000;
    final renewed = pending = Completer<bool?>();
    await tick();
    expect(controller.store.sessionExpired(bridge.clockNow!), isFalse);
    expect(reads, before + 3, reason: 'renewed access also rechecks');
    expect(banner, findsNothing);
    pending = null;
    renewed.complete(true);
    await t.pump();
    await tick();
    expect(reads, before + 3);
    expect(banner, findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('native readiness banner waits for a definitive current result', (
    t,
  ) async {
    final b = Bridge()..status = 'restored';
    final changes = ValueNotifier<int>(0);
    addTearDown(changes.dispose);
    bool? ready = true;
    Completer<bool?>? held;
    var reads = 0;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          workspaceEnabled: true,
          clock: () => 100000,
          cachedOrganizationChanges: changes,
          offlineReadiness: (owner) {
            expect(owner, 'synthetic');
            reads++;
            return held?.future ?? Future.value(ready);
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    final banner = find.byKey(const Key('offline-not-ready'));
    expect(reads, greaterThan(0));
    expect(banner, findsNothing);

    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    final resume = held = Completer<bool?>();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    expect(banner, findsNothing);
    resume.complete(null); // no current mount/catalog during reopen
    held = null;
    await t.pumpAndSettle();
    expect(banner, findsNothing);

    ready = false; // current, completed catalog proves missing usable seeds
    changes.value++;
    await t.pumpAndSettle();
    expect(banner, findsOneWidget);

    final stale = held = Completer<bool?>();
    changes.value++;
    await t.pump();
    expect(
      banner,
      findsNothing,
      reason: 'a previous negative is not proof while checking',
    );
    ready = true;
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    held = null;
    stale.complete(false);
    await t.pumpAndSettle();
    expect(
      banner,
      findsNothing,
      reason: 'a negative from before focus changed is stale',
    );
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('mounted Codes uses admitted pins when restored becomes paused', (
    t,
  ) async {
    final b = _OrganizationContinuityFixture()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [
        {
          'entry_id': 'a',
          'service_name': 'Alpha',
          'capabilities': {'manage': true},
        },
        {
          'entry_id': 'z',
          'service_name': 'Zulu',
          'capabilities': {'manage': true},
        },
      ]
      ..cloud = {
        'revision': 4,
        'tags': [],
        'ranking': [],
        'entries': [
          {'entryId': 'a', 'pinned': true, 'tagIds': []},
        ],
      };
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          workspaceEnabled: true,
          clock: () => 100000,
          cachedOrganizationRead: (owner) => owner == 'synthetic'
              ? CachedOrganizationView(
                  jsonEncode({
                    'revision': 3,
                    'tags': [],
                    'ranking': [],
                    'entries': [
                      {'entryId': 'z', 'pinned': true, 'tagIds': []},
                    ],
                  }),
                )
              : null,
        ),
      ),
    );
    await t.pumpAndSettle();
    final reads = b.organizationReads;
    expect(reads, greaterThan(0));
    expect(
      readingOrder(t, find.text('Alpha')),
      lessThan(readingOrder(t, find.text('Zulu'))),
    );
    b.status = 'session-paused';
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(
      readingOrder(t, find.text('Zulu')),
      lessThan(readingOrder(t, find.text('Alpha'))),
    );
    expect(find.byIcon(Icons.push_pin), findsOneWidget);
    final shell = t.widget<ProductShell>(find.byType(ProductShell));
    // Never read-only: the admitted pins stay editable while paused.
    expect(shell.organizationBusy, isFalse);
    expect(b.organizationReads, reads);
    expect(b.organizationWrites, 0);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'restored Codes applies a reconciled organization only for its current scope',
    (t) async {
      final b = _OrganizationContinuityFixture()
        ..status = 'restored'
        ..clockNow = 100000
        ..entries = [
          {
            'entry_id': 'a',
            'service_name': 'Alpha',
            'capabilities': {'manage': true},
          },
          {
            'entry_id': 'z',
            'service_name': 'Zulu',
            'capabilities': {'manage': true},
          },
        ]
        ..cloud = {
          'revision': 1,
          'tags': [],
          'ranking': [],
          'entries': [
            {'entryId': 'a', 'pinned': true, 'tagIds': []},
          ],
        };
      final scope = Object();
      final result =
          ValueNotifier<({String owner, Object scope, String body})?>(null);
      addTearDown(result.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            clock: () => 100000,
            organizationAdmission: () => (owner: 'synthetic', token: scope),
            reconciledOrganization: result,
          ),
        ),
      );
      await t.pumpAndSettle();
      bool zuluFirst() =>
          readingOrder(t, find.text('Zulu')) <
          readingOrder(t, find.text('Alpha'));
      expect(zuluFirst(), isFalse);
      final winner = jsonEncode({
        'revision': 2,
        'tags': [],
        'ranking': [],
        'entries': [
          {'entryId': 'z', 'pinned': true, 'tagIds': []},
        ],
      });
      result.value = (owner: 'synthetic', scope: Object(), body: winner);
      await t.pumpAndSettle();
      expect(zuluFirst(), isFalse);
      result.value = (owner: 'synthetic', scope: scope, body: winner);
      await t.pumpAndSettle();
      expect(zuluFirst(), isTrue);
      result.value = (
        owner: 'synthetic',
        scope: scope,
        body: jsonEncode(b.cloud),
      );
      await t.pumpAndSettle();
      expect(zuluFirst(), isTrue);
      await t.pumpWidget(const SizedBox());
    },
  );
  for (final startsAdmitted in [true, false]) {
    testWidgets(
      'matching first admission gets one fresh scoped GET admitted=$startsAdmitted',
      (t) async {
        final first = Completer<SessionResponse>();
        final b = _OrganizationContinuityFixture()
          ..status = 'restored'
          ..clockNow = 100000
          ..firstOrganization = startsAdmitted ? null : first
          ..entries = [
            {
              'entry_id': 'z',
              'service_name': 'Zulu',
              'capabilities': {'manage': true},
            },
          ]
          ..cloud = {
            'revision': 4,
            'tags': [],
            'ranking': [],
            'entries': [
              {'entryId': 'z', 'pinned': true, 'tagIds': []},
            ],
          };
        final admission = ValueNotifier<Object?>(
          startsAdmitted ? Object() : null,
        );
        await t.pumpWidget(
          MaterialApp(
            home: BrowserAccountPage(
              bridge: b,
              workspaceEnabled: true,
              clock: () => 100000,
              organizationAdmissionChanges: admission,
              organizationAdmission: () {
                final token = admission.value;
                return token == null
                    ? null
                    : (owner: 'synthetic', token: token);
              },
            ),
          ),
        );
        await t.pump();
        await t.pump();
        expect(b.organizationReads, 1);
        if (!startsAdmitted) {
          admission.value = Object();
          first.complete(const SessionResponse(409, '{}'));
        }
        await t.pumpAndSettle();
        expect(b.organizationReads, startsAdmitted ? 1 : 2);
        expect(find.byIcon(Icons.push_pin), findsOneWidget);
        await t.pumpWidget(const SizedBox());
        admission.dispose();
      },
    );
  }
  for (final replaceWhileQueued in [false, true]) {
    testWidgets(
      'completed pre-admission GET is replaced with fresh pins replace=$replaceWhileQueued',
      (t) async {
        Map<String, dynamic> document(int revision, String pin) => {
          'revision': revision,
          'tags': [],
          'ranking': [],
          'entries': [
            {'entryId': pin, 'pinned': true, 'tagIds': []},
          ],
        };
        final b = _OrganizationContinuityFixture()
          ..status = 'restored'
          ..clockNow = 100000
          ..entries = [
            {
              'entry_id': 'a',
              'service_name': 'Alpha',
              'capabilities': {'manage': true},
            },
            {
              'entry_id': 'z',
              'service_name': 'Zulu',
              'capabilities': {'manage': true},
            },
          ]
          ..cloud = document(3, 'a');
        final admission = ValueNotifier<Object?>(null);
        final queriedTokens = <Object?>[];
        b.onOrganizationGet = () => queriedTokens.add(admission.value);
        await t.pumpWidget(
          MaterialApp(
            home: BrowserAccountPage(
              bridge: b,
              workspaceEnabled: true,
              clock: () => 100000,
              organizationAdmissionChanges: admission,
              organizationAdmission: () {
                final token = admission.value;
                return token == null
                    ? null
                    : (owner: 'synthetic', token: token);
              },
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(queriedTokens, [null]);
        expect(
          readingOrder(t, find.text('Alpha')),
          lessThan(readingOrder(t, find.text('Zulu'))),
        );
        b.cloud = document(4, 'z');
        final original = Object();
        admission.value = original;
        if (replaceWhileQueued) admission.value = Object();
        final current = admission.value;
        await t.pumpAndSettle();
        expect(queriedTokens, [null, current]);
        expect(identical(current, original), !replaceWhileQueued);
        expect(
          readingOrder(t, find.text('Zulu')),
          lessThan(readingOrder(t, find.text('Alpha'))),
        );
        expect(find.byIcon(Icons.push_pin), findsOneWidget);
        await t.pumpWidget(const SizedBox());
        admission.dispose();
      },
    );
  }
  testWidgets(
    'a queued native projection leaves live-only preferences intact',
    (t) async {
      await t.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final bridge = Bridge()
        ..status = 'restored'
        ..entries = [
          {
            'entry_id': 'local',
            'service_name': 'Local account',
            'capabilities': {'manage': true},
          },
          {
            'entry_id': 'remote',
            'service_name': 'Shared account',
            'capabilities': {'manage': false},
          },
        ]
        ..cloud = {
          'revision': 4,
          'tags': [
            {'id': 't', 'label': 'Original tag'},
          ],
          'ranking': [],
          'entries': [
            {
              'entryId': 'remote',
              'pinned': true,
              'tagIds': ['t'],
            },
          ],
        };
      var queueWrites = 0;
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: bridge,
            workspaceEnabled: true,
            cachedOrganizationRead: (_) => CachedOrganizationView(
              jsonEncode({
                'revision': 4,
                'tags': [
                  {'id': 't', 'label': 'Queued rename'},
                ],
                'ranking': [],
                'entries': [
                  {
                    'entryId': 'local',
                    'pinned': false,
                    'tagIds': ['t'],
                  },
                ],
              }),
              ownedEntryIds: {'local'},
              preferWhenRestored: true,
              enqueue: (_) async {
                queueWrites++;
                return true;
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final shell = t.widget<ProductShell>(find.byType(ProductShell));
      final org = shell.organization!;
      expect(org.tags.single.label, 'Queued rename');
      expect(org.preferencesFor('remote').pinned, isTrue);
      expect(org.preferencesFor('remote').tagIds, {'t'});
      await t.longPress(find.text('Shared account'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Unpin'));
      await t.pumpAndSettle();
      expect(queueWrites, 0);
      expect(bridge.attemptedOrganizationWrites, 0);
      final after = t.widget<ProductShell>(find.byType(ProductShell));
      expect(after.organization!.preferencesFor('remote').pinned, isTrue);
    },
  );

  testWidgets(
    'cloud organization restores private tags pins and automatic recent ranking without controls',
    (t) async {
      await t.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final b = Bridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..entries = [
          {
            'entry_id': 'first',
            'service_name': 'First',
            'capabilities': {'manage': true},
          },
          {
            'entry_id': 'second',
            'service_name': 'Second',
            'capabilities': {'manage': false},
          },
        ]
        ..cloud = {
          'revision': 4,
          'tags': [
            {'id': 'tag', 'label': 'Work'},
          ],
          'entries': [
            {
              'entryId': 'first',
              'pinned': false,
              'tagIds': ['tag'],
            },
            {'entryId': 'second', 'pinned': true, 'tagIds': []},
          ],
          'ranking': [
            {'entryId': 'first', 'score': 5},
          ],
        };
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            clock: () => 100000,
            accountOnly: true,
            workspaceEnabled: true,
            loginEnabled: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Reset copy counts'), findsNothing);
      expect(find.textContaining('confirmed copies'), findsNothing);
      expect(find.textContaining('Sort:'), findsNothing);
      expect(find.text('Work'), findsOneWidget);
      expect(
        readingOrder(t, find.text('Second')),
        lessThan(readingOrder(t, find.text('First'))),
      );
      await t.longPress(find.text('Second'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Unpin'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Clear selection'));
      await t.pumpAndSettle();
      expect(b.organizationWrites, 1);
      expect(
        readingOrder(t, find.text('First')),
        lessThan(readingOrder(t, find.text('Second'))),
      );
      await signOut(t);
      await t.pumpAndSettle();
      expect(find.text('Work'), findsNothing);
    },
  );
  testWidgets(
    'native frequency uses cached order and only one fresh ranking per view',
    (t) async {
      final first = Completer<SessionResponse>();
      const rankScope = (owner: 'synthetic', install: 'fixture', epoch: 0);
      final admission = ValueNotifier<Object?>(null);
      addTearDown(admission.dispose);
      final b = _OrganizationContinuityFixture()
        ..status = 'restored'
        ..clockNow = 200000
        ..firstOrganization = first
        ..entries = [
          {
            'entry_id': 'a',
            'service_name': 'Alpha',
            'capabilities': {'manage': true},
          },
          {
            'entry_id': 'z',
            'service_name': 'Zulu',
            'capabilities': {'manage': true},
          },
        ]
        ..codes = [
          {
            'entryId': 'z',
            'code': '987654',
            'receivedAt': 75000,
            'expiresAt': 230000,
          },
        ];
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      Map<String, Object?> doc(
        String id, {
        int revision = 1,
        List<Object?> tags = const [],
      }) => {
        'revision': revision,
        'entries': [],
        'tags': tags,
        'ranking': [
          {'entryId': id, 'score': 10},
        ],
      };
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: true,
            clock: () => 200000,
            initialCodesFrequency: (owner) async =>
                (scope: rankScope, scores: {'z': 8.0}, current: () => true),
            onWorkspaceReady: (controller) =>
                controller.setCodesFrequencyScope(rankScope),
            organizationAdmissionChanges: admission,
            organizationAdmission: () => admission.value == null
                ? null
                : (owner: 'synthetic', token: admission.value!),
          ),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      bool alphaFirst() =>
          readingOrder(t, find.text('Alpha')) <
          readingOrder(t, find.text('Zulu'));
      expect(
        alphaFirst(),
        isFalse,
        reason: 'cached frequency is present before the first network ranking',
      );
      expect(b.organizationReads, 1);
      first.complete(SessionResponse(200, jsonEncode(doc('a'))));
      await t.pumpAndSettle();
      expect(alphaFirst(), isTrue);
      final before = b.organizationReads;
      b.cloud = doc(
        'z',
        revision: 2,
        tags: [
          {'id': 'tag', 'label': 'Fresh tag'},
        ],
      );
      await t.tap(find.text('987 654'));
      await t.pumpAndSettle();
      expect(b.copyReceipts, 1);
      expect(
        b.organizationReads,
        before,
        reason: 'a receipt does not fetch another rank',
      );
      expect(alphaFirst(), isTrue);
      admission.value = Object();
      await t.pumpAndSettle();
      expect(b.organizationReads, greaterThan(before));
      expect(
        t
            .widget<ProductShell>(find.byType(ProductShell))
            .organization
            ?.tags
            .single
            .label,
        'Fresh tag',
      );
      expect(
        alphaFirst(),
        isTrue,
        reason: 'an ordinary organization refresh only replaces metadata',
      );
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('clipboard failure never submits a ranking receipt', (t) async {
    final b = privateBridge(100000)
      ..entries = [
        {
          'entry_id': 'e',
          'service_name': 'Example',
          'capabilities': {'manage': true},
        },
      ]
      ..codes = [
        {
          'entryId': 'e',
          'code': '112233',
          'receivedAt': 99000,
          'expiresAt': 110000,
        },
      ];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'denied');
        }
        return null;
      },
    );
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          clock: () => 100000,
          accountOnly: true,
          workspaceEnabled: true,
          loginEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    final button = t.widget<IconButton>(
      find.byKey(const ValueKey('copy-button-entry/e/99000')),
    );
    button.onPressed!();
    await t.pumpAndSettle();
    expect(b.copyReceipts, 0);
    expect(find.text('Could not copy code.'), findsOneWidget);
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
  });
  testWidgets('late copy receipt after clear cannot reload cloud state', (
    t,
  ) async {
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => null,
    );
    addTearDown(
      () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final pending = Completer<SessionResponse>();
    final b = privateBridge(100000)
      ..pendingReceipt = pending
      ..entries = [
        {
          'entry_id': 'e',
          'service_name': 'Example',
          'capabilities': {'manage': true},
        },
      ]
      ..codes = [
        {
          'entryId': 'e',
          'code': '112233',
          'receivedAt': 99000,
          'expiresAt': 110000,
        },
      ];
    await t.binding.setSurfaceSize(const Size(800, 1400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          clock: () => 100000,
          accountOnly: true,
          workspaceEnabled: true,
          loginEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    final before = b.organizationReads;
    final button = t.widget<IconButton>(
      find.byKey(const ValueKey('copy-button-entry/e/99000')),
    );
    button.onPressed!();
    await t.pump();
    expect(b.copyReceipts, 1);
    await signOut(t);
    await t.pumpAndSettle();
    pending.complete(const SessionResponse(200, '{"accepted":true}'));
    await t.pumpAndSettle();
    expect(b.organizationReads, before);
    expect(find.text('Organize your entries'), findsNothing);
  });
  testWidgets('organization401 clears codes and cloud editor', (t) async {
    final b = privateBridge(100000)..organizationDenied = true;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          clock: () => 100000,
          accountOnly: true,
          workspaceEnabled: true,
          loginEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('654 321'), findsNothing);
    expect(find.text('Organize your entries'), findsNothing);
  });
  testWidgets(
    'stale cloud edit reports conflict and restores server preferences',
    (t) async {
      await t.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final b = Bridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..conflict = true
        ..entries = [
          {
            'entry_id': 'e',
            'service_name': 'Example',
            'capabilities': {'manage': true},
          },
        ]
        ..cloud = {
          'revision': 2,
          'tags': [],
          'entries': [
            {'entryId': 'e', 'pinned': false, 'tagIds': []},
          ],
          'ranking': [],
        };
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            clock: () => 100000,
            accountOnly: true,
            workspaceEnabled: true,
            loginEnabled: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.longPress(find.text('Example'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Pin'));
      await t.pumpAndSettle();
      expect(find.byTooltip('Pin'), findsOneWidget);
      expect(find.byTooltip('Unpin'), findsNothing);
      expect(
        find.textContaining("Couldn't save your pins and tags"),
        findsOneWidget,
      );
    },
  );
  testWidgets(
    'a fresh pin failure is dismissible and a successful retry clears it',
    (t) async {
      await t.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final b = Bridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..conflict = true
        ..entries = [
          {
            'entry_id': 'e',
            'service_name': 'Example',
            'capabilities': {'manage': true},
          },
        ]
        ..cloud = {
          'revision': 2,
          'tags': [],
          'entries': [
            {'entryId': 'e', 'pinned': false, 'tagIds': []},
          ],
          'ranking': [],
        };
      await t.pumpWidget(
        RepaintBoundary(
          key: const Key('shot-root'),
          child: MaterialApp(
            theme: otpandaTheme(),
            home: BrowserAccountPage(
              bridge: b,
              clock: () => 100000,
              accountOnly: true,
              workspaceEnabled: true,
              loginEnabled: true,
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.longPress(find.text('Example'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Pin'));
      await t.pumpAndSettle();
      final notice = find.byKey(const Key('organization-message'));
      expect(notice, findsOneWidget);
      expect(find.byTooltip('Pin'), findsOneWidget);

      b.conflict = false;
      await t.tap(find.byTooltip('Pin'));
      await t.pumpAndSettle();
      expect(b.organizationWrites, 1);
      expect((b.cloud['entries'] as List).single['pinned'], isTrue);
      expect(find.byTooltip('Unpin'), findsOneWidget);
      expect(
        notice,
        findsNothing,
        reason: 'the successful retry saved the pin',
      );

      b.conflict = true;
      await t.tap(find.byTooltip('Unpin'));
      await t.pumpAndSettle();
      expect(b.organizationWrites, 1);
      expect(find.byTooltip('Unpin'), findsOneWidget);
      expect(notice, findsOneWidget, reason: 'a new failure shows again');
      final codesHost = t.widget<ProductShell>(find.byType(ProductShell));
      if (Platform.environment['THEME_SHOTS'] != null) {
        await shot(t, 'otp669-operation-notice-before-dismiss');
      }
      await t.tap(
        find.descendant(of: notice, matching: find.byTooltip('Dismiss')),
      );
      await t.pumpAndSettle();
      expect(notice, findsNothing);
      expect(
        t.widget<ProductShell>(find.byType(ProductShell)),
        same(codesHost),
        reason: 'only the feedback view needs to rebuild on dismissal',
      );
      if (Platform.environment['THEME_SHOTS'] != null) {
        await shot(t, 'otp669-operation-notice-after-dismiss');
      }
    },
  );
  for (final unrelatedSave in ['different pin target', 'Details tags']) {
    testWidgets(
      'only the matching Pin retry clears its failure: $unrelatedSave',
      (t) async {
        await t.binding.setSurfaceSize(const Size(800, 1600));
        addTearDown(() => t.binding.setSurfaceSize(null));
        final b = Bridge()
          ..status = 'restored'
          ..clockNow = 100000
          ..conflict = true
          ..entries = [
            {
              'entry_id': 'a',
              'service_name': 'First account',
              'capabilities': {'manage': true},
            },
            {
              'entry_id': 'b',
              'service_name': 'Second account',
              'capabilities': {'manage': true},
            },
          ]
          ..cloud = {
            'revision': 2,
            'tags': [
              {'id': 'work', 'label': 'Work'},
            ],
            'entries': [
              {
                'entryId': 'a',
                'pinned': false,
                'tagIds': ['work'],
              },
              {'entryId': 'b', 'pinned': false, 'tagIds': []},
            ],
            'ranking': [],
          };
        await t.pumpWidget(
          MaterialApp(
            home: BrowserAccountPage(
              bridge: b,
              clock: () => 100000,
              accountOnly: true,
              workspaceEnabled: true,
              loginEnabled: true,
              entryEditEnabled: true,
            ),
          ),
        );
        await t.pumpAndSettle();
        Future<void> select(String label) async {
          final clear = find.byTooltip('Clear selection');
          if (clear.evaluate().isNotEmpty) {
            await t.tap(clear);
            await t.pumpAndSettle();
          }
          await t.longPress(find.text(label));
          await t.pumpAndSettle();
        }

        final notice = find.byKey(const Key('organization-message'));
        await select('First account');
        await t.tap(find.byTooltip('Pin'));
        await t.pumpAndSettle();
        expect(notice, findsOneWidget);
        b.conflict = false;
        if (unrelatedSave == 'different pin target') {
          await select('Second account');
          await t.tap(find.byTooltip('Pin'));
          await t.pumpAndSettle();
          expect(find.byTooltip('Unpin'), findsOneWidget);
        } else {
          await t.tap(find.byTooltip('Details'));
          await t.pumpAndSettle();
          await t.tap(find.byKey(const Key('entry-edit')));
          await t.pumpAndSettle();
          await t.tap(find.byTooltip('Remove Work'));
          await t.pumpAndSettle();
          await t.tap(find.byKey(const Key('entry-save')));
          await t.pumpAndSettle();
          final back = find.byTooltip('Back to codes');
          if (back.evaluate().isNotEmpty) {
            await t.tap(back);
            await t.pumpAndSettle();
          }
        }
        expect(b.organizationWrites, 1);
        expect(
          notice,
          findsOneWidget,
          reason: 'an unrelated success cannot clear the pin failure',
        );
        await select('First account');
        await t.tap(find.byTooltip('Pin'));
        await t.pumpAndSettle();
        expect(b.organizationWrites, 2);
        expect(notice, findsNothing, reason: 'the matching retry succeeded');
      },
    );
  }

  testWidgets('a newer organization notice survives a matching Pin retry', (
    t,
  ) async {
    await t.binding.setSurfaceSize(const Size(800, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final rollbacks = ValueNotifier<int>(0);
    addTearDown(rollbacks.dispose);
    final b = TagDialogBridge('ordinary')
      ..status = 'restored'
      ..clockNow = 100000
      ..conflict = true
      ..entries = [
        {
          'entry_id': 'a',
          'service_name': 'First account',
          'capabilities': {'manage': true},
        },
      ]
      ..cloud = {
        'revision': 2,
        'tags': [],
        'entries': [
          {'entryId': 'a', 'pinned': false, 'tagIds': []},
        ],
        'ranking': [],
      };
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          clock: () => 100000,
          accountOnly: true,
          workspaceEnabled: true,
          loginEnabled: true,
          organizationRollbacks: rollbacks,
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.longPress(find.text('First account'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Pin'));
    await t.pumpAndSettle();
    expect(
      find.textContaining("Couldn't save your pins and tags."),
      findsOneWidget,
    );

    b.conflict = false;
    final pending = b.holdWrite = Completer<void>();
    await t.tap(find.byTooltip('Pin'));
    await t.pump();
    expect(b.organizationWrites, 1);
    rollbacks.value++;
    await t.pump();
    final newer = find.textContaining(
      'Some changes made offline could not be synced',
    );
    expect(newer, findsOneWidget);
    pending.complete();
    await t.pumpAndSettle();
    expect(find.byTooltip('Unpin'), findsOneWidget);
    expect(newer, findsOneWidget);
  });

  for (final previouslyPinned in [false, true]) {
    testWidgets(
      'accepted pin write with a differing current pin: $previouslyPinned',
      (t) async {
        t.view.physicalSize = const Size(390, 820);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final b = PinReadbackBridge('newer pin')
          ..status = 'restored'
          ..clockNow = 100000
          ..entries = [
            {
              'entry_id': 'a',
              'service_name': 'Example',
              'capabilities': {'manage': true},
            },
          ]
          ..cloud = {
            'revision': 2,
            'tags': [],
            'entries': [
              {'entryId': 'a', 'pinned': previouslyPinned, 'tagIds': []},
            ],
            'ranking': [],
          };
        await t.pumpWidget(
          RepaintBoundary(
            key: const Key('shot-root'),
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: otpandaTheme(),
              home: BrowserAccountPage(
                bridge: b,
                clock: () => 100000,
                accountOnly: true,
                workspaceEnabled: true,
                loginEnabled: true,
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        await t.longPress(find.text('Example'));
        await t.pumpAndSettle();
        final action = previouslyPinned ? 'Unpin' : 'Pin';
        final after = previouslyPinned ? 'Pin' : 'Unpin';
        await t.tap(find.byTooltip(action));
        await t.pumpAndSettle();
        expect(b.organizationWrites, 1);
        expect(b.attemptedOrganizationWrites, 1, reason: 'no automatic retry');
        expect(b.readbackAttempts, greaterThan(0));
        expect(
          find.byTooltip(action),
          findsOneWidget,
          reason: 'show the current pin',
        );
        expect(find.byTooltip(after), findsNothing);
        final notice = find.text(
          "Couldn't keep your pin change. The current pins are shown.",
        );
        expect(notice, findsOneWidget);
        final card = find.byKey(const Key('organization-message'));
        final dismiss = find.descendant(
          of: card,
          matching: find.byTooltip('Dismiss'),
        );
        expect(dismiss, findsOneWidget);
        if (!previouslyPinned) {
          if (Platform.environment['THEME_SHOTS'] != null) {
            await shot(t, 'pin-current-value-not-kept');
          }
          await t.tap(dismiss);
          await t.pumpAndSettle();
          expect(notice, findsNothing);
          expect(b.attemptedOrganizationWrites, 1);
          expect(find.byTooltip(action), findsOneWidget);
        }
        await t.tap(find.byTooltip(action));
        await t.pumpAndSettle();
        expect(b.organizationWrites, 2);
        expect(find.byTooltip(after), findsOneWidget);
        expect(notice, findsNothing);
      },
    );
  }

  for (final (readback, hasReceipt) in [
    ('unavailable', true),
    ('throw', true),
    ('denied', true),
    ('wait', true),
    ('prior-info', true),
    ('matching-retry', true),
    ('unavailable', false),
  ]) {
    testWidgets('Pin readback notice: $readback, server receipt=$hasReceipt', (
      t,
    ) async {
      await t.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final rollbacks = ValueNotifier<int>(0);
      addTearDown(rollbacks.dispose);
      final b =
          (readback == 'prior-info'
                ? _PinReadbackWithGoogleNotice()
                : PinReadbackBridge(readback, hasReceipt: hasReceipt))
            ..status = 'restored'
            ..clockNow = 100000
            ..entries = [
              {
                'entry_id': 'a',
                'service_name': 'Example',
                'capabilities': {'manage': true},
              },
            ]
            ..cloud = {
              'revision': 2,
              'tags': [],
              'entries': [
                {'entryId': 'a', 'pinned': false, 'tagIds': []},
              ],
              'ranking': [],
            };
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            clock: () => 100000,
            accountOnly: true,
            workspaceEnabled: true,
            loginEnabled: true,
            organizationRollbacks: rollbacks,
          ),
        ),
      );
      await t.pumpAndSettle();
      final existingInfo = find.text('Google connected.');
      if (readback == 'prior-info') {
        expect(existingInfo, findsOneWidget);
      }
      await t.longPress(find.text('Example'));
      await t.pumpAndSettle();
      if (readback == 'matching-retry') {
        b.conflict = true;
        await t.tap(find.byTooltip('Pin'));
        await t.pumpAndSettle();
        expect(
          find.textContaining("Couldn't save your pins and tags."),
          findsOneWidget,
        );
        b.conflict = false;
      }
      await t.tap(find.byTooltip('Pin'));
      if (readback == 'wait') {
        await t.pump();
        expect(b.readbackAttempts, 1);
        rollbacks.value++;
        await t.pump();
        b.pendingReadback.complete(const SessionResponse(503, '{}'));
      }
      await t.pumpAndSettle();
      final expectedAttempts = readback == 'matching-retry' ? 2 : 1;
      expect(b.attemptedOrganizationWrites, expectedAttempts);
      expect(b.organizationWrites, 1);
      expect(b.readbackAttempts, greaterThan(0));
      final notice = find.text(
        "Couldn't confirm your pin change. Refresh to see what's pinned.",
      );
      if (readback == 'denied') {
        expect(find.text('Example'), findsNothing);
        expect(notice, findsNothing);
      } else if (readback == 'wait') {
        expect(
          find.textContaining('Some changes made offline could not be synced'),
          findsOneWidget,
        );
        expect(notice, findsNothing);
      } else if (readback == 'prior-info') {
        expect(existingInfo, findsOneWidget);
        expect(notice, findsNothing);
      } else if (!hasReceipt) {
        expect(notice, findsNothing);
      } else {
        expect(
          notice,
          findsOneWidget,
          reason: 'accepted write and failed read are different outcomes',
        );
        expect(
          find.textContaining("Couldn't reach the server to save your pins"),
          findsNothing,
        );
        final card = find.byKey(const Key('organization-message'));
        await t.tap(
          find.descendant(of: card, matching: find.byTooltip('Dismiss')),
        );
        await t.pumpAndSettle();
        expect(notice, findsNothing);
        expect(b.attemptedOrganizationWrites, expectedAttempts);
      }
    });
  }

  testWidgets(
    'a refused tag delete shows the failure in the dialog, not the page',
    (t) async {
      await t.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final b = Bridge()
        ..status = 'restored'
        ..clockNow = 100000
        ..conflict = true
        ..entries = [
          {
            'entry_id': 'e',
            'service_name': 'Example',
            'capabilities': {'manage': true},
          },
        ]
        ..cloud = {
          'revision': 2,
          'tags': [
            {'id': 'w', 'label': 'Work'},
          ],
          'entries': [
            {'entryId': 'e', 'pinned': false, 'tagIds': []},
          ],
          'ranking': [],
        };
      await t.pumpWidget(
        MaterialApp(
          home: BrowserAccountPage(
            bridge: b,
            clock: () => 100000,
            accountOnly: true,
            workspaceEnabled: true,
            loginEnabled: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.longPress(find.text('Example'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Tags'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Delete Work'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, 'Delete'));
      await t.pumpAndSettle();
      expect(b.attemptedOrganizationWrites, 1);
      expect(
        find.textContaining("Couldn't delete the tag Work"),
        findsOneWidget,
      );
      // The server detail sits behind the error card's Details expansion.
      await t.tap(
        find.descendant(
          of: find.byKey(const Key('tags-failure')),
          matching: find.text('Details'),
        ),
      );
      await t.pumpAndSettle();
      expect(
        find.textContaining("The server didn't accept the change"),
        findsOneWidget,
      );
      expect(
        find.textContaining("Couldn't save your pins and tags"),
        findsNothing,
      );
      expect(find.text('Work'), findsWidgets, reason: 'rolled back');
    },
  );
  for (final scenario in [
    'lost reply',
    'closed during save',
    'failed reload',
    'new revision',
    'cached revision',
    'epoch change',
    'selection change',
    'queued',
    'lost retry reply',
    'deliberate conflict',
  ]) {
    testWidgets('tag rename: $scenario', (t) async {
      await t.binding.setSurfaceSize(const Size(390, 820));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final b = TagDialogBridge(scenario)
        ..status = 'restored'
        ..clockNow = 100000
        ..entries = [
          {
            'entry_id': 'e',
            'service_name': 'Example',
            'capabilities': {'manage': true},
          },
        ]
        ..cloud = {
          'revision': 2,
          'tags': [
            {'id': 'w', 'label': 'Work'},
          ],
          'entries': [
            {'entryId': 'e', 'pinned': false, 'tagIds': []},
          ],
          'ranking': [],
        };
      late ReadWorkspaceController workspace;
      Widget page(Object identity) => MaterialApp(
        theme: otpandaTheme(),
        home: BrowserAccountPage(
          bridge: b,
          sharingIdentity: identity,
          onWorkspaceReady: (value) => workspace = value,
          clock: () => 100000,
          accountOnly: true,
          workspaceEnabled: true,
          loginEnabled: true,
        ),
      );
      await t.pumpWidget(page(1));
      await t.pumpAndSettle();
      await t.longPress(find.text('Example'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Tags'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Rename Work'));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField).last, 'Personal');
      final closesEarly = scenario == 'closed during save';
      final crossesEpoch = scenario == 'epoch change';
      final changesSelection = scenario == 'selection change';
      if (closesEarly || crossesEpoch || changesSelection) {
        b.holdWrite = Completer<void>();
      }
      await t.tap(find.widgetWithText(FilledButton, 'Save'));
      await t.pumpAndSettle();
      if (closesEarly) {
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        expect(find.textContaining('Manage tags for'), findsNothing);
        b.holdWrite!.complete();
        await t.pumpAndSettle();
      }
      if (crossesEpoch || changesSelection) {
        if (crossesEpoch) {
          await t.pumpWidget(page(2));
        } else {
          workspace.applyEntryRemoval('e');
        }
        await t.pumpAndSettle();
        expect(find.textContaining('This selection changed'), findsOneWidget);
        b.holdWrite!.complete();
        await t.pumpAndSettle();
        expect(b.attemptedOrganizationWrites, 1);
        expect(find.byTooltip('Rename Work'), findsNothing);
        return;
      }
      if (scenario == 'queued') {
        expect(b.attemptedOrganizationWrites, 1);
        expect(
          find.textContaining('Saved on this device for sync'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('tag-check-needed')), findsNothing);
        return;
      }
      final lostRetry = scenario == 'lost retry reply';
      final expectedWrites = scenario == 'new revision' || lostRetry ? 2 : 1;
      expect(b.attemptedOrganizationWrites, expectedWrites);
      final tags = b.cloud['tags'] as List;
      if (scenario == 'lost reply' ||
          closesEarly ||
          lostRetry ||
          scenario == 'deliberate conflict') {
        if (lostRetry) {
          expect(b.sentRevisions, [2, 3]);
          expect(tags.first['label'], 'Work');
        } else {
          expect(
            tags.single['label'],
            'Personal',
            reason: 'the PUT reached the server',
          );
        }
        if (!closesEarly) {
          expect(
            find.textContaining("Couldn't confirm the tag change"),
            findsOneWidget,
          );
          await t.tap(
            find.descendant(
              of: find.byKey(const Key('tags-failure')),
              matching: find.byTooltip('Dismiss'),
            ),
          );
          await t.pumpAndSettle();
          await t.tap(find.text('Done'));
          await t.pumpAndSettle();
        }
        final checkNotice = find.byKey(const Key('tag-check-needed'));
        expect(checkNotice, findsOneWidget);
        expect(
          find.descendant(of: checkNotice, matching: find.byTooltip('Dismiss')),
          findsNothing,
        );
        if (scenario == 'deliberate conflict') {
          b.conflictOnDeliberateEdit = true;
          await t.tap(find.byTooltip('Tags'));
          await t.pumpAndSettle();
          await t.tap(find.byTooltip('Rename Work'));
          await t.pumpAndSettle();
          await t.enterText(find.byType(TextField).last, 'Second intent');
          await t.tap(find.widgetWithText(FilledButton, 'Save'));
          await t.pumpAndSettle();
          expect(b.attemptedOrganizationWrites, 2, reason: 'no silent rebase');
          expect(b.sentRevisions, [2, 2]);
          expect(
            find.textContaining("Couldn't rename the tag Work"),
            findsOneWidget,
          );
          expect(
            find.byTooltip('Rename Personal'),
            findsOneWidget,
            reason: 'the refreshed server list is visible',
          );
          return;
        }
        b.failCheck = true;
        await t.tap(find.text('Check tags'));
        await t.pumpAndSettle();
        expect(
          checkNotice,
          findsOneWidget,
          reason: 'a failed check leaves the advisory',
        );
        b.failCheck = false;
        b.cached = true;
        await t.tap(find.text('Check tags'));
        await t.pumpAndSettle();
        expect(
          checkNotice,
          findsOneWidget,
          reason: 'a device-cached check leaves the advisory',
        );
        b.cached = false;
        if (lostRetry) {
          await t.tap(find.text('Check tags'));
          await t.pumpAndSettle();
          expect(
            checkNotice,
            findsOneWidget,
            reason: 'the current server revision is the revision actually used by the second PUT',
          );
          final tagAction = t.widget<IconButton>(
            find.byWidgetPredicate(
              (w) => w is IconButton && w.tooltip == 'Tags',
            ),
          );
          expect(
            tagAction.onPressed,
            isNotNull,
            reason: 'a deliberate later edit is available',
          );
          // The server revision moves later, so this stale PUT cannot commit
          // after the check. The result does not claim our rename won.
          b.cloud = {...b.cloud, 'revision': 4};
        }
        await t.tap(find.text('Check tags'));
        await t.pumpAndSettle();
        expect(checkNotice, findsNothing);
        await t.tap(find.byTooltip('Tags'));
        await t.pumpAndSettle();
        expect(
          find.byTooltip(lostRetry ? 'Rename Work' : 'Rename Personal'),
          findsOneWidget,
        );
        expect(b.attemptedOrganizationWrites, expectedWrites);
      } else if (scenario == 'cached revision') {
        expect(tags.single['label'], 'Work');
        expect(
          find.textContaining("Couldn't rename the tag Work"),
          findsOneWidget,
        );
      } else {
        expect(tags.first['label'], 'Personal');
        expect(find.byKey(const Key('tags-failure')), findsNothing);
        if (scenario == 'new revision') {
          expect(tags.last['label'], 'Other device');
          expect(b.sentRevisions, [2, 3]);
        } else {
          expect(b.rejectedPostWriteOrganizationReads, greaterThan(0));
        }
      }
    });
  }

  testWidgets('partial entry view does not shrink saved organization on PUT', (
    t,
  ) async {
    await t.binding.setSurfaceSize(const Size(800, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final b = Bridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [
        {
          'entry_id': 'visible',
          'service_name': 'Visible',
          'capabilities': {'manage': true},
        },
      ]
      ..cloud = {
        'revision': 2,
        'tags': [],
        'entries': [
          {'entryId': 'visible', 'pinned': false, 'tagIds': []},
          {'entryId': 'not-loaded', 'pinned': true, 'tagIds': []},
        ],
        'ranking': [],
      };
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: b,
          clock: () => 100000,
          accountOnly: true,
          workspaceEnabled: true,
          loginEnabled: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('not-loaded'), findsNothing);
    await t.longPress(find.text('Visible'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Pin'));
    await t.pumpAndSettle();
    expect(b.organizationWrites, 1);
    expect(
      (b.cloud['entries'] as List).any(
        (e) => e['entryId'] == 'not-loaded' && e['pinned'] == true,
      ),
      isTrue,
    );
  });

  testWidgets('only mounts the online sign-in requests on the codes page', (
    t,
  ) async {
    const approval = Key('test-pending-sign-ins');
    Widget page(String status) => MaterialApp(
      home: BrowserAccountPage(
        key: ValueKey(status),
        bridge: Bridge()..status = status,
        workspaceEnabled: true,
        accountOnly: true,
        pendingSignIns: const SizedBox(key: approval),
      ),
    );

    await t.pumpWidget(page('restored'));
    await t.pumpAndSettle();
    expect(find.byKey(approval), findsOneWidget);

    await t.pumpWidget(page('session-paused'));
    await t.pumpAndSettle();
    expect(find.byKey(approval), findsNothing);
    expect(find.byKey(const Key('product-top-bar')), findsOneWidget);
  });

  testWidgets('workspace transport loss hides approvals without losing Codes', (
    t,
  ) async {
    const approval = Key('test-pending-sign-ins');
    final bridge = Bridge()
      ..status = 'restored'
      ..clockNow = 100000
      ..entries = [
        {
          'entry_id': 'a',
          'service_name': 'Alpha',
          'capabilities': {'manage': true},
        },
      ];
    late ReadWorkspaceController controller;
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: bridge,
          workspaceEnabled: true,
          accountOnly: true,
          clock: () => bridge.clockNow!,
          pendingSignIns: const SizedBox(key: approval),
          onWorkspaceReady: (value) => controller = value,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byKey(approval), findsOneWidget);
    final refused = Completer<SessionResponse>()
      ..complete(const SessionResponse(503, '{}'));
    bridge.pendingSession = refused;
    bridge.clockNow = 116000;
    expect(controller.canRefresh, isTrue);
    await controller.refresh();
    await t.pumpAndSettle();
    expect(bridge.status, 'restored');
    expect(find.text('Alpha'), findsOneWidget);
    expect(find.byKey(approval), findsNothing);

    bridge.pendingSession = null;
    bridge.clockNow = 132000;
    expect(controller.canRefresh, isTrue);
    await controller.refresh();
    await t.pumpAndSettle();
    expect(find.byKey(approval), findsOneWidget);
    expect(find.text('Alpha'), findsOneWidget);
  });

  testWidgets(
    'a paused session degrades the settings page instead of replacing it',
    (t) async {
      final b = Bridge()..status = 'session-paused';
      await t.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: BrowserAccountPage(
            bridge: b,
            workspaceEnabled: false,
            accountOnly: true,
          ),
        ),
      );
      await t.pumpAndSettle();
      // The settings menu still renders; offline shows as a single status
      // card with the manual restore, not a replacement screen.
      expect(find.text('Settings'), findsWidgets);
      expect(find.text("You're offline."), findsOneWidget);
      expect(find.byKey(const Key('settings-offline')), findsOneWidget);
      await t.tap(find.text('Continue session'));
      await t.pumpAndSettle();
      expect(b.startedModes, ['restore']);
    },
  );
}

class ShellSharingTransport implements ManagementTransport {
  final paths = <String>[];
  @override
  Future<SessionResponse> request(
    String path,
    String method,
    Map<String, Object?>? body,
  ) async {
    paths.add(path);
    return SessionResponse(
      200,
      jsonEncode(
        path.endsWith('/invite/accept')
            ? {'ok': true, 'mode': 'allow', 'canDelegate': false}
            : path.endsWith('/invite/list')
            ? {
                'invites': Platform.environment['PENDING_SHARING'] == '1'
                    ? [
                        {
                          'inviteId': 'lost1',
                          'mode': 'all',
                          'canDelegate': false,
                          'createdAt': 1800000000000,
                          'expiresAt': 1800086400000,
                        },
                      ]
                    : [],
              }
            : path.endsWith('/contacts/list')
            ? {'contacts': []}
            : path.endsWith('/profiles/list')
            ? {'profiles': []}
            : {'entries': []},
      ),
    );
  }
}
