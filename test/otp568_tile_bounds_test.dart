import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/main_page_batch.dart';
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/refresh_bar.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/totp_batch_contract.dart';

import 'main_page_batch_test.dart' show RttBridge;
import 'product_shell_test.dart' show TestCopyHint;

const evidence = String.fromEnvironment('TILE_BOUNDS_EVIDENCE');

void main() {
  testWidgets('code, ordinary dashes and boundary loading keep tile bounds', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 850);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    if (evidence.isNotEmpty) {
      await t.runAsync(() async {
        final root = Platform.environment['FLUTTER_ROOT'];
        for (final (family, file) in [
          ('CodeMono', 'assets/fonts/CodeMono-Regular.ttf'),
          ('Figtree', 'assets/fonts/Figtree-400.ttf'),
          ('BricolageGrotesque', 'assets/fonts/BricolageGrotesque-700.ttf'),
          (
            'MaterialIcons',
            '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
          ),
        ]) {
          final loader = FontLoader(family)
            ..addFont(
              Future.value(ByteData.sublistView(File(file).readAsBytesSync())),
            );
          await loader.load();
        }
      });
    }
    var mono = 0;
    final bridge = RttBridge(
      {
        '/v1/manage/session': const SessionResponse(
          200,
          '{"ownerId":"owner","expiresAt":9999999}',
        ),
        '/v1/manage/entries': SessionResponse(
          200,
          jsonEncode({
            'entries': [
              {
                'entry_id': 'a',
                'label': 'Example',
                'service_id': 'custom-totp',
                'capabilities': {'manage': true},
              },
              {
                'entry_id': 'b',
                'label': 'Next tile',
                'capabilities': {'manage': true},
              },
            ],
          }),
        ),
        '/v1/manage/active-codes': const SessionResponse(200, '{"records":[]}'),
        '/v1/manage/sources': const SessionResponse(200, '{"sources":[]}'),
        '/v1/manage/unassigned': const SessionResponse(200, '{"records":[]}'),
      },
      (ms) => mono += ms,
      6000,
    )..serverNow = () => 45000 + mono;
    final controller = ReadWorkspaceController(
      bridge: bridge,
      clock: () => 45000 + mono,
    );
    final slot = MainPageBatchSlot();
    addTearDown(controller.dispose);
    addTearDown(slot.dispose);
    await controller.refresh();
    final root = GlobalKey();
    await t.pumpWidget(
      RepaintBoundary(
        key: root,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: otpandaTheme(),
          home: ProductShell(
            controller: controller,
            batchClock: () => mono,
            batchSlot: slot,
            copyHintStore: TestCopyHint()..seen = true,
            clock: () => 45000 + mono,
            onCopyAssigned: (_) async {},
            onCopyPrivate: (_) async {},
            onSignedOut: () {},
            batchPolicy: const BatchPolicy(
              maxEntries: 1,
              maxTotalCodes: 32,
              minPeriodSeconds: 20,
              maxPeriodSeconds: 86400,
              maxWindowSeconds: 600,
              minRemainingMs: 1,
            ),
          ),
        ),
      ),
    );
    Future<void> shot(String label) async {
      if (evidence.isEmpty) return;
      await t.runAsync(() async {
        final pixels =
            await (root.currentContext!.findRenderObject()
                    as RenderRepaintBoundary)
                .toImage();
        final data = (await pixels.toByteData(format: ui.ImageByteFormat.png))!;
        File('$evidence/otpanda-568-$label.png')
            .writeAsBytesSync(data.buffer.asUint8List());
        pixels.dispose();
      });
    }

    Rect card(String title) => t.getRect(
      find.ancestor(of: find.text(title), matching: find.byType(Card)).first,
    );
    final dashes = card('Example');
    final lower = card('Next tile');
    expect(find.byType(RefreshBar), findsNothing);
    expect(
      find.byWidgetPredicate(
        (w) => w is Text && w.semanticsLabel == 'No active code',
      ),
      findsWidgets,
    );
    await shot('dashes');
    await t.pump();
    await t.pump(const Duration(milliseconds: 10));
    expect(find.byType(RefreshBar), findsOneWidget);
    expect(card('Example'), dashes);
    expect(card('Next tile'), lower);
    await shot('code');
    mono = 14500;
    await t.pump(const Duration(seconds: 1));
    expect(
      find.byWidgetPredicate(
        (w) => w is Text && w.semanticsLabel == 'Updating code',
      ),
      findsOneWidget,
    );
    expect(find.byType(RefreshBar), findsNothing);
    expect(card('Example'), dashes);
    expect(card('Next tile'), lower);
    await shot('loading');
    if (evidence.isNotEmpty)
      File('$evidence/otpanda-568-bounds.txt')
          .writeAsStringSync('Example $dashes; Next tile $lower');
    await t.pumpWidget(const SizedBox());
  });
}
