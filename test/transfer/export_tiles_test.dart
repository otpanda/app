import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/otp_notice.dart';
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

Future<void> resume(WidgetTester t) async {
  // Real foreground return, including hidden. A result opened in the
  // background must still pass the existing secret-wipe guards.
  if (t.binding.lifecycleState == AppLifecycleState.paused) {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  }
  if (t.binding.lifecycleState == AppLifecycleState.hidden) {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  }
  t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

void main() {
  setUpAll(() async {
    final icons = FontLoader('MaterialIcons');
    icons.addFont(Future.value(ByteData.sublistView(File(
      '${Platform.environment['FLUTTER_ROOT'] ?? '/downloads/otpanda/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    ).readAsBytesSync())));
    await icons.load();
    for (final entry in {'Figtree': ['Figtree-400.ttf', 'Figtree-500.ttf', 'Figtree-600.ttf', 'Figtree-700.ttf'], 'BricolageGrotesque': ['BricolageGrotesque-700.ttf', 'BricolageGrotesque-800.ttf']}.entries) {
      final font = FontLoader(entry.key);
      for (final file in entry.value) {
        font.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$file').readAsBytesSync())));
      }
      await font.load();
    }
  });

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
        expect(t.widget<OtpNotice>(find.byType(OtpNotice)).severity, OtpNoticeSeverity.success);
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

  testWidgets('export failure notice fits narrow large-text view', (t) async {
    t.view.physicalSize = const Size(320, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final gate = Completer<void>();
    final tr = _Throwing(ExportAuthException(ExportAuthOutcome.unavailable), gate: gate);
    await t.pumpWidget(MaterialApp(
      theme: buildOtpandaTheme(Brightness.light),
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(2)), child: child!),
      home: ExportCodesPage(entries: SealedSeedExportSource(tr, newKey: key)),
    ));
    final title = find.text('Google Authenticator');
    final tile = find.byKey(const Key('export-format-qr'));
    void expectWholeWords() {
      final paragraph = t.renderObject<RenderParagraph>(title);
      for (final (start, end) in [(0, 6), (7, 20)]) {
        expect(paragraph.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: end)), hasLength(1));
      }
    }
    expectWholeWords();
    await t.tap(title);
    await t.pump();
    expect(find.descendant(of: tile, matching: find.byType(CircularProgressIndicator)), findsOneWidget);
    expectWholeWords();
    gate.complete();
    await t.pumpAndSettle();
    expectWholeWords();
    expect(t.widget<OtpNotice>(find.byType(OtpNotice)).severity, OtpNoticeSeverity.error);
    expect(t.takeException(), isNull);
    await t.runAsync(() async {
      final image = await t.renderObject<RenderRepaintBoundary>(find.byType(RepaintBoundary).first).toImage();
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      Directory('build/test-evidence').createSync(recursive: true);
      await File('build/test-evidence/export-notice-320-large.png').writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  });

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
    'passkey result in background is wiped on the real hidden return transition',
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
      await t.pump(const Duration(milliseconds: 200));
      expect(
        saved,
        isEmpty,
        reason: 'nothing is written while the app is still backgrounded',
      );
      await resume(t);
      await t.pumpAndSettle();
      // The result opened secrets while paused. The hidden transition on
      // return must wipe those secrets rather than save them.
      expect(saved, isEmpty);
      expect(find.textContaining('Hidden.'), findsOneWidget);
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
    await resume(t);
    await t.pump();
    result.complete(true);
    await t.pumpAndSettle();
    // The plain (non-live) saver cannot be told about the chooser, so an
    // app that left drops the attempt (older behaviour, kept for this API).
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
      await resume(t);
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
      await resume(t);
      await t.pumpAndSettle();
      expect(find.byType(QrView), findsWidgets);
      expect(find.textContaining('Hidden.'), findsNothing);
    },
  );

  testWidgets(
    'inactive then paused result: secrets are wiped by hidden before resume',
    (t) async {
      final (tr, saved) = await pending(t, 'Aegis');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      tr.finishGate!.complete();
      await t.pump(const Duration(milliseconds: 200));
      expect(saved, isEmpty, reason: 'nothing written while backgrounded');
      await resume(t);
      await t.pumpAndSettle();
      expect(saved, isEmpty);
      expect(find.textContaining('Hidden.'), findsOneWidget);
    },
  );

  // ---- operation-bound saver (ExportFileSaverLive) ----
  Future<(Completer<bool>, List<String>, List<bool>)> liveSave(
    WidgetTester t,
  ) async {
    final tr = _Transport(s);
    final result = Completer<bool>();
    final writes = <String>[];
    final liveAtReturn = <bool>[];
    var entered = false;
    await t.pumpWidget(
      _app(
        ExportCodesPage(
          entries: SealedSeedExportSource(tr, newKey: key),
          saveFileLive: (name, text, live) async {
            entered = true;
            final ok = await result.future; // the chooser
            liveAtReturn.add(live());
            if (!live()) return false; // a real saver cancels its ticket
            writes.add(name);
            return ok;
          },
          newUuid: () => '00000000-0000-4000-8000-000000000000',
        ),
      ),
    );
    await t.tap(find.text('Aegis'));
    for (var i = 0; i < 100 && !entered; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(entered, isTrue);
    return (result, writes, liveAtReturn);
  }

  testWidgets(
    'normal chooser: app goes inactive/hidden/paused and back, save commits once, "File saved." with no Hidden',
    (t) async {
      final (result, writes, live) = await liveSave(t);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      await resume(t);
      await t.pump();
      result.complete(true);
      await t.pumpAndSettle();
      expect(live, [true]);
      expect(writes, ['otpanda-aegis.json']);
      expect(find.textContaining('File saved.'), findsOneWidget);
      expect(find.textContaining('Hidden.'), findsNothing);
    },
  );

  testWidgets(
    'chooser result before resumed: saved, but the message waits for resume (nothing rendered in background)',
    (t) async {
      final (result, writes, _) = await liveSave(t);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      result.complete(true);
      await t.pump(const Duration(milliseconds: 200));
      expect(writes, ['otpanda-aegis.json']);
      expect(find.textContaining('File saved.'), findsNothing);
      await resume(t);
      await t.pumpAndSettle();
      expect(find.textContaining('File saved.'), findsOneWidget);
    },
  );

  testWidgets('page disposed while the chooser is open: no write, no message', (
    t,
  ) async {
    final (result, writes, live) = await liveSave(t);
    await t.pumpWidget(const SizedBox());
    result.complete(true);
    await t.pump(const Duration(seconds: 1));
    expect(live, [false]);
    expect(writes, isEmpty);
  });

  testWidgets('detach during the chooser ends the save: no write', (t) async {
    final (result, writes, live) = await liveSave(t);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    await t.pump();
    result.complete(true);
    await t.pump(const Duration(seconds: 1));
    expect(live, [false]);
    expect(writes, isEmpty);
  });

  testWidgets(
    'secrets opened while still inactive, then hidden before resume: wiped, never saved or shown',
    (t) async {
      final (tr, saved) = await pending(t, 'Aegis');
      // `pending` leaves the app inactive. The result opens now (secrets exist
      // only in the attempt's local list), then the app goes hidden.
      tr.finishGate!.complete();
      await t.pump(const Duration(milliseconds: 100));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await t.pump();
      await resume(t);
      await t.pumpAndSettle();
      expect(saved, isEmpty);
      expect(find.text('Aegis'), findsOneWidget);
    },
  );

  testWidgets(
    'inactive then resumed before the result (sheet closes first): saved once',
    (t) async {
      final (tr, saved) = await pending(t, 'Aegis');
      await resume(t);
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
  _Throwing(this.e, {this.gate});
  final Object e;
  final Completer<void>? gate;
  @override
  Future<ExportBegin> begin({
    required String ephemeralKey,
    List<String>? entryIds,
  }) async {
    await gate?.future;
    throw e;
  }
  @override
  Future<Map<String, Object?>> finish({
    required ExportBegin begin,
    required String ephemeralKey,
  }) async => throw e;
}
