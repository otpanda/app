import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/local_readiness_diagnostic.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/session_contract.dart';

import 'browser_account_test.dart' show Bridge;

void main() {
  testWidgets('narrow Codes preview shows only the four synthetic outcomes', (
    t,
  ) async {
    final preview = Platform.environment['OTP579_PREVIEW'];
    if (preview != null) {
      for (final (family, path) in [
        ('Figtree', 'assets/fonts/Figtree-400.ttf'),
        ('Figtree', 'assets/fonts/Figtree-600.ttf'),
        ('BricolageGrotesque', 'assets/fonts/BricolageGrotesque-800.ttf'),
        ('CodeMono', 'assets/fonts/CodeMono-Regular.ttf'),
        (
          'MaterialIcons',
          '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
        ),
      ]) {
        final font = FontLoader(family)
          ..addFont(
            Future.value(ByteData.sublistView(File(path).readAsBytesSync())),
          );
        await font.load();
      }
    }

    final diagnostic = LocalReadinessDiagnostic();
    diagnostic.begin().update(admission: true, workspace: true);
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    addTearDown(diagnostic.dispose);
    final key = GlobalKey();
    await t.pumpWidget(
      RepaintBoundary(
        key: key,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: otpandaTheme(),
          home: BrowserAccountPage(
            workspaceEnabled: true,
            clock: () => 100000,
            bridge: Bridge()..status = 'session-paused',
            codesDiagnostic: LocalReadinessDiagnosticCard(diagnostic),
            onWorkspaceReady: (c) => c.hydrateUnlocked(
              NativeWorkspaceSnapshot(
                ownerId: 'synthetic',
                installId: 'fixture',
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
              install: 'fixture',
              epoch: 0,
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Setup matches: Yes'), findsOneWidget);
    expect(find.text('Workspace open: Yes'), findsOneWidget);
    expect(find.text('Saved key eligible: Unknown'), findsOneWidget);
    expect(find.text('Local code ready: Unknown'), findsOneWidget);
    if (preview != null) {
      await t.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: 2);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        File(preview).writeAsBytesSync(data!.buffer.asUint8List());
      });
    }
    await t.pumpWidget(const SizedBox.shrink());
  });
}
