import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/otp_notice.dart';

Widget host(Widget Function(BuildContext) body) => MaterialApp(
  home: Scaffold(body: Builder(builder: body)),
);

void main() {
  testWidgets('each severity shows its icon and message', (t) async {
    for (final s in OtpNoticeSeverity.values) {
      await t.pumpWidget(
        host((_) => OtpNotice(message: 'msg ${s.name}', severity: s)),
      );
      expect(find.text('msg ${s.name}'), findsOneWidget);
      expect(find.byIcon(OtpNotice.iconFor(s)), findsOneWidget);
    }
  });

  testWidgets('warning is amber, error is red, info is blue, success green', (
    t,
  ) async {
    Color bannerBg() => t
        .widget<Material>(
          find.descendant(
            of: find.byType(OtpNotice),
            matching: find.byType(Material),
          ).first,
        )
        .color!;
    await t.pumpWidget(
      host((_) => const OtpNotice(message: 'w', severity: OtpNoticeSeverity.warning)),
    );
    expect(bannerBg(), OtpPalette.light.notice);
    expect(OtpPalette.light.notice, const Color(0xfffff3d6));
    final scheme = Theme.of(t.element(find.byType(OtpNotice))).colorScheme;
    await t.pumpWidget(
      host((_) => const OtpNotice(message: 'e')),
    );
    expect(bannerBg(), scheme.errorContainer);
    await t.pumpWidget(
      host((_) => const OtpNotice(message: 'i', severity: OtpNoticeSeverity.info)),
    );
    expect(bannerBg(), scheme.secondaryContainer);
    await t.pumpWidget(
      host((_) => const OtpNotice(message: 's', severity: OtpNoticeSeverity.success)),
    );
    expect(bannerBg(), scheme.primaryContainer);
  });

  testWidgets('error is a live region', (t) async {
    final h = t.ensureSemantics();
    await t.pumpWidget(host((_) => const OtpNotice(message: 'bad')));
    final data = t.getSemantics(find.byType(OtpNotice)).getSemanticsData();
    expect(data.flagsCollection.isLiveRegion, isTrue);
    expect(data.label, contains('Error'));
    h.dispose();
  });

  test('errors and warnings coerce autoAfter to manual', () {
    const auto = OtpNoticeDismiss.autoAfter(Duration(seconds: 1));
    expect(
      resolveDismiss(OtpNoticeSeverity.error, auto),
      OtpNoticeDismiss.manual,
    );
    expect(
      resolveDismiss(OtpNoticeSeverity.warning, auto),
      OtpNoticeDismiss.manual,
    );
    expect(resolveDismiss(OtpNoticeSeverity.info, auto), auto);
  });

  test('dismiss defaults', () {
    expect(defaultDismissFor(OtpNoticeSeverity.error), OtpNoticeDismiss.manual);
    expect(
      defaultDismissFor(OtpNoticeSeverity.warning),
      OtpNoticeDismiss.manual,
    );
    expect(
      defaultDismissFor(OtpNoticeSeverity.info),
      isNot(OtpNoticeDismiss.manual),
    );
  });

  testWidgets('without an owner callback the X hides the notice until the message changes', (
    t,
  ) async {
    var msg = 'first';
    late StateSetter set;
    await t.pumpWidget(
      host(
        (_) => StatefulBuilder(
          builder: (c, s) {
            set = s;
            return OtpNotice(message: msg);
          },
        ),
      ),
    );
    await t.tap(find.byTooltip('Dismiss'));
    await t.pump();
    expect(find.text('first'), findsNothing);
    set(() => msg = 'second');
    await t.pump();
    expect(find.text('second'), findsOneWidget);
    expect(find.byTooltip('Dismiss'), findsOneWidget);
  });

  testWidgets('close control mirrors the left icon box and ink size', (t) async {
    await t.pumpWidget(
      host(
        (_) => OtpNotice(
          message: 'a',
          severity: OtpNoticeSeverity.success,
          dismiss: OtpNoticeDismiss.manual,
          onDismiss: () {},
        ),
      ),
    );
    final left = find.byIcon(Icons.check_circle_outline);
    final close = find.byWidgetPredicate(
      (w) =>
          w is CustomPaint &&
          w.painter != null &&
          w.painter.runtimeType.toString() == '_NoticeClosePainter',
    );
    expect(left, findsOneWidget);
    expect(close, findsOneWidget);
    // Same first-line box: both are vertically centred on the same line, and
    // the drawn X ink is the left icon's ~18px ink at 22 (the circle icons
    // draw ~83% of their em). A drawn X is used because the font's close
    // glyph matches either the ink or the stroke width, never both.
    expect(t.getCenter(close).dy, t.getCenter(left).dy);
    expect(t.getSize(close), const Size.square(18.3));
    expect(t.widget<Icon>(left).size, 22);
  });

  testWidgets('close button unless persistent; owner callback wins', (
    t,
  ) async {
    var n = 0;
    await t.pumpWidget(
      host((_) => OtpNotice(message: 'a', onDismiss: () => n++)),
    );
    await t.tap(find.byTooltip('Dismiss'));
    expect(n, 1);
    await t.pumpWidget(
      host(
        (_) => OtpNotice(
          message: 'a',
          dismiss: OtpNoticeDismiss.persistent,
          onDismiss: () => n++,
        ),
      ),
    );
    expect(find.byTooltip('Dismiss'), findsNothing);
  });

  testWidgets('action and detail', (t) async {
    var n = 0;
    await t.pumpWidget(
      host(
        (_) => OtpNotice(
          message: 'a',
          detail: 'technical',
          actionLabel: 'Retry',
          onAction: () => n++,
        ),
      ),
    );
    await t.tap(find.text('Retry'));
    expect(n, 1);
    await t.tap(find.text('Details'));
    await t.pumpAndSettle();
    expect(find.text('technical'), findsOneWidget);
  });

  testWidgets('a label without an action renders a disabled button', (t) async {
    await t.pumpWidget(
      host((_) => const OtpNotice(message: 'a', actionLabel: 'Retry')),
    );
    final button = t.widget<TextButton>(find.byType(TextButton));
    expect(button.onPressed, isNull);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('floating error stays past 30s until dismissed', (t) async {
    await t.pumpWidget(
      host(
        (c) => TextButton(
          onPressed: () => OtpNotices.of(c).show('boom'),
          child: const Text('go'),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(find.text('boom'), findsOneWidget);
    await t.pump(const Duration(seconds: 60));
    expect(find.text('boom'), findsOneWidget);
    await t.tap(find.byTooltip('Dismiss'));
    await t.pumpAndSettle();
    expect(find.text('boom'), findsNothing);
  });

  testWidgets('floating info auto-dismisses; same id replaces', (t) async {
    late BuildContext ctx;
    await t.pumpWidget(
      host((c) {
        ctx = c;
        return const SizedBox();
      }),
    );
    OtpNotices.of(ctx).show('one', id: 'x', severity: OtpNoticeSeverity.info);
    await t.pump();
    OtpNotices.of(ctx).show('two', id: 'x', severity: OtpNoticeSeverity.info);
    await t.pumpAndSettle(const Duration(milliseconds: 500));
    expect(find.text('one'), findsNothing);
    expect(find.text('two'), findsOneWidget);
    await t.pump(const Duration(milliseconds: 3500));
    expect(find.text('two'), findsOneWidget);
    await t.pump(const Duration(milliseconds: 1500));
    await t.pumpAndSettle();
    expect(find.text('two'), findsNothing);
  });

  testWidgets('single-line notice text and icon are vertically centered', (
    t,
  ) async {
    for (final s in OtpNoticeSeverity.values) {
      for (final close in [false, true]) {
        await t.pumpWidget(
          host(
            (_) => OtpNotice(
              message: 'Passkey verification did not complete.',
              severity: s,
              dismiss: OtpNoticeDismiss.manual,
              onDismiss: close ? () {} : null,
            ),
          ),
        );
        final box = t.getRect(find.byType(OtpNotice));
        final text = t.getRect(find.byType(SelectableText));
        final icon = t.getRect(find.byIcon(OtpNotice.iconFor(s)));
        final tag = '${s.name} close=$close';
        expect((text.center.dy - box.center.dy).abs(), lessThan(1), reason: 'text $tag');
        expect((icon.center.dy - box.center.dy).abs(), lessThan(1), reason: 'icon $tag');
      }
    }
  });

  testWidgets('multi-line notice keeps the icon on the first line', (t) async {
    await t.pumpWidget(
      host(
        (_) => SingleChildScrollView(
          child: SizedBox(
            width: 160,
            child: OtpNotice(message: 'word ' * 30, title: 'Title'),
          ),
        ),
      ),
    );
    final icon = t.getRect(find.byIcon(OtpNotice.iconFor(OtpNoticeSeverity.error)));
    final title = t.getRect(find.text('Title'));
    expect((icon.center.dy - title.center.dy).abs(), lessThan(1));
  });
}
