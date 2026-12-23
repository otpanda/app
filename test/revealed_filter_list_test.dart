import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/pull_to_refresh.dart';
import 'package:otpanda_client/revealed_filter_list.dart';

void main() {
  testWidgets('mobile first pull reveals only, next gesture can refresh', (
    t,
  ) async {
    var refreshed = 0;
    final scroll = ScrollController(initialScrollOffset: 300);
    addTearDown(scroll.dispose);
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        builder: (context, child) => PullReloadHost(
          onReload: () async {
            refreshed++;
          },
          child: child!,
        ),
        home: Scaffold(
          body: RevealedFilterList(
            mobile: true,
            filters: const Text('Filter row'),
            child: ListView.builder(
              controller: scroll,
              physics: const AlwaysScrollableScrollPhysics(),
              itemCount: 50,
              itemBuilder: (context, index) =>
                  SizedBox(height: 60, child: Text('Account $index')),
            ),
          ),
        ),
      ),
    );
    expect(find.text('Filter row'), findsNothing);
    await t.drag(find.byType(ListView), const Offset(0, 120));
    await t.pumpAndSettle();
    expect(find.text('Filter row'), findsOneWidget);
    expect(refreshed, 0);
    await t.drag(find.byType(ListView), const Offset(0, -120));
    await t.pumpAndSettle();
    expect(find.text('Filter row'), findsNothing);
    scroll.jumpTo(0);
    await t.pumpAndSettle();
    expect(find.text('Filter row'), findsNothing);
    await t.drag(find.byType(ListView), const Offset(0, 400));
    await t.pumpAndSettle();
    expect(refreshed, 0, reason: 'revealing filters must not reload');
    expect(find.text('Filter row'), findsOneWidget);
    await t.drag(find.byType(ListView), const Offset(0, 400));
    await t.pumpAndSettle();
    expect(refreshed, 1);
    expect(t.takeException(), isNull);
  });
  testWidgets('short list at top reveals from an actual downward pull', (
    t,
  ) async {
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: Scaffold(
          body: RevealedFilterList(
            mobile: true,
            filters: const Text('Filter row'),
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              children: const [
                SizedBox(height: 70, child: Text('Only account')),
              ],
            ),
          ),
        ),
      ),
    );
    expect(find.text('Filter row'), findsNothing);
    await t.drag(find.byType(ListView), const Offset(0, 100));
    await t.pumpAndSettle();
    expect(find.text('Filter row'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
  testWidgets('independent mobile lists do not share a revealed filter row', (
    t,
  ) async {
    Widget pane(String label) => Expanded(
      child: RevealedFilterList(
        mobile: true,
        filters: Text('$label filters'),
        child: ListView(
          key: Key(label),
          physics: const AlwaysScrollableScrollPhysics(),
          children: [SizedBox(height: 70, child: Text('$label account'))],
        ),
      ),
    );
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: Scaffold(body: Row(children: [pane('left'), pane('right')])),
      ),
    );
    await t.drag(find.byKey(const Key('left')), const Offset(0, 100));
    await t.pumpAndSettle();
    expect(find.text('left filters'), findsOneWidget);
    expect(find.text('right filters'), findsNothing);
    await t.drag(find.byKey(const Key('right')), const Offset(0, 100));
    await t.pumpAndSettle();
    expect(find.text('left filters'), findsOneWidget);
    expect(find.text('right filters'), findsOneWidget);
  });

  testWidgets('desktop row always visible', (t) async {
    await t.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: RevealedFilterList(
            mobile: false,
            filters: Text('Filter row'),
            child: SingleChildScrollView(child: SizedBox(height: 1600)),
          ),
        ),
      ),
    );
    expect(find.text('Filter row'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
