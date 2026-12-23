import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/display_settings.dart';
import 'package:otpanda_client/theme_choice.dart';
import 'package:otpanda_client/theme_controller.dart';
import 'package:otpanda_client/tile_display_preference.dart';

class Store implements TileDisplayStore {
  bool value = false, fail = false;
  int writes = 0;
  Completer<void>? gate;
  @override
  Future<bool> showTags() async => value;
  @override
  Future<void> setShowTags(bool enabled) async {
    writes++;
    await gate?.future;
    if (fail) throw StateError('unavailable');
    value = enabled;
  }
}

class _ThemeStore implements ThemeStore {
  ThemeChoice saved = ThemeChoice.system;
  @override
  Future<ThemeChoice> read() async => saved;
  @override
  Future<void> write(ThemeChoice choice) async => saved = choice;
}

void main() {
  testWidgets('Display shows two top-level controls and centers the picker', (
    t,
  ) async {
    t.view.physicalSize = const Size(520, 820);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final tiles = TileDisplayPreference(Store());
    final theme = ThemeController(_ThemeStore());
    addTearDown(tiles.dispose);
    addTearDown(theme.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            children: [DisplaySettings(preference: tiles, theme: theme)],
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final panel = find.byType(DisplaySettings);
    final picker = find.byKey(const Key('theme-choice'));
    final tags = find.byKey(const Key('show-tile-tags'));
    expect(
      find.descendant(of: panel, matching: find.byType(Card)),
      findsNothing,
    );
    expect(
      find.descendant(of: panel, matching: find.byType(Divider)),
      findsNothing,
    );
    expect(find.text('Theme'), findsOneWidget);
    expect(find.text('Account tiles'), findsNothing);
    expect(find.text('Show tags on account tiles'), findsOneWidget);
    expect(
      t.widget<SegmentedButton<ThemeChoice>>(picker).direction,
      Axis.horizontal,
    );
    expect(t.getCenter(picker).dx, closeTo(t.getCenter(panel).dx, 0.5));
    expect(t.getBottomLeft(picker).dy, lessThan(t.getTopLeft(tags).dy));
    expect(t.takeException(), isNull);
  });

  testWidgets('Theme options stay whole at 320px and 200% text', (t) async {
    t.view.physicalSize = const Size(320, 820);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final store = _ThemeStore();
    final theme = ThemeController(store);
    addTearDown(theme.dispose);
    Widget screen(double scale) => MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(
        body: ListView(
          children: [
            DisplaySettings(
              preference: TileDisplayPreference(Store()),
              theme: theme,
            ),
          ],
        ),
      ),
    );
    final choice = find.byKey(const Key('theme-choice'));
    await t.pumpWidget(screen(2));
    await t.pumpAndSettle();
    for (final option in ThemeChoice.values) {
      final label = find.descendant(
        of: choice,
        matching: find.text(option.label),
      );
      final paragraph = t.renderObject<RenderParagraph>(label);
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: option.label.length),
      );
      expect(
        boxes,
        hasLength(1),
        reason: '${option.label} must be one whole word',
      );
      // Glyph boxes can differ slightly from the paragraph's fractional width.
      expect(boxes.single.right, lessThanOrEqualTo(paragraph.size.width + 1));
      final tapTarget = t.getRect(label);
      final group = t.getRect(choice);
      expect(group.contains(tapTarget.center), isTrue);
    }
    expect(
      t.widget<SegmentedButton<ThemeChoice>>(choice).direction,
      Axis.vertical,
    );
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    await t.pumpAndSettle();
    expect(store.saved, ThemeChoice.light);
    for (final option in [
      ThemeChoice.dark,
      ThemeChoice.light,
      ThemeChoice.system,
      ThemeChoice.dark,
    ]) {
      await t.tap(find.text(option.label));
      await t.pumpAndSettle();
      expect(theme.choice, option);
      expect(store.saved, option);
      expect(t.widget<SegmentedButton<ThemeChoice>>(choice).selected, {option});
    }
    expect(t.takeException(), isNull);
    t.view.physicalSize = const Size(520, 820);
    await t.pumpWidget(screen(1));
    await t.pumpAndSettle();
    expect(
      t.widget<SegmentedButton<ThemeChoice>>(choice).direction,
      Axis.horizontal,
    );
    expect(t.widget<SegmentedButton<ThemeChoice>>(choice).selected, {
      ThemeChoice.dark,
    });
    expect(t.takeException(), isNull);
  });

  testWidgets('off by default, persists only after success', (t) async {
    final store = Store();
    final p = TileDisplayPreference(store);
    var changes = 0;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DisplaySettings(preference: p, onChanged: () => changes++),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('System matches the device theme.'), findsNothing);
    expect(
      find.text('Untagged tiles show "Add tags" on this device.'),
      findsNothing,
    );
    expect(find.text('Show tags on account tiles'), findsOneWidget);
    expect(
      t.widget<SwitchListTile>(find.byKey(const Key('show-tile-tags'))).value,
      false,
    );
    await t.tap(find.byKey(const Key('show-tile-tags')));
    await t.pumpAndSettle();
    expect(p.showTags, true);
    expect(store.value, true);
    expect(changes, 1);
    store.fail = true;
    await t.tap(find.byKey(const Key('show-tile-tags')));
    await t.pumpAndSettle();
    expect(p.showTags, true);
    expect(changes, 1);
    expect(find.byKey(const Key('display-save-error')), findsOneWidget);
  });
  testWidgets(
    'queued toggle writes once and a retired panel cannot repaint its replacement',
    (t) async {
      final oldStore = Store()..gate = Completer<void>();
      final nextStore = Store();
      final first = TileDisplayPreference(oldStore);
      final next = TileDisplayPreference(nextStore);
      var callbacks = 0;
      Widget panel(TileDisplayPreference p) => MaterialApp(
        home: Scaffold(
          body: DisplaySettings(preference: p, onChanged: () => callbacks++),
        ),
      );
      final tile = find.byKey(const Key('show-tile-tags'));
      await t.pumpWidget(panel(first));
      await t.pumpAndSettle();
      final queued = t.widget<SwitchListTile>(tile).onChanged!;
      queued(true);
      queued(true);
      await t.pump();
      expect(oldStore.writes, 1);
      expect(t.widget<SwitchListTile>(tile).value, isFalse);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await t.pumpWidget(panel(next));
      await t.pumpAndSettle();
      oldStore.gate!.complete();
      await t.pumpAndSettle();
      expect(oldStore.value, isTrue);
      expect(callbacks, 0);
      expect(nextStore.writes, 0);
      expect(t.widget<SwitchListTile>(tile).value, isFalse);
    },
  );

  testWidgets('restores saved local choice', (t) async {
    final store = Store()..value = true;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DisplaySettings(preference: TileDisplayPreference(store)),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(
      t.widget<SwitchListTile>(find.byKey(const Key('show-tile-tags'))).value,
      true,
    );
  });
}
