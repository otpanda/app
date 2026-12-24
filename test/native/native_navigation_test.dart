import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_navigation.dart';

void main() {
  test('history controller retains pages until explicit session clear', () {
    final h = NativeNavigationHistory();
    h.navigate('settings');
    h.navigate('about');
    expect(h.route, 'about');
    h.back();
    expect(h.route, 'settings');
    h.clear();
    expect(h.route, 'codes');
    expect(h.atRoot, isTrue);
  });
  testWidgets('an unchanged history clear does not repaint the route', (
    t,
  ) async {
    final history = NativeNavigationHistory();
    addTearDown(history.dispose);
    var builds = 0;
    await t.pumpWidget(
      MaterialApp(
        home: NativeNavigation(
          history: history,
          builder: (_, route, _) {
            builds++;
            return Text(route);
          },
        ),
      ),
    );
    final before = builds;
    history.clear();
    await t.pumpAndSettle();
    expect(builds, before);
    history.navigate('settings');
    await t.pumpAndSettle();
    expect(find.text('settings'), findsOneWidget);
    history.clear();
    await t.pumpAndSettle();
    expect(find.text('codes'), findsOneWidget);
    expect(
      t.widget<PopScope>(find.byWidgetPredicate((w) => w is PopScope)).canPop,
      isTrue,
    );
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('history changes during a sibling build update the next frame', (
    t,
  ) async {
    final history = NativeNavigationHistory()..navigate('settings');
    final shouldClear = ValueNotifier(false);
    addTearDown(history.dispose);
    addTearDown(shouldClear.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            NativeNavigation(
              history: history,
              builder: (_, route, _) => Text(route),
            ),
            ValueListenableBuilder<bool>(
              valueListenable: shouldClear,
              builder: (_, clear, _) {
                if (clear) history.clear();
                return const SizedBox();
              },
            ),
          ],
        ),
      ),
    );
    expect(find.text('settings'), findsOneWidget);
    shouldClear.value = true;
    await t.pump();
    // The projection invalidates after the sibling's build, then repaints.
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('codes'), findsOneWidget);
    expect(
      t.widget<PopScope>(find.byWidgetPredicate((w) => w is PopScope)).canPop,
      isTrue,
    );
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a replaced native history never receives a stale navigation callback',
    (t) async {
      final old = NativeNavigationHistory()..navigate('settings');
      final next = NativeNavigationHistory()..navigate('about');
      Widget host(NativeNavigationHistory h) => MaterialApp(
        home: NativeNavigation(
          history: h,
          builder: (_, route, navigate) => Scaffold(
            body: TextButton(
              onPressed: () => navigate('codes'),
              child: Text(route),
            ),
          ),
        ),
      );
      await t.pumpWidget(host(old));
      final tap = t.widget<TextButton>(find.byType(TextButton)).onPressed!;
      await t.pumpWidget(host(next));
      expect(find.text('about'), findsOneWidget);
      tap();
      await t.pump();
      expect(old.route, 'settings');
      expect(next.route, 'about');
      await t.pumpWidget(const SizedBox());
      old.dispose();
      next.dispose();
    },
  );
  testWidgets(
    'native Back walks account history, duplicates do not add steps, root may exit',
    (t) async {
      await t.pumpWidget(
        MaterialApp(
          home: NativeNavigation(
            builder: (context, route, navigate) => Scaffold(
              body: Column(
                children: [
                  Text('page:$route'),
                  TextButton(
                    onPressed: () => navigate('codes'),
                    child: const Text('Codes'),
                  ),
                  TextButton(
                    onPressed: () => navigate('settings'),
                    child: const Text('Settings'),
                  ),
                  TextButton(
                    onPressed: () => navigate('about'),
                    child: const Text('About'),
                  ),
                  TextButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) =>
                          const AlertDialog(content: Text('dialog')),
                    ),
                    child: const Text('Dialog'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('Settings'));
      await t.pumpAndSettle();
      await t.tap(find.text('Settings'));
      await t.pumpAndSettle();
      await t.tap(find.text('About'));
      await t.pumpAndSettle();
      await t.tap(find.text('Codes'));
      await t.pumpAndSettle();
      expect(find.text('page:codes'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.text('page:about'), findsOneWidget);
      await t.tap(find.text('Dialog'));
      await t.pumpAndSettle();
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.text('dialog'), findsNothing);
      expect(find.text('page:about'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.text('page:settings'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.text('page:codes'), findsOneWidget);
      expect(
        t.widget<PopScope>(find.byWidgetPredicate((w) => w is PopScope)).canPop,
        isTrue,
      );
    },
  );
}
