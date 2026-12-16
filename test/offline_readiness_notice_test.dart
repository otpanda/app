import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/session_contract.dart';

import 'package:otpanda_client/browser_session_contract.dart';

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
    final mono = FontLoader('CodeMono')
      ..addFont(
        Future.value(
          ByteData.sublistView(
            File('assets/fonts/CodeMono-Regular.ttf').readAsBytesSync(),
          ),
        ),
      );
    await mono.load();
    final icons = FontLoader('MaterialIcons')
      ..addFont(
        Future.value(
          ByteData.sublistView(
            File(
              '${Platform.environment['FLUTTER_ROOT'] ?? '/tmp/otp493-sdk/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
            ).readAsBytesSync(),
          ),
        ),
      );
    await icons.load();
  });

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

    // Real narrow-phone render for visual review: the notice and a usable
    // code must be visible together.
    final boundary = find
        .byType(BrowserAccountPage)
        .evaluate()
        .first
        .findAncestorRenderObjectOfType<RenderRepaintBoundary>();
    if (boundary != null) {
      final bytes = await t.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 2);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        return data!.buffer.asUint8List();
      });
      if (bytes != null && bytes.length > 2000) {
        File('/downloads/otp580-notice-narrow.png').writeAsBytesSync(bytes);
      }
    }
  });

  testWidgets('ready: no card', (t) async {
    final b = online();
    await pump(t, b, readiness: (_) async => true);
    expect(find.byKey(card), findsNothing);
    expect(find.text('123 456'), findsOneWidget);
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

    // Real narrow-phone render for visual review: the notice and the
    // managed authenticator code fetched online, together.
    final boundary = find
        .byType(BrowserAccountPage)
        .evaluate()
        .first
        .findAncestorRenderObjectOfType<RenderRepaintBoundary>();
    if (boundary != null) {
      final bytes = await t.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 2);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        return data!.buffer.asUint8List();
      });
      if (bytes != null && bytes.length > 2000) {
        File('/downloads/otp580-notice-online-code.png')
            .writeAsBytesSync(bytes);
      }
    }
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
