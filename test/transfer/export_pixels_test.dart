import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/transfer/export_seal.dart';
import 'package:otpanda_client/transfer/sealed_export_source.dart';
import 'package:otpanda_client/transfer/export_pages.dart';
import 'package:otpanda_client/transfer/export_plan.dart';

// Widget proof with the REAL SealedSeedExportSource and opener; only the
// network transport is faked. Secrets and keys are synthetic fixtures made by
// the API's own seal code.
Map<String, dynamic> _fixture(String n) =>
    jsonDecode(File('test/transfer/fixtures/$n').readAsStringSync())
        as Map<String, dynamic>;


final class _Transport implements ExportTransport {
  _Transport(this.s);
  final Map<String, dynamic> s;
  int begins = 0, finishes = 0;
  List<String> unavailable = const [];
  Completer<void>? beginGate, finishGate;

  @override
  Future<ExportBegin> begin({
    required String ephemeralKey,
    List<String>? entryIds,
  }) async {
    begins++;
    await beginGate?.future;
    return ExportBegin(
      ownerId: s['owner'] as String,
      deviceId: s['device'] as String,
      generation: s['generation'] as int,
      entries: [
        for (final e in (s['begin'] as List).cast<Map>())
          ApprovedExportEntry(
            entryId: e['entryId'] as String,
            version: e['version'] as String,
            label: e['label'] as String?,
            account: e['account'] as String?,
            issuer: e['issuer'] as String?,
            catalogId: e['catalogId'] as String?,
          ),
      ],
      unavailable: unavailable,
      handle: Object(),
    );
  }

  @override
  Future<Map<String, Object?>> finish({
    required ExportBegin begin,
    required String ephemeralKey,
  }) async {
    finishes++;
    await finishGate?.future;
    return jsonDecode(jsonEncode(s['response'])) as Map<String, Object?>;
  }
}

Future<void> _fonts() async {
  for (final f in [
    ('Figtree', [400, 500, 600, 700]),
    ('BricolageGrotesque', [700, 800]),
  ]) {
    final l = FontLoader(f.$1);
    for (final w in f.$2) {
      l.addFont(
        Future.value(
          ByteData.sublistView(
            File('assets/fonts/${f.$1}-$w.ttf').readAsBytesSync(),
          ),
        ),
      );
    }
    await l.load();
  }
  var root = File(Platform.resolvedExecutable).parent;
  const rel = 'bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';
  while (!File('${root.path}/$rel').existsSync()) {
    if (root.parent.path == root.path) {
      throw StateError('Flutter icon font not found');
    }
    root = root.parent;
  }
  final icons = FontLoader('MaterialIcons')
    ..addFont(
      Future.value(
        ByteData.sublistView(File('${root.path}/$rel').readAsBytesSync()),
      ),
    );
  await icons.load();
}

void main() {
  late Map<String, dynamic> s;
  setUpAll(_fonts);
  setUp(() => s = _fixture('export-scenario.json'));
  ExportEphemeralKey key() => ExportEphemeralKey.fromScalarForTest(
    BigInt.parse(hex(unb64u(s['clientScalar'] as String)), radix: 16),
  );
  Future<void> shot(WidgetTester t, String name) async {
    await t.runAsync(() async {
      final img = await t
          .renderObject<RenderRepaintBoundary>(find.byKey(const Key('shot')))
          .toImage(pixelRatio: 1.5);
      final d = await img.toByteData(format: ui.ImageByteFormat.png);
      Directory('build/test-evidence').createSync(recursive: true);
      File('build/test-evidence/export-$name.png')
          .writeAsBytesSync(d!.buffer.asUint8List());
    });
  }

  for (final b in Brightness.values) {
    for (final w in [320.0, 390.0]) {
      testWidgets(
        'pixels ${b.name} ${w.toInt()}: tiles, cancelled message, QR',
        (t) async {
          t.view.physicalSize = Size(w, 800);
          t.view.devicePixelRatio = 1;
          addTearDown(t.view.reset);
          Widget page(ExportTransport tr) => MaterialApp(
            theme: buildOtpandaTheme(b),
            home: RepaintBoundary(
              key: const Key('shot'),
              child: ExportCodesPage(
                entries: SealedSeedExportSource(tr, newKey: key),
                saveFile: (n, x) async => true,
                newUuid: () => '00000000-0000-4000-8000-000000000000',
              ),
            ),
          );
          final tag = '${b.name}-${w.toInt()}';
          await t.pumpWidget(
            page(
              _Throwing(const ExportAuthException(ExportAuthOutcome.cancelled)),
            ),
          );
          await t.pumpAndSettle();
          await shot(t, 'tiles-$tag');
          await t.tap(find.text('Aegis'));
          await t.pumpAndSettle();
          expect(find.textContaining('Cancelled'), findsOneWidget);
          await shot(t, 'cancelled-$tag');
          await t.pumpWidget(page(_Transport(s)));
          await t.pumpAndSettle();
          await t.tap(find.text('Google Authenticator'));
          await t.pumpAndSettle();
          expect(find.textContaining('QR code 1 of 1'), findsOneWidget);
          await shot(t, 'qr-$tag');
        },
      );
    }
  }
}

final class _Throwing implements ExportTransport {
  _Throwing(this.e);
  final Object e;
  @override
  Future<ExportBegin> begin({
    required String ephemeralKey,
    List<String>? entryIds,
  }) async => throw e;
  @override
  Future<Map<String, Object?>> finish({
    required ExportBegin begin,
    required String ephemeralKey,
  }) async => throw e;
}
