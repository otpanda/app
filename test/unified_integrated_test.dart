import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/main.dart';
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/organization_contract.dart';
import 'package:otpanda_client/read_workspace_controller.dart';

import 'product_shell_test.dart' show FakeTransport, routes;

void main() {
  testWidgets(
    'active filters explain hidden codes instead of an empty account',
    (t) async {
      final bridge = FakeTransport(
        routes(
          entries: [
            {
              'entry_id': 'e',
              'service_name': 'Bank',
              'account_name': 'person',
              'capabilities': {'manage': true},
              'createdAt': 100,
            },
          ],
          codes: [
            {
              'entryId': 'e',
              'code': '123456',
              'receivedAt': 999999,
              'expiresAt': 1100000,
            },
          ],
        ),
      );
      final controller = ReadWorkspaceController(
        bridge: bridge,
        clock: () => 1000000,
      );
      addTearDown(controller.dispose);
      await controller.refresh();
      await t.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: ProductShell(
            controller: controller,
            onCopyAssigned: (_) async {},
            onCopyPrivate: (_) async {},
            clock: () => 1000000,
            onSignedOut: () {},
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('filter-shared')));
      await t.pumpAndSettle();
      expect(find.text('No codes match your filters'), findsOneWidget);
      expect(find.text('No codes yet'), findsNothing);
      await t.tap(find.text('Clear all filters'));
      await t.pumpAndSettle();
      expect(find.text('No codes match your filters'), findsNothing);
      expect(find.text('123 456'), findsOneWidget);
    },
  );
  for (final width in [390.0, 1280.0]) {
    testWidgets('integrated unified grid at $width', (t) async {
      // #432: the selection affordance follows the device's primary input,
      // not the viewport width.
      debugDefaultTargetPlatformOverride =
          width > 700 ? TargetPlatform.linux : TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      t.view.physicalSize = Size(width, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.runAsync(() async {
        for (final pair in [
          ('Figtree', 'assets/fonts/Figtree-400.ttf'),
          ('BricolageGrotesque', 'assets/fonts/BricolageGrotesque-700.ttf'),
          (
            'MaterialIcons',
            '${Platform.environment['FLUTTER_ROOT'] ?? '/downloads/otpanda/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
          ),
          ('CodeMono', 'assets/fonts/CodeMono-Regular.ttf'),
        ]) {
          final f = FontLoader(pair.$1)
            ..addFont(
              Future.value(
                ByteData.sublistView(File(pair.$2).readAsBytesSync()),
              ),
            );
          await f.load();
        }
      });
      final bridge = FakeTransport(
        routes(
          entries: [
            for (var i = 0; i < 6; i++)
              {
                'entry_id': 'e$i',
                'service_name': [
                  'GitHub',
                  'Amazon Web Services',
                  'Cloudflare',
                ][i % 3],
                'account_name': 'abrahammurciano',
                'capabilities': {'manage': i != 5},
                'createdAt': 100 + i,
              },
          ],
          codes: [
            for (var i = 0; i < 3; i++)
              {
                'entryId': 'e$i',
                'code': '12345$i',
                'receivedAt': 999999,
                'expiresAt': 1100000,
              },
          ],
        ),
      );
      final controller = ReadWorkspaceController(
        bridge: bridge,
        clock: () => 1000000,
      );
      addTearDown(controller.dispose);
      await controller.refresh();
      final org = OrganizationStore()
        ..reconcileEntries([for (var i = 0; i < 6; i++) 'e$i'])
        ..createTag('work', 'Work')
        ..setTags('e0', {'work'})
        ..setPinned('e0', true);
      await t.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: ProductShell(
            controller: controller,
            organization: org,
            showTileTags: true,
            onCopyAssigned: (_) async {},
            onCopyPrivate: (_) async {},
            clock: () => 1000000,
            onSignedOut: () {},
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.byType(NavigationBar), findsNothing);
      expect(find.text('Accounts'), findsOneWidget);
      expect(find.text('New arrivals'), findsOneWidget);
      await t.runAsync(() async {
        final boundary = t.renderObject<RenderRepaintBoundary>(
          find.byType(RepaintBoundary).first,
        );
        final image = await boundary.toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await File(
          '${Platform.environment['SCREENSHOT_DIR'] ?? Directory.systemTemp.path}/unified-integrated-${width.toInt()}.png',
        ).writeAsBytes(data!.buffer.asUint8List());
        image.dispose();
      });
      if (width > 700) {
        expect(find.byType(Checkbox), findsWidgets);
      } else {
        expect(find.byType(Checkbox), findsNothing);
      }
    });
  }
}
