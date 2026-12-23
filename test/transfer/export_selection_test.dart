import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:otpanda_client/transfer/export_selection_presentation.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/transfer/export_routes.dart';
import 'package:otpanda_client/transfer/export_selection_page.dart';
import 'package:otpanda_client/transfer/export_seal.dart';
import 'package:otpanda_client/transfer/sealed_export_source.dart';

final _s = jsonDecode(
  File('test/transfer/fixtures/export-scenario.json').readAsStringSync(),
) as Map<String, dynamic>;

final class _Tr implements ExportTransport {
  List<String>? asked;
  @override
  Future<ExportBegin> begin({
    required String ephemeralKey,
    List<String>? entryIds,
  }) async {
    asked = entryIds;
    return ExportBegin(
      ownerId: _s['owner'] as String,
      deviceId: _s['device'] as String,
      generation: _s['generation'] as int,
      entries: [
        for (final e in (_s['begin'] as List).cast<Map>())
          ApprovedExportEntry(
            entryId: e['entryId'] as String,
            version: e['version'] as String,
            label: e['label'] as String?,
            account: e['account'] as String?,
            issuer: e['issuer'] as String?,
            catalogId: e['catalogId'] as String?,
          ),
      ],
      unavailable: const [],
      handle: Object(),
    );
  }

  @override
  Future<Map<String, Object?>> finish({
    required ExportBegin begin,
    required String ephemeralKey,
  }) async => jsonDecode(jsonEncode(_s['response'])) as Map<String, Object?>;
}

Widget _app(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildOtpandaTheme(Brightness.light),
  home: Scaffold(body: child),
);

List<ExportCandidate> _many(int n, {int idLen = 36}) => [
  for (var i = 0; i < n; i++)
    ExportCandidate(
      entryId: i.toString().padLeft(idLen, 'e'),
      title: 'Service $i',
      subtitle: 'user$i@example.test',
    ),
];

Widget _page(List<ExportCandidate> c, List<List<String>> made, {_Tr? tr}) =>
    _app(
      ExportSelectionPage(
        loadCandidates: () async => c,
        makeSource: (ids) {
          made.add(ids);
          final t = tr ?? _Tr();
          return SealedSeedExportSource(
            t,
            entryIds: ids,
            newKey: () => ExportEphemeralKey.fromScalarForTest(
              BigInt.parse(
                hex(unb64u(_s['clientScalar'] as String)),
                radix: 16,
              ),
            ),
          );
        },
      ),
    );

void main() {
  setUpAll(() async {
    for (final entry in {'Figtree':['Figtree-400.ttf','Figtree-500.ttf','Figtree-600.ttf','Figtree-700.ttf'], 'BricolageGrotesque':['BricolageGrotesque-700.ttf','BricolageGrotesque-800.ttf'], 'MaterialIcons':['MaterialIcons-Regular.otf']}.entries) {
      final font = FontLoader(entry.key);
      for (final name in entry.value) {
        final path = entry.key == 'MaterialIcons' ? '${Platform.environment['FLUTTER_ROOT'] ?? '/downloads/otpanda/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf' : 'assets/fonts/$name';
        font.addFont(Future.value(ByteData.sublistView(File(path).readAsBytesSync())));
      }
      await font.load();
    }
  });
  testWidgets('load failure notice fits 320px at 2x text', (t) async {
    t.view.physicalSize = const Size(320, 700);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
      theme: buildOtpandaTheme(Brightness.light),
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(2)), child: child!),
      home: ExportSelectionPage(loadCandidates: () async => throw StateError('unavailable'), makeSource: (_) => throw StateError('unused')),
    ));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await t.runAsync(() async {
      final image = await t.renderObject<RenderRepaintBoundary>(find.byType(RepaintBoundary).first).toImage();
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      Directory('build/test-evidence').createSync(recursive: true);
      await File('build/test-evidence/export-selection-notice-320.png').writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  });

  group('capacity from real shapes', () {
    final assertion = {
      'id': 'i' * 86,
      'rawId': 'i' * 86,
      'type': 'public-key',
      'response': {
        'clientDataJSON': 'a' * 300,
        'authenticatorData': 'b' * 100,
        'signature': 'c' * 200,
        'userHandle': 'u' * 86,
      },
    };
    Map<String, dynamic> fin(List<String> ids) => {
      'ephemeralKey': 'A' * 87,
      'entries': [
        for (final i in ids..sort()) {'entryId': i, 'version': 'a' * 64},
      ],
      'token': 'otpda_${'A' * 55}',
      'response': assertion,
    };
    test('200 ids of 36 chars fit and the allow-list agrees', () {
      final ids = [for (final c in _many(200)) c.entryId];
      expect(exportSelectionCapacity(ids), 200);
      expect(
        exportRequestAllowed('/v1/manage/totp/export-finish', fin(ids)),
        isTrue,
      );
      expect(
        exportRequestAllowed('/v1/manage/totp/export-begin', {
          'ephemeralKey': 'A' * 87,
          'entryIds': ids,
        }),
        isTrue,
      );
      expect(exportSelectionCapacity([...ids, 'z' * 36]), 200);
    });
    test('64 char ids: capacity is the largest count the real body allows', () {
      final ids = [for (final c in _many(250, idLen: 64)) c.entryId];
      final cap = exportSelectionCapacity(ids);
      expect(cap, lessThan(200));
      expect(cap, greaterThan(150));
      expect(
        exportRequestAllowed(
          '/v1/manage/totp/export-finish',
          fin(ids.take(cap).toList()),
        ),
        isTrue,
      );
    });
    test(
      'very long ids shrink the capacity, never to a body the API refuses',
      () {
        final ids = [
          for (var i = 0; i < 200; i++)
            '${i.toString().padLeft(4, '0')}${'x' * 252}',
        ];
        final cap = exportSelectionCapacity(ids);
        expect(cap, lessThan(100));
        expect(
          exportRequestAllowed(
            '/v1/manage/totp/export-finish',
            fin(ids.take(cap).toList()),
          ),
          isTrue,
        );
      },
    );
  });

  testWidgets(
    'a list that fits starts selected; continue exports exactly those ids and shows the QR',
    (t) async {
      final ids = [
        for (final e in (_s['begin'] as List).cast<Map>())
          e['entryId'] as String,
      ];
      final cands = [
        for (final i in ids) ExportCandidate(entryId: i, title: 'T $i'),
      ];
      final made = <List<String>>[];
      final tr = _Tr();
      await t.pumpWidget(_page(cands, made, tr: tr));
      await t.pumpAndSettle();
      expect(find.text('${ids.length} selected'), findsOneWidget);
      await t.tap(find.byKey(const Key('export-continue')));
      await t.pumpAndSettle();
      expect(made.single, ([...ids]..sort()));
      await t.tap(find.text('Google Authenticator'));
      await t.pumpAndSettle();
      expect(tr.asked, ([...ids]..sort()));
      expect(find.textContaining('QR code 1 of 1'), findsOneWidget);
      // One back arrow. From the QR it returns to the format tiles and the
      // codes are gone; the next one returns to the account selection.
      expect(find.byIcon(Icons.arrow_back), findsOneWidget);
      await t.tap(find.byKey(const Key('export-back')));
      await t.pumpAndSettle();
      expect(
        find.textContaining('QR code 1'),
        findsNothing,
        reason: 'secrets dropped on leaving the QR step',
      );
      expect(find.text('Google Authenticator'), findsOneWidget);
      expect(find.byKey(const Key('export-continue')), findsNothing);
      expect(find.byIcon(Icons.arrow_back), findsOneWidget);
      await t.tap(find.byKey(const Key('export-back')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('export-continue')), findsOneWidget);
    },
  );

  testWidgets(
    'over the limit: nothing preselected, select-all caps at 200, rest are disabled, continue sends 200',
    (t) async {
      final made = <List<String>>[];
      await t.pumpWidget(_page(_many(250), made));
      await t.pumpAndSettle();
      expect(
        find.textContaining(
          'You have 250 accounts. One export holds up to 200',
        ),
        findsOneWidget,
      );
      expect(find.text('0 selected'), findsOneWidget);
      expect(
        t
            .widget<FilledButton>(find.byKey(const Key('export-continue')))
            .onPressed,
        isNull,
      );
      await t.tap(find.byKey(const Key('export-select-shown')));
      await t.pumpAndSettle();
      expect(find.text('200 selected'), findsOneWidget);
      await t.tap(find.byKey(const Key('export-continue')));
      await t.pumpAndSettle();
      expect(made.single.length, 200);
      expect(made.single.toSet().length, 200);
    },
  );

  testWidgets(
    'search narrows the list and Select shown picks only those; unchecking frees room',
    (t) async {
      final made = <List<String>>[];
      await t.pumpWidget(_page(_many(250), made));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const Key('export-search')), 'Service 24');
      await t.pumpAndSettle();
      expect(find.text('Select shown'), findsOneWidget);
      await t.tap(find.byKey(const Key('export-select-shown')));
      await t.pumpAndSettle();
      // Service 24, 240..249 = 11
      expect(find.text('11 selected'), findsOneWidget);
      await t.tap(find.byKey(const Key('export-clear')));
      await t.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
    },
  );

  test('a queued last-slot choice cannot exceed capacity or bind the wrong run', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final state = container.read(exportSelectionPresentation.notifier);
    final entries = _many(202);
    expect(state.beginLoad(), isTrue);
    expect(state.beginLoad(), isFalse);
    state.load(entries);
    state.selectShown();
    state.toggle(entries[0].entryId, false);
    state.toggle(entries[200].entryId, true);
    state.toggle(entries[201].entryId, true);
    state.toggle('not-in-catalogue', true);
    final chosen = container.read(exportSelectionPresentation);
    expect(chosen.selected, hasLength(200));
    expect(chosen.selected, contains(entries[200].entryId));
    expect(chosen.selected, isNot(contains(entries[201].entryId)));
    state.chooseExport();
    state.back(0);
    state.chooseExport();
    state.back(0);
    expect(container.read(exportSelectionPresentation).phase, ExportSelectionPhase.exporting);
    expect(container.read(exportSelectionPresentation).exporting, hasLength(200));
  });

  testWidgets('search and exact choice survive returning from export formats', (t) async {
    t.view.physicalSize = const Size(390, 760);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final made = <List<String>>[];
    await t.pumpWidget(_page(_many(12), made));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('export-clear')));
    await t.enterText(find.byKey(const Key('export-search')), 'Service 10');
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('export-select-shown')));
    await t.pump();
    final go = t.widget<FilledButton>(find.byKey(const Key('export-continue'))).onPressed!;
    go();
    go();
    await t.pumpAndSettle();
    expect(made.single, [_many(12)[10].entryId]);
    await t.tap(find.byKey(const Key('export-back')));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(find.byKey(const Key('export-search'))).controller!.text, 'Service 10');
    expect(find.text('1 selected'), findsOneWidget);
    expect(find.text('Service 11'), findsNothing);
    final dir = Platform.environment['SCREENSHOT_DIR'];
    if (dir != null) {
      final boundary = t.renderObject<RenderRepaintBoundary>(find.byType(RepaintBoundary).first);
      await t.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        File('$dir/otp669-export-choices.png').writeAsBytesSync(bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes));
        image.dispose();
      });
    }
  });

  testWidgets('empty list and load failure are plain and recoverable', (
    t,
  ) async {
    await t.pumpWidget(_page(const [], []));
    await t.pumpAndSettle();
    expect(find.text('There are no accounts to export.'), findsOneWidget);
    var fail = true;
    await t.pumpWidget(
      _app(
        ExportSelectionPage(
          key: const ValueKey('second'),
          loadCandidates: () async {
            if (fail) throw StateError('x');
            return _many(2);
          },
          makeSource: (_) => throw StateError('unused'),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Could not load your accounts.'), findsOneWidget);
    expect(t.widget<OtpNotice>(find.byType(OtpNotice)).severity, OtpNoticeSeverity.error);
    expect(t.widget<OtpNotice>(find.byType(OtpNotice)).dismiss, OtpNoticeDismiss.manual);
    fail = false;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(find.text('2 selected'), findsOneWidget);
  });
}
