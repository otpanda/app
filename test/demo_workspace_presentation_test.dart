import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/main.dart';

import 'theme_screens_test.dart' show fonts, shot;

void main() {
  testWidgets(
    'demo assignment, query and sample code are local to the mounted demo',
    (t) async {
      t.view.physicalSize = const Size(390, 870);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final capture = Platform.environment['THEME_SHOTS'] != null;
      if (capture) await fonts(t);
      const demo = ClientHome(fictionalCatalog: true, initialTab: 3);
      const replacement = ClientHome(
        key: ValueKey('second-demo'),
        fictionalCatalog: true,
        initialTab: 3,
      );
      Widget host(Widget view) => RepaintBoundary(
        key: const Key('shot-root'),
        child: MaterialApp(
          theme: otpandaTheme(),
          debugShowCheckedModeBanner: false,
          home: view,
        ),
      );
      await t.pumpWidget(host(demo));
      await t.tap(find.text('Choose account'));
      await t.pumpAndSettle();
      final confirm = find.widgetWithText(FilledButton, 'Assign code');
      expect(t.widget<FilledButton>(confirm).onPressed, isNull);
      await t.tap(find.byType(DropdownButtonFormField<String>));
      await t.pumpAndSettle();
      expect(find.text('Harbor'), findsNothing);
      await t.tap(find.text('Orchard'));
      await t.pumpAndSettle();
      expect(t.widget<FilledButton>(confirm).onPressed, isNotNull);
      if (capture) await shot(t, 'demo-assign-selection-390');
      await t.tap(confirm);
      await t.pumpAndSettle();
      expect(find.text('No unassigned codes.'), findsOneWidget);
      await t.tap(find.text('Codes'));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField), 'orchard');
      await t.pumpAndSettle();
      expect(find.text('Orchard'), findsOneWidget);
      expect(find.text('Northstar'), findsNothing);
      expect(find.byTooltip('Copy fictional code'), findsOneWidget);
      await t.pumpWidget(host(replacement));
      await t.pumpAndSettle();
      expect(find.text('Choose account'), findsOneWidget);
      expect(find.text('No unassigned codes.'), findsNothing);
    },
  );
}
