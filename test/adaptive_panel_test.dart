import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/adaptive_panel.dart';

Future<void> open(
  WidgetTester t,
  Size size, {
  VoidCallback? onClose,
  bool noClose = false,
  List<Widget> actions = const [],
}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => FilledButton(
            key: const Key('open'),
            onPressed: () => showAdaptivePanel<void>(
              context: context,
              builder: (_) => AdaptivePanel(
                title: 'Flow title',
                onClose: noClose
                    ? null
                    : (onClose ?? () => Navigator.pop(context)),
                actions: actions,
                child: const Text('Flow body'),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.byKey(const Key('open')));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('narrow screens get a full-screen view', (t) async {
    await open(t, const Size(390, 844));
    expect(find.byKey(const Key('adaptive-side-panel')), findsNothing);
    expect(find.text('Flow title'), findsOneWidget);
    expect(find.text('Flow body'), findsOneWidget);
    // The view fills the whole narrow screen.
    expect(t.getRect(find.byType(AdaptivePanel)).width, closeTo(390, 0.5));
  });

  testWidgets('wide screens get an end-docked side panel', (t) async {
    await open(t, const Size(1100, 844));
    expect(find.byKey(const Key('adaptive-side-panel')), findsOneWidget);
    final panel = t.getRect(find.byKey(const Key('adaptive-side-panel')));
    expect(panel.width, closeTo(462, 0.5));
    expect(panel.right, closeTo(1100, 0.5));
    expect(panel.top, 0);
    expect(panel.bottom, closeTo(844, 0.5));
    expect(find.text('Flow title'), findsOneWidget);
    expect(find.text('Flow body'), findsOneWidget);
  });

  testWidgets('panel width clamps on very wide and medium screens', (t) async {
    await open(t, const Size(2500, 1000));
    expect(
      t.getRect(find.byKey(const Key('adaptive-side-panel'))).width,
      closeTo(520, 0.5),
    );
  });

  testWidgets('panel width never drops below 360', (t) async {
    await open(t, const Size(760, 844));
    expect(
      t.getRect(find.byKey(const Key('adaptive-side-panel'))).width,
      closeTo(360, 0.5),
    );
  });

  testWidgets('close button runs onClose', (t) async {
    var closed = 0;
    await open(t, const Size(390, 844), onClose: () => closed++);
    await t.tap(find.byKey(const Key('adaptive-panel-close')));
    await t.pumpAndSettle();
    expect(closed, 1);
  });

  testWidgets('no close button when onClose is null', (t) async {
    await open(t, const Size(390, 844), noClose: true);
    expect(find.byKey(const Key('adaptive-panel-close')), findsNothing);
    expect(find.text('Flow title'), findsOneWidget);
  });

  testWidgets('actions sit in the footer and keep working', (t) async {
    var acted = 0;
    await open(
      t,
      const Size(1100, 844),
      actions: [
        FilledButton(
          key: const Key('act'),
          onPressed: () => acted++,
          child: const Text('Act'),
        ),
      ],
    );
    await t.tap(find.byKey(const Key('act')));
    await t.pumpAndSettle();
    expect(acted, 1);
    // The footer action does not close the flow by itself.
    expect(find.text('Flow title'), findsOneWidget);
  });

  testWidgets('barrier tap dismisses like the dialog it replaces', (t) async {
    await open(t, const Size(1100, 844));
    expect(find.text('Flow title'), findsOneWidget);
    await t.tapAt(const Offset(20, 400));
    await t.pumpAndSettle();
    expect(find.text('Flow title'), findsNothing);
  });

  testWidgets('long body scrolls instead of overflowing', (t) async {
    t.view.physicalSize = const Size(390, 500);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => FilledButton(
              key: const Key('open'),
              onPressed: () => showAdaptivePanel<void>(
                context: context,
                builder: (_) => AdaptivePanel(
                  title: 'Flow title',
                  onClose: () => Navigator.pop(context),
                  child: Column(
                    children: [for (var i = 0; i < 40; i++) Text('Row $i')],
                  ),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.byKey(const Key('open')));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('Row 0'), findsOneWidget);
    await t.scrollUntilVisible(find.text('Row 39'), 200);
    expect(find.text('Row 39'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
