import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/adaptive_panel.dart';

int mainTaps = 0;
Future<String?>? opened;

class FlowBody extends StatelessWidget {
  const FlowBody({super.key});
  @override
  Widget build(BuildContext context) => const Column(
    children: [
      TextField(key: Key('flow-field')),
      Text('Flow body'),
    ],
  );
}

/// Mirrors the workspace shell: renders the host's docked panel next to the
/// main content, full-screen on mobile widths, floating with an overlay on
/// medium ones.
class PanelHome extends StatelessWidget {
  const PanelHome({super.key});

  @override
  Widget build(BuildContext context) {
    final host = AdaptivePanelScope.maybeOf(context)!;
    return LayoutBuilder(
      builder: (context, box) {
        final panel = host.panelWidget;
        final main = Scaffold(
          body: Column(
            children: [
              FilledButton(
                key: const Key('main-button'),
                onPressed: () => mainTaps++,
                child: const Text('main'),
              ),
              FilledButton(
                key: const Key('open'),
                onPressed: () {
                  opened = showAdaptivePanel<String>(
                    context: context,
                    // The flow pops with its own inner context, like the real
                    // flows do: in docked mode the panel has its own
                    // Navigator, and popping the outer context would target
                    // the root Navigator.
                    builder: (_) => Builder(
                      builder: (inner) => AdaptivePanel(
                        title: 'Flow title',
                        onClose: () => Navigator.pop(inner, 'done'),
                        child: const FlowBody(),
                      ),
                    ),
                  );
                },
                child: const Text('open'),
              ),
            ],
          ),
        );
        if (panel == null) return main;
        if (adaptivePanelModeFor(box.maxWidth) == AdaptivePanelMode.fullScreen) {
          return panel;
        }
        return AdaptiveSidePanelLayout(
          width: box.maxWidth,
          main: main,
          panel: panel,
          onBarrierDismiss: host.panelDismissible ? host.close : null,
        );
      },
    );
  }
}

void setSize(WidgetTester t, Size size) {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
}

/// A bounded settle: docked panels auto-focus their first field, whose
/// blinking cursor keeps pumpAndSettle looping forever.
Future<void> settle(WidgetTester t) async {
  await t.pump();
  await t.pump(const Duration(milliseconds: 500));
}

Future<void> pumpHarness(WidgetTester t, Size size) async {
  setSize(t, size);
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  mainTaps = 0;
  opened = null;
  await t.pumpWidget(
    const MaterialApp(home: AdaptivePanelScope(child: PanelHome())),
  );
  await settle(t);
}

/// The dimming overlay of a floating panel, ignoring the barriers page
/// routes install on themselves.
List<ModalBarrier> dimmingBarriers(WidgetTester t) => t
    .widgetList<ModalBarrier>(find.byType(ModalBarrier))
    .where((b) => b.color != null)
    .toList();

void main() {
  test('mode: full screen, floating and docked widths', () {
    expect(adaptivePanelModeFor(390), AdaptivePanelMode.fullScreen);
    expect(adaptivePanelModeFor(700), AdaptivePanelMode.fullScreen);
    expect(adaptivePanelModeFor(701), AdaptivePanelMode.floating);
    expect(adaptivePanelModeFor(1100), AdaptivePanelMode.floating);
    // One pixel short of the unsquished main content column still floats.
    expect(adaptivePanelModeFor(1620), AdaptivePanelMode.floating);
    expect(adaptivePanelModeFor(1621), AdaptivePanelMode.docked);
    expect(adaptivePanelModeFor(1920), AdaptivePanelMode.docked);
  });

  test('controller: opening a panel replaces the one already open', () async {
    final c = AdaptivePanelController();
    final first = c.open<Object?>((_) => const SizedBox());
    final second = c.open<Object?>((_) => const SizedBox());
    expect(await first, isNull);
    expect(c.panelWidget, isNotNull);
    c.close();
    expect(await second, isNull);
    expect(c.panelWidget, isNull);
    c.dispose();
  });

  testWidgets('very wide screens dock the flow; both sides stay interactive', (
    t,
  ) async {
    await pumpHarness(t, const Size(1920, 1000));
    await t.tap(find.byKey(const Key('open')));
    await settle(t);
    expect(find.text('Flow title'), findsOneWidget);
    // No dimming overlay: the main content is neither covered nor blocked.
    expect(dimmingBarriers(t), isEmpty);
    // The panel docks at the end edge, clamped to 520.
    final panel = t.getRect(find.byKey(const Key('flow-field')));
    expect(panel.right, lessThanOrEqualTo(1920));
    expect(panel.left, greaterThanOrEqualTo(1920 - 520));
    // The main content is neither covered nor blocked.
    await t.tap(find.byKey(const Key('main-button')));
    await settle(t);
    expect(mainTaps, 1);
    // Popping the flow closes the panel with its result.
    await t.tap(find.byKey(const Key('adaptive-panel-close')));
    await settle(t);
    expect(await opened, 'done');
    expect(find.text('Flow title'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('medium screens float the flow over a blocking overlay', (
    t,
  ) async {
    await pumpHarness(t, const Size(1100, 800));
    await t.tap(find.byKey(const Key('open')));
    await settle(t);
    expect(find.text('Flow title'), findsOneWidget);
    expect(dimmingBarriers(t), isNotEmpty);
    // The overlay makes the main content non-interactive.
    await t.tap(find.byKey(const Key('main-button')), warnIfMissed: false);
    await settle(t);
    expect(mainTaps, 0);
    expect(find.text('Flow title'), findsNothing);
    expect(await opened, isNull);
    expect(t.takeException(), isNull);
  });

  testWidgets('a docked flow follows resizes without losing its state', (
    t,
  ) async {
    await pumpHarness(t, const Size(1920, 1000));
    await t.tap(find.byKey(const Key('open')));
    await settle(t);
    await t.enterText(find.byKey(const Key('flow-field')), 'abc');
    // Down to a medium width: floating with an overlay.
    setSize(t, const Size(1100, 800));
    await settle(t);
    expect(dimmingBarriers(t), isNotEmpty);
    expect(find.text('abc', findRichText: true), findsOneWidget);
    // Down to a mobile width: the flow replaces the page.
    setSize(t, const Size(500, 800));
    await settle(t);
    expect(find.byKey(const Key('main-button')), findsNothing);
    expect(find.text('abc', findRichText: true), findsOneWidget);
    // Back up to very wide: docked again, state intact.
    setSize(t, const Size(1920, 1000));
    await settle(t);
    expect(dimmingBarriers(t), isEmpty);
    expect(find.text('abc', findRichText: true), findsOneWidget);
    await t.tap(find.byKey(const Key('main-button')));
    await settle(t);
    expect(mainTaps, 1);
    expect(t.takeException(), isNull);
  });

  testWidgets('a flow opened from inside a side panel floats, never docks', (
    t,
  ) async {
    await pumpHarness(t, const Size(1920, 1000));
    // Open the outer docked flow, then open a nested flow from within it.
    await t.tap(find.byKey(const Key('open')));
    await settle(t);
    final slotContext = t.element(find.byType(FlowBody));
    expect(AdaptivePanelSlot.inside(slotContext), isTrue);
    opened = showAdaptivePanel<String>(
      context: slotContext,
      builder: (_) => const AdaptivePanel(
        title: 'Nested flow',
        child: Text('Nested body'),
      ),
    );
    await settle(t);
    expect(find.text('Nested flow'), findsOneWidget);
    // The nested flow floats above the window instead of docking a second
    // panel: a dimming overlay, and the outer flow stays put underneath.
    expect(dimmingBarriers(t), isNotEmpty);
    expect(find.text('Flow title'), findsOneWidget);
    await t.tapAt(const Offset(20, 400));
    await settle(t);
    expect(find.text('Nested flow'), findsNothing);
    expect(find.text('Flow title'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
