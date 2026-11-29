import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/transfer/export_seal.dart';
import 'package:otpanda_client/transfer/sealed_export_source.dart';
import 'package:otpanda_client/transfer/export_pages.dart';
import 'package:otpanda_client/transfer/export_plan.dart';
import 'package:otpanda_client/transfer/qr_view.dart';

// Widget proof with the REAL SealedSeedExportSource and opener; only the
// network transport is faked. Secrets and keys are synthetic fixtures made by
// the API's own seal code.
Map<String, dynamic> _fixture(String n) =>
    jsonDecode(File('test/transfer/fixtures/$n').readAsStringSync())
        as Map<String, dynamic>;

Widget _app(Widget child) =>
    MaterialApp(theme: buildOtpandaTheme(Brightness.light), home: child);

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

void main() {
  late Map<String, dynamic> s;
  setUp(() => s = _fixture('export-scenario.json'));
  ExportEphemeralKey key() => ExportEphemeralKey.fromScalarForTest(
    BigInt.parse(hex(unb64u(s['clientScalar'] as String)), radix: 16),
  );

  Future<(_Transport, Map<String, String>, List<String>)> open(
    WidgetTester t, {
    bool Function(String)? ok,
    Object? Function()? beforeFinish,
  }) async {
    final tr = _Transport(s);
    final saved = <String, String>{};
    final order = <String>[];
    var n = 0;
    await t.pumpWidget(
      _app(
        ExportCodesPage(
          entries: SealedSeedExportSource(tr, newKey: key),
          saveFile: (name, text) async {
            order.add('save:$name');
            saved[name] = text;
            return ok?.call(name) ?? true;
          },
          newUuid: () =>
              '00000000-0000-4000-8000-${(n++).toString().padLeft(12, '0')}',
        ),
      ),
    );
    await t.pumpAndSettle();
    return (tr, saved, order);
  }

  testWidgets(
    'first screen is format tiles only: no confirm button, one back arrow, no secrets',
    (t) async {
      final (tr, _, _) = await open(t);
      for (final label in [
        'Google Authenticator',
        'Aegis',
        'Bitwarden JSON',
        'Bitwarden CSV',
        'Key links',
      ]) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      expect(find.text('Confirm with passkey'), findsNothing);
      expect(find.byType(FilledButton), findsNothing);
      expect(find.byIcon(Icons.arrow_back), findsOneWidget);
      expect(
        tr.begins,
        0,
        reason: 'nothing asked of the passkey until a tile is tapped',
      );
    },
  );

  for (final (label, file) in [
    ('Aegis', 'otpanda-aegis.json'),
    ('Bitwarden JSON', 'otpanda-bitwarden.json'),
    ('Bitwarden CSV', 'otpanda-bitwarden.csv'),
    ('Key links', 'otpanda-keys.txt'),
  ]) {
    testWidgets(
      'tapping $label goes straight to one passkey step, then saves $file and keeps nothing on screen',
      (t) async {
        final (tr, saved, order) = await open(t);
        await t.tap(find.text(label));
        await t.pumpAndSettle();
        expect(tr.begins, 1);
        expect(tr.finishes, 1);
        expect(order, ['save:$file']);
        expect(saved[file], isNotEmpty);
        expect(find.textContaining('File saved.'), findsOneWidget);
        expect(find.textContaining('QR code 1'), findsNothing);
        expect(
          find.text(label),
          findsOneWidget,
          reason: 'tiles are back for another format',
        );
        // Another format is a fresh passkey step, never a reuse of the held secrets.
        await t.tap(find.text('Aegis'));
        await t.pumpAndSettle();
        expect(tr.finishes, 2);
      },
    );
  }

  testWidgets(
    'a save that is cancelled says so, saves once, and the tiles stay',
    (t) async {
      final (tr, _, order) = await open(t, ok: (_) => false);
      await t.tap(find.text('Aegis'));
      await t.pumpAndSettle();
      expect(order, ['save:otpanda-aegis.json']);
      expect(find.text('Not saved.'), findsOneWidget);
      expect(find.text('File saved.'), findsNothing);
      expect(tr.finishes, 1);
      expect(find.text('Aegis'), findsOneWidget);
    },
  );

  for (final (outcome, text) in [
    (ExportAuthOutcome.cancelled, 'Cancelled. Nothing was shown.'),
    (ExportAuthOutcome.failed, 'Confirmation failed. Nothing was shown.'),
    (ExportAuthOutcome.unavailable, 'not available in this app yet'),
  ]) {
    for (final tile in ['Google Authenticator', 'Aegis']) {
      testWidgets(
        'passkey ${outcome.name} on $tile: message, tiles stay, nothing saved or shown',
        (t) async {
          final saved = <String>[];
          await t.pumpWidget(
            _app(
              ExportCodesPage(
                entries: SealedSeedExportSource(
                  _Throwing(ExportAuthException(outcome)),
                  newKey: key,
                ),
                saveFile: (n, x) async {
                  saved.add(n);
                  return true;
                },
                newUuid: () => '00000000-0000-4000-8000-000000000000',
              ),
            ),
          );
          await t.tap(find.text(tile));
          await t.pumpAndSettle();
          expect(find.textContaining(text), findsOneWidget);
          expect(saved, isEmpty);
          expect(find.textContaining('QR code 1'), findsNothing);
          expect(
            find.text(tile),
            findsOneWidget,
            reason: 'retry is one tap away',
          );
        },
      );
    }
  }

  testWidgets(
    'QR success: single back arrow returns to tiles and drops the codes; system back does the same',
    (t) async {
      final (tr, _, _) = await open(t);
      await t.tap(find.text('Google Authenticator'));
      await t.pumpAndSettle();
      expect(find.textContaining('QR code 1 of 1'), findsOneWidget);
      expect(find.byIcon(Icons.arrow_back), findsOneWidget);
      expect(
        find.text('Aegis'),
        findsNothing,
        reason: 'no file buttons under the QR',
      );
      await t.tap(find.byKey(const Key('export-back')));
      await t.pumpAndSettle();
      expect(find.textContaining('QR code 1'), findsNothing);
      expect(find.text('Aegis'), findsOneWidget);
      await t.tap(find.text('Google Authenticator'));
      await t.pumpAndSettle();
      expect(
        tr.finishes,
        2,
        reason: 'showing the codes again needs a new passkey step',
      );
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.textContaining('QR code 1'), findsNothing);
      expect(find.text('Aegis'), findsOneWidget);
    },
  );

  testWidgets(
    'background on the QR hides it and shows the tiles; background mid-save-passkey saves nothing',
    (t) async {
      final tr = _Transport(s)..finishGate = Completer<void>();
      final saved = <String>[];
      await t.pumpWidget(
        _app(
          ExportCodesPage(
            entries: SealedSeedExportSource(tr, newKey: key),
            saveFile: (n, x) async {
              saved.add(n);
              return true;
            },
            newUuid: () => '00000000-0000-4000-8000-000000000000',
          ),
        ),
      );
      await t.tap(find.text('Aegis'));
      await t.pump();
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      tr.finishGate!.complete();
      await t.pumpAndSettle();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(
        saved,
        isEmpty,
        reason: 'late reply after backgrounding is never written',
      );
      expect(find.text('Aegis'), findsOneWidget);
    },
  );

  testWidgets('disposing while a file passkey step is pending writes nothing', (
    t,
  ) async {
    final tr = _Transport(s)..finishGate = Completer<void>();
    final saved = <String>[];
    await t.pumpWidget(
      _app(
        ExportCodesPage(
          entries: SealedSeedExportSource(tr, newKey: key),
          saveFile: (n, x) async {
            saved.add(n);
            return true;
          },
          newUuid: () => '00000000-0000-4000-8000-000000000000',
        ),
      ),
    );
    await t.tap(find.text('Key links'));
    await t.pump();
    await t.pump();
    await t.pumpWidget(_app(const SizedBox()));
    tr.finishGate!.complete();
    await t.pumpAndSettle();
    expect(saved, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'a second tap while one export is running does not start another',
    (t) async {
      final tr = _Transport(s)..finishGate = Completer<void>();
      await t.pumpWidget(
        _app(
          ExportCodesPage(
            entries: SealedSeedExportSource(tr, newKey: key),
            saveFile: (n, x) async => true,
            newUuid: () => '00000000-0000-4000-8000-000000000000',
          ),
        ),
      );
      await t.tap(find.text('Aegis'));
      await t.pump();
      await t.pump();
      await t.tap(find.text('Key links'), warnIfMissed: false);
      await t.tap(find.text('Aegis'), warnIfMissed: false);
      await t.pump();
      expect(tr.begins, 1);
      tr.finishGate!.complete();
      await t.pumpAndSettle();
      expect(tr.begins, 1);
    },
  );

  testWidgets('late save result cannot replace the background hidden state', (
    t,
  ) async {
    final tr = _Transport(s);
    final result = Completer<bool>();
    var saverEntered = false;
    await t.pumpWidget(
      _app(
        ExportCodesPage(
          entries: SealedSeedExportSource(tr, newKey: key),
          saveFile: (name, text) {
            saverEntered = true;
            return result.future;
          },
          newUuid: () => '00000000-0000-4000-8000-000000000000',
        ),
      ),
    );
    await t.tap(find.text('Aegis'));
    for (var i = 0; i < 100 && !saverEntered; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(saverEntered, isTrue);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    result.complete(true);
    await t.pumpAndSettle();
    expect(find.textContaining('Hidden.'), findsOneWidget);
    expect(find.textContaining('File saved.'), findsNothing);
    expect(find.text('Aegis'), findsOneWidget);
  });

  Future<(_Transport, List<String>)> pending(
    WidgetTester t,
    String tile,
  ) async {
    final tr = _Transport(s)..finishGate = Completer<void>();
    final saved = <String>[];
    await t.pumpWidget(
      _app(
        ExportCodesPage(
          entries: SealedSeedExportSource(tr, newKey: key),
          saveFile: (n, x) async {
            saved.add(n);
            return true;
          },
          newUuid: () => '00000000-0000-4000-8000-000000000000',
        ),
      ),
    );
    await t.tap(find.text(tile));
    await t.pump();
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    return (tr, saved);
  }

  testWidgets(
    'passkey success arrives WHILE inactive: nothing saved until resumed, then saved once',
    (t) async {
      final (tr, saved) = await pending(t, 'Aegis');
      tr.finishGate!.complete();
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(saved, isEmpty, reason: 'not adopted while only inactive');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(saved, ['otpanda-aegis.json']);
      expect(find.textContaining('Hidden.'), findsNothing);
    },
  );

  testWidgets(
    'passkey success arrives WHILE inactive: QR not rendered until resumed',
    (t) async {
      final (tr, _) = await pending(t, 'Google Authenticator');
      tr.finishGate!.complete();
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(QrView), findsNothing);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(find.byType(QrView), findsWidgets);
      expect(find.textContaining('Hidden.'), findsNothing);
    },
  );

  testWidgets(
    'inactive then paused before the result: the late result is discarded, nothing saved',
    (t) async {
      final (tr, saved) = await pending(t, 'Aegis');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      tr.finishGate!.complete();
      await t.pumpAndSettle();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(saved, isEmpty);
      expect(find.text('Aegis'), findsOneWidget);
    },
  );

  testWidgets(
    'inactive then resumed before the result (sheet closes first): saved once',
    (t) async {
      final (tr, saved) = await pending(t, 'Aegis');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      tr.finishGate!.complete();
      await t.pumpAndSettle();
      expect(saved, ['otpanda-aegis.json']);
    },
  );

  testWidgets('without a file saver only the QR tile is offered', (t) async {
    await t.pumpWidget(
      _app(
        ExportCodesPage(
          entries: SealedSeedExportSource(_Transport(s), newKey: key),
        ),
      ),
    );
    expect(find.text('Google Authenticator'), findsOneWidget);
    expect(find.text('Aegis'), findsNothing);
  });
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
