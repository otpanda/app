import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/pull_to_refresh.dart';

Widget listPage(String name) => Scaffold(
  appBar: AppBar(title: Text(name)),
  body: ListView(children: [for (var i = 0; i < 3; i++) Text('$name row $i')]),
);

Widget host(
  Future<void> Function()? cb, {
  TargetPlatform platform = TargetPlatform.android,
}) => MaterialApp(
  theme: ThemeData(platform: platform),
  builder: (context, child) => PullReloadHost(onReload: cb, child: child!),
  home: Builder(
    builder: (context) => Scaffold(
      appBar: AppBar(title: const Text('Home')),
      body: ListView(
        children: [
          TextButton(
            onPressed: () => Navigator.of(
              context,
            ).push(MaterialPageRoute<void>(builder: (_) => listPage('Second'))),
            child: const Text('open second'),
          ),
          TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => AlertDialog(
                content: SizedBox(
                  height: 100,
                  width: 200,
                  child: SingleChildScrollView(child: Text('dialog row')),
                ),
              ),
            ),
            child: const Text('open dialog'),
          ),
        ],
      ),
    ),
  ),
);

Future<void> pull(WidgetTester t, Finder f, [double dy = 400]) async {
  await t.drag(f, Offset(0, dy), kind: PointerDeviceKind.touch);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('pull from the top reloads on the first page', (t) async {
    var n = 0;
    await t.pumpWidget(host(() async => n++));
    await pull(t, find.text('open second'));
    expect(n, 1);
  });

  testWidgets('pull reloads on a pushed second page too', (t) async {
    var n = 0;
    await t.pumpWidget(host(() async => n++));
    await t.tap(find.text('open second'));
    await t.pumpAndSettle();
    await pull(t, find.text('Second row 0'));
    expect(n, 1);
  });

  testWidgets('indicator travels below the app bar, over the page content', (
    t,
  ) async {
    await t.pumpWidget(host(() async {}));
    final g = await t.startGesture(
      t.getCenter(find.text('open second')),
      kind: PointerDeviceKind.touch,
    );
    await g.moveBy(const Offset(0, 60));
    await t.pump();
    await g.moveBy(const Offset(0, 40));
    await t.pump();
    await g.moveBy(const Offset(0, 120));
    await t.pump();
    final ind = find.byKey(const Key('pull-reload-indicator'));
    expect(ind, findsOneWidget);
    final bar = t.getBottomLeft(find.byType(AppBar).first).dy;
    expect(t.getTopLeft(ind).dy, greaterThan(bar));
    expect(t.getBottomLeft(ind).dy, greaterThan(bar + 40));
    await g.up();
    await t.pumpAndSettle();
    expect(ind, findsNothing);
  });

  testWidgets('short pull, upward scroll and mid-list pulls do nothing', (
    t,
  ) async {
    var n = 0;
    await t.pumpWidget(host(() async => n++));
    await pull(t, find.text('open second'), 40);
    await pull(t, find.text('open second'), -100);
    expect(n, 0);
  });

  testWidgets('a pull inside a dialog does not reload', (t) async {
    var n = 0;
    await t.pumpWidget(host(() async => n++));
    await t.tap(find.text('open dialog'));
    await t.pumpAndSettle();
    await pull(t, find.text('dialog row'));
    expect(n, 0);
  });

  testWidgets('desktop and missing reload add nothing', (t) async {
    var n = 0;
    await t.pumpWidget(host(() async => n++, platform: TargetPlatform.windows));
    await pull(t, find.text('open second'));
    expect(n, 0);
    await t.pumpWidget(host(null));
    await pull(t, find.text('open second'));
    expect(find.byKey(const Key('pull-reload-indicator')), findsNothing);
  });
}
