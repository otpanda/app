import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_platform_browser.dart';
import 'package:otpanda_client/native/native_root_io.dart';

void main() {
  testWidgets(
    'Linux, macOS and Windows hosts get the shared shell, never the browser launcher',
    (t) async {
      if (!(Platform.isLinux || Platform.isMacOS || Platform.isWindows)) return;
      await t.pumpWidget(buildNativeRoot());
      // Opening OS custody uses real filesystem/plugin futures outside fake time.
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await t.pumpAndSettle();
      expect(find.byType(NativePlatformBrowserApp), findsNothing);
      expect(find.text('Open browser app'), findsNothing);
      expect(find.text('Sign in with a passkey'), findsOneWidget);
      expect(t.takeException(), null);
    },
  );

  testWidgets(
    'other non-Android hosts keep the browser launcher with its real asset',
    (t) async {
      if (Platform.isAndroid ||
          Platform.isLinux ||
          Platform.isMacOS ||
          Platform.isWindows) {
        return;
      }
      await t.pumpWidget(buildNativeRoot());
      await t.pumpAndSettle();
      expect(find.byType(NativePlatformBrowserApp), findsOneWidget);
      expect(find.text('Open browser app'), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);
    },
  );
}
