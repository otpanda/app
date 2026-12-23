import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/client_second_factor_pending.dart';
import 'package:otpanda_client/otp_notice.dart';

class Live implements RealtimeBridge {
  void Function(String)? listener;
  @override
  void Function() realtimeSubscribe(void Function(String) l) {
    listener = l;
    return () => listener = null;
  }
}

class Fake implements ClientApprovalBridge {
  final calls = <List<String>>[];
  String status =
      '{"pending":[{"pendingId":"p1","expiresInMs":600000,"choices":["11","22","33"]}]}';
  String approveResult = 'approved';
  @override
  Future<String> clientApproval(
    String action, [
    String pendingId = '',
    String number = '',
  ]) async {
    calls.add([action, pendingId, number]);
    return action == 'status' ? status : approveResult;
  }
}

class Failing extends Fake {
  bool fail = false;
  @override
  Future<String> clientApproval(
    String action, [
    String pendingId = '',
    String number = '',
  ]) async {
    if (fail) throw StateError('network');
    return super.clientApproval(action, pendingId, number);
  }
}

class Sequenced extends Fake {
  final reads = <Completer<String>>[];
  @override
  Future<String> clientApproval(
    String action, [
    String pendingId = '',
    String number = '',
  ]) async {
    calls.add([action, pendingId, number]);
    if (action != 'status') throw StateError('unknown outcome');
    final read = Completer<String>();
    reads.add(read);
    return read.future;
  }
}

void main() {
  testWidgets('refresh failure keeps the live card and shows a retry notice', (
    t,
  ) async {
    final f = Failing(), live = Live();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClientSecondFactorPending(approver: f, realtime: live),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('card-approve')), findsOneWidget);
    f.fail = true;
    live.listener!('changed');
    await t.pump();
    await t.pump();
    expect(find.byKey(const ValueKey('card-approve')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('client-approval-refresh-failed')),
      findsOneWidget,
    );
  });
  testWidgets('replacing the approver clears old rows and resubscribes', (
    t,
  ) async {
    final f1 = Fake(), f2 = Fake()..status = '{"pending":[]}', live = Live();
    Widget app(Fake f) => MaterialApp(
      home: Scaffold(
        body: ClientSecondFactorPending(approver: f, realtime: live),
      ),
    );
    await t.pumpWidget(app(f1));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('card-approve')), findsOneWidget);
    await t.pumpWidget(app(f2));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('card-approve')), findsNothing);
    expect(f2.calls.any((c) => c[0] == 'status'), isTrue);
  });

  test('parse keeps only well-formed rows and ignores absolute expiry', () {
    final rows = ClientApprovalRequest.parse(
      '{"pending":[{"pendingId":"a","expiresInMs":-5,"choices":["11","22","33"]},'
      '{"pendingId":"b","expiresInMs":1,"choices":["11","11","33"]},'
      '{"pendingId":"c","expiresInMs":1,"choices":["1","22","33"]}]}',
    );
    expect(rows.map((r) => r.pendingId), ['a']);
  });
  testWidgets('number choices stay on one line on a narrow, large-text phone', (
    t,
  ) async {
    t.view.physicalSize = const Size(320, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final f = Fake(), live = Live();
    await t.pumpWidget(
      MaterialApp(
        builder: (c, w) => MediaQuery(
          data: MediaQuery.of(c)
              .copyWith(textScaler: const TextScaler.linear(1.6)),
          child: w!,
        ),
        home: Scaffold(
          body: ClientSecondFactorPending(approver: f, realtime: live),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('card-approve')));
    await t.pumpAndSettle();
    final ys = [
      for (final n in ['11', '22', '33'])
        t.getTopLeft(find.byKey(ValueKey('choice-$n'))).dy,
    ];
    expect(ys.toSet().length, 1, reason: 'all on one row');
    final dialog = t.getRect(find.byType(AlertDialog));
    for (final n in ['11', '22', '33']) {
      final r = t.getRect(find.byKey(ValueKey('choice-$n')));
      expect(r.left, greaterThanOrEqualTo(dialog.left));
      expect(r.right, lessThanOrEqualTo(dialog.right));
    }
    expect(t.takeException(), isNull);
  });
  testWidgets('card shows, number pick approves, deny sends deny', (t) async {
    final f = Fake(), live = Live();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClientSecondFactorPending(approver: f, realtime: live),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Someone is signing in to your account'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('card-approve')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('choice-22')));
    await t.pumpAndSettle();
    expect(f.calls.any((c) => c[0] == 'approve' && c[2] == '22'), isTrue);
    await t.tap(find.byKey(const ValueKey('card-deny')));
    await t.pumpAndSettle();
    expect(f.calls.any((c) => c[0] == 'deny' && c[1] == 'p1'), isTrue);
  });
  testWidgets('realtime changed refetches', (t) async {
    final f = Fake(), live = Live();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClientSecondFactorPending(approver: f, realtime: live),
        ),
      ),
    );
    await t.pumpAndSettle();
    final before = f.calls.length;
    live.listener!('changed');
    await t.pumpAndSettle();
    expect(f.calls.length, before + 1);
  });

  Widget host(Fake f, Live live) => MaterialApp(
    home: Scaffold(
      body: ClientSecondFactorPending(approver: f, realtime: live),
    ),
  );
  testWidgets('old number dialog cannot send for the replacement account', (
    t,
  ) async {
    final f1 = Fake(), f2 = Fake(), live = Live();
    await t.pumpWidget(host(f1, live));
    await t.pumpAndSettle();
    final saved = live.listener!;
    await t.tap(find.byKey(const ValueKey('card-approve')));
    await t.pumpAndSettle();
    await t.pumpWidget(host(f2, live));
    await t.pumpAndSettle();
    final seen = f2.calls.length;
    expect(live.listener, isNotNull);
    saved('changed');
    await t.tap(find.byKey(const ValueKey('choice-22')));
    await t.pumpAndSettle();
    expect(f1.calls.map((c) => c.first), ['status']);
    expect(f2.calls.length, seen);
    expect(f2.calls.every((c) => c.first == 'status'), isTrue);
  });

  testWidgets(
    'unknown outcome waits for a status read started after the decision',
    (t) async {
      final s = Sequenced(), live = Live();
      await t.pumpWidget(host(s, live));
      s.reads.single.complete(s.status);
      await t.pumpAndSettle();
      live.listener!('changed');
      final deny = t
          .widget<TextButton>(find.byKey(const ValueKey('card-deny')))
          .onPressed!;
      deny();
      deny();
      await t.pump();
      expect(s.calls.where((c) => c.first == 'deny'), hasLength(1));
      expect(
        find.byKey(const ValueKey('client-approval-notice')),
        findsNothing,
      );
      s.reads[1].complete(s.status);
      await t.pump();
      expect(s.reads, hasLength(3));
      expect(
        find.byKey(const ValueKey('client-approval-notice')),
        findsNothing,
      );
      s.reads[2].complete('{"pending":[]}');
      await t.pumpAndSettle();
      expect(find.text('This request is no longer pending.'), findsOneWidget);
      expect(find.textContaining('Request denied'), findsNothing);
    },
  );

  testWidgets('synthetic number chooser is legible at 320px and 200 percent', (
    t,
  ) async {
    final out = Platform.environment['CLIENT_APPROVAL_PROOF'];
    if (out == null) return;
    t.view.physicalSize = const Size(320, 720);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.runAsync(() async {
      final loader = FontLoader('Figtree')
        ..addFont(
          File('assets/fonts/Figtree-400.ttf')
              .readAsBytes()
              .then(ByteData.sublistView),
        );
      await loader.load();
      final fontPath =
          '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';
      final icons = FontLoader('MaterialIcons')
        ..addFont(File(fontPath).readAsBytes().then(ByteData.sublistView));
      await icons.load();
    });
    final f = Fake(), live = Live(), pixels = GlobalKey();
    await t.pumpWidget(
      RepaintBoundary(
        key: pixels,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: 'Figtree'),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(
            body: ClientSecondFactorPending(approver: f, realtime: live),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('card-approve')));
    await t.pumpAndSettle();
    final sizes = [
      '11',
      '22',
      '33',
    ].map((n) => t.getSize(find.byKey(ValueKey('choice-$n'))).height);
    expect(sizes.toSet(), {80.0});
    expect(t.takeException(), isNull);
    await t.runAsync(() async {
      final image =
          await (pixels.currentContext!.findRenderObject()
                  as RenderRepaintBoundary)
              .toImage();
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(out).create(recursive: true);
        await File('$out/numbers-320-200.png')
            .writeAsBytes(data!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  });

  OtpNoticeSeverity? severityOf(WidgetTester t, String key) =>
      t.widgetList<OtpNotice>(find.byKey(ValueKey(key))).firstOrNull?.severity;

  testWidgets('refresh failure is a warning notice, not a list tile', (
    t,
  ) async {
    final f = Failing(), live = Live();
    await t.pumpWidget(host(f, live));
    await t.pumpAndSettle();
    f.fail = true;
    live.listener!('changed');
    await t.pump();
    await t.pump();
    expect(
      severityOf(t, 'client-approval-refresh-failed'),
      OtpNoticeSeverity.warning,
    );
  });
  for (final c in [
    ('approved', 22, OtpNoticeSeverity.success, 'Approved. The other device'),
    ('denied', null, OtpNoticeSeverity.info, 'Request denied.'),
    ('denied', 22, OtpNoticeSeverity.warning, 'Wrong number.'),
  ]) {
    testWidgets(
      'outcome ${c.$1} ${c.$2} shows a ${c.$3.name} notice, closable',
      (t) async {
        final f = Fake()..approveResult = c.$1, live = Live();
        await t.pumpWidget(host(f, live));
        await t.pumpAndSettle();
        if (c.$2 == null) {
          await t.tap(find.byKey(const ValueKey('card-deny')));
        } else {
          await t.tap(find.byKey(const ValueKey('card-approve')));
          await t.pumpAndSettle();
          await t.tap(find.byKey(ValueKey('choice-${c.$2}')));
        }
        await t.pumpAndSettle();
        expect(severityOf(t, 'client-approval-notice'), c.$3);
        expect(find.textContaining(c.$4), findsOneWidget);
        await t.tap(find.byTooltip('Dismiss'));
        await t.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('client-approval-notice')),
          findsNothing,
        );
      },
    );
  }
  testWidgets('an unreachable server while deciding is an error notice', (
    t,
  ) async {
    final f = Failing(), live = Live();
    await t.pumpWidget(host(f, live));
    await t.pumpAndSettle();
    f.fail = true;
    await t.tap(find.byKey(const ValueKey('card-deny')));
    await t.pumpAndSettle();
    expect(severityOf(t, 'client-approval-notice'), OtpNoticeSeverity.error);
    expect(find.textContaining('Could not reach the server'), findsOneWidget);
  });
  for (final (width, scale) in [(320.0, 1.0), (320.0, 2.0), (360.0, 2.0)]) {
    testWidgets('narrow card at ${width.toInt()}px, ${scale}x text stacks', (
      t,
    ) async {
      t.view.physicalSize = Size(width, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          builder: (c, w) => MediaQuery(
            data: MediaQuery.of(c)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: w!,
          ),
          home: Scaffold(
            body: ClientSecondFactorPending(approver: Fake(), realtime: Live()),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      final title = t.getRect(
        find.text('Someone is signing in to your account'),
      );
      final approve = t.getRect(find.byKey(const ValueKey('card-approve')));
      final deny = t.getRect(find.byKey(const ValueKey('card-deny')));
      expect(approve.top, greaterThanOrEqualTo(title.bottom));
      for (final r in [title, approve, deny]) {
        expect(r.left, greaterThanOrEqualTo(0));
        expect(r.right, lessThanOrEqualTo(width));
      }
    });
  }
  testWidgets('wide card keeps the buttons beside the text', (t) async {
    t.view.physicalSize = const Size(800, 600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClientSecondFactorPending(approver: Fake(), realtime: Live()),
        ),
      ),
    );
    await t.pumpAndSettle();
    final title = t.getRect(find.text('Someone is signing in to your account'));
    final approve = t.getRect(find.byKey(const ValueKey('card-approve')));
    expect(approve.top, lessThan(title.bottom));
    expect(approve.left, greaterThan(title.right));
  });
}
