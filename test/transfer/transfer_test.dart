import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/otpauth_uri.dart';
import 'package:otpanda_client/offline_totp/import_outcome.dart';
import 'package:otpanda_client/transfer/import_review.dart';
import 'package:otpanda_client/transfer/qr_import_detector.dart';
import 'package:otpanda_client/transfer/transfer_pages.dart';
import 'package:otpanda_client/transfer/universal_scanner.dart';

OtpAccount acct(
  String name, {
  String? issuer = 'Example',
  int fill = 1,
  int period = 30,
  int digits = 6,
  int len = 20,
}) => OtpAccount(
  issuer: issuer,
  accountName: name,
  secret: Uint8List.fromList(List.filled(len, fill)),
  period: period,
  digits: digits,
);

class FakeSaver implements ImportSaver {
  FakeSaver({this.atomic = true, this.outcome = ImportSaveOutcome.saved});
  @override
  final bool atomic;
  ImportSaveOutcome outcome;
  final saved = <List<OtpAccount>>[];
  @override
  Future<ImportSaveOutcome> save(List<OtpAccount> a) async {
    saved.add(a);
    return outcome;
  }
}

Widget app(Widget child) =>
    MaterialApp(theme: buildOtpandaTheme(Brightness.light), home: child);

void main() {
  testWidgets(
    'throwing acknowledgement keeps review open with retained-record feedback',
    (t) async {
      final saver = ThrowingAckSaver();
      await t.pumpWidget(
        app(
          ImportReviewPage(
            model: ImportReviewModel([acct('one')]),
            saver: saver,
          ),
        ),
      );
      await t.tap(find.text('Import 1 account'));
      await t.pumpAndSettle();

      expect(find.textContaining('Import saved.'), findsOneWidget);
      expect(find.byType(ImportReviewPage), findsOneWidget);
      expect(t.takeException(), null);
      expect(saver.acks, 1);
    },
  );

  test('detector routes by scheme only', () {
    expect(
      detectImportQr('otpauth://totp/a?secret=AAAA'),
      ImportQrKind.otpauthSingle,
    );
    expect(detectImportQr(' OTPAUTH://hotp/a '), ImportQrKind.otpauthSingle);
    expect(
      detectImportQr('otpauth-migration://offline?data=x'),
      ImportQrKind.googleMigration,
    );
    expect(detectImportQr('https://example.com'), ImportQrKind.unknown);
    expect(detectImportQr(''), ImportQrKind.unknown);
  });

  test('review model skips duplicates by default, toggles, never stringifies secrets', () {
    final m = ImportReviewModel(
      [acct('one'), acct('two'), acct('two', fill: 2)],
      existing: {('Example', 'one')},
    );
    expect(m.include, [false, true, false]);
    expect(m.duplicateCount, 2);
    expect(m.selected().map((a) => a.accountName), ['two']);
    m.toggle(0);
    expect(m.selectedCount, 2);
    expect(m.toString(), 'ImportReviewModel(redacted)');
  });

  testWidgets('scanner: single setup QR returns ScannedSingle', (t) async {
    void Function(String)? feed;
    ScanOutcome? got;
    await t.pumpWidget(
      app(
        Builder(
          builder: (c) => TextButton(
            onPressed: () async =>
                got = await Navigator.of(c).push<ScanOutcome>(
                  MaterialPageRoute(
                    builder: (_) => UniversalScannerPage(
                      camera: (on, err) {
                        feed = on;
                        return const SizedBox();
                      },
                    ),
                  ),
                ),
            child: const Text('go'),
          ),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    feed!('https://nope.example');
    await t.pump();
    expect(
      find.textContaining('not an authenticator setup or export'),
      findsOneWidget,
    );
    feed!(encodeOtpauthUri(acct('me')));
    await t.pumpAndSettle();
    expect(got, isA<ScannedSingle>());
  });

  testWidgets('scanner: back out returns null, nothing handed over', (t) async {
    ScanOutcome? got = ScannedMigration(const ImportOutcome([], []));
    await t.pumpWidget(
      app(
        Builder(
          builder: (c) => TextButton(
            onPressed: () async => got = await Navigator.of(c)
                .push<ScanOutcome>(
                  MaterialPageRoute(
                    builder: (_) => UniversalScannerPage(
                      camera: (on, err) => const SizedBox(),
                    ),
                  ),
                ),
            child: const Text('go'),
          ),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    await t.pageBack();
    await t.pumpAndSettle();
    expect(got, isNull);
  });

  testWidgets('review: confirm saves only selected; cancel saves nothing', (
    t,
  ) async {
    final saver = FakeSaver();
    final m = ImportReviewModel(
      [acct('one'), acct('two')],
      existing: {('Example', 'one')},
    );
    bool? result;
    await t.pumpWidget(
      app(
        Builder(
          builder: (c) => TextButton(
            onPressed: () async => result = await Navigator.of(c).push<bool>(
              MaterialPageRoute(
                builder: (_) => ImportReviewPage(model: m, saver: saver),
              ),
            ),
            child: const Text('go'),
          ),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    expect(find.text('Import 1 account'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(result, false);
    expect(saver.saved, isEmpty);
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    await t.tap(find.text('Import 1 account'));
    await t.pumpAndSettle();
    // A clean success goes straight back with a short note, no extra page.
    expect(result, true);
    expect(find.byType(ImportReviewPage), findsNothing);
    expect(saver.saved.single.map((a) => a.accountName), ['two']);
  });

  testWidgets('review: a clean save shows a short snackbar on the page behind', (
    t,
  ) async {
    final saver = FakeSaver();
    final m = ImportReviewModel([acct('one'), acct('two')], existing: const {});
    await t.pumpWidget(
      app(
        Scaffold(
          body: Builder(
            builder: (c) => TextButton(
              onPressed: () => Navigator.of(c).push<bool>(
                MaterialPageRoute(
                  builder: (_) => ImportReviewPage(model: m, saver: saver),
                ),
              ),
              child: const Text('go'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    await t.tap(find.text('Import 2 accounts'));
    await t.pumpAndSettle();
    expect(find.byType(ImportReviewPage), findsNothing);
    expect(find.text('Imported 2 accounts.'), findsOneWidget);
  });

  testWidgets('review: a possible duplicate is visibly flagged and starts unchecked, no parameter detail line', (
    t,
  ) async {
    final saver = FakeSaver();
    final m = ImportReviewModel(
      [acct('one'), acct('two')],
      existing: {('Example', 'one')},
    );
    await t.pumpWidget(
      app(Scaffold(body: ImportReviewPage(model: m, saver: saver))),
    );
    await t.pumpAndSettle();
    expect(find.text('Possible duplicate'), findsOneWidget);
    expect(find.textContaining('every 30 s'), findsNothing);
    expect(find.textContaining('assumed'), findsNothing);
    final tiles = t
        .widgetList<CheckboxListTile>(find.byType(CheckboxListTile))
        .toList();
    expect(tiles.map((v) => v.value), [false, true]);
  });

  testWidgets('review: a clean save goes back by itself; before a save the arrow saves nothing', (
    t,
  ) async {
    final saver = FakeSaver();
    final m = ImportReviewModel([acct('one')], existing: const {});
    bool? result;
    await t.pumpWidget(
      app(
        Builder(
          builder: (c) => TextButton(
            onPressed: () async => result = await Navigator.of(c).push<bool>(
              MaterialPageRoute(
                builder: (_) => ImportReviewPage(model: m, saver: saver),
              ),
            ),
            child: const Text('go'),
          ),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.arrow_back), findsOneWidget);
    await t.tap(find.text('Import 1 account'));
    await t.pumpAndSettle();
    expect(result, true, reason: 'the list refreshes after a save');
    expect(find.byType(ImportReviewPage), findsNothing);
    expect(find.text('Import saved.'), findsNothing);
    // Before a save, the arrow just goes back and saves nothing.
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    await t.pageBack();
    await t.pumpAndSettle();
    expect(result, isNot(true));
    expect(saver.saved.length, 1);
  });

  testWidgets(
    'review: several accounts with a non-atomic saver cannot be saved',
    (t) async {
      final saver = FakeSaver(atomic: false);
      await t.pumpWidget(
        app(
          ImportReviewPage(
            model: ImportReviewModel([acct('one'), acct('two')]),
            saver: saver,
          ),
        ),
      );
      expect(find.textContaining('not available yet'), findsOneWidget);
      final b = t.widget<FilledButton>(find.byType(FilledButton));
      expect(b.onPressed, isNull);
      expect(saver.saved, isEmpty);
    },
  );

  for (final (o, text) in [
    (ImportSaveOutcome.notSaved, 'Nothing was saved'),
    (ImportSaveOutcome.unknown, 'could not confirm'),
    (ImportSaveOutcome.cancelled, 'Cancelled'),
  ]) {
    testWidgets('review: $o is explained and stays on the page', (t) async {
      await t.pumpWidget(
        app(
          ImportReviewPage(
            model: ImportReviewModel([acct('one')]),
            saver: FakeSaver(outcome: o),
          ),
        ),
      );
      await t.tap(find.text('Import 1 account'));
      await t.pumpAndSettle();
      expect(find.textContaining(text), findsOneWidget);
      expect(find.byType(ImportReviewPage), findsOneWidget);
    });
  }

  testWidgets(
    'uncertain import can check the exact attempt but cannot send twice',
    (t) async {
      final saver = _DeferredRecoverySaver();
      final model = ImportReviewModel(
        [acct('one'), acct('two')],
        existing: {('Example', 'one')},
      );
      await t.pumpWidget(app(ImportReviewPage(model: model, saver: saver)));
      final button = find.widgetWithText(FilledButton, 'Import 1 account');
      final submit = t.widget<FilledButton>(button).onPressed!;
      final oldChoice = t
          .widgetList<CheckboxListTile>(find.byType(CheckboxListTile))
          .first
          .onChanged!;
      submit();
      submit();
      oldChoice(true);
      await t.pump();
      expect(saver.saved.single.map((a) => a.accountName), ['two']);
      saver.response.complete(ImportSaveOutcome.unknown);
      await t.pumpAndSettle();
      expect(find.textContaining('could not confirm'), findsOneWidget);
      expect(
        t
            .widgetList<CheckboxListTile>(find.byType(CheckboxListTile))
            .every((w) => w.onChanged == null),
        isTrue,
      );
      final check = t
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Check recovery'),
          )
          .onPressed!;
      check();
      check();
      await t.pumpAndSettle();
      expect(saver.checks, 1);
      expect(saver.saved, hasLength(1));
      expect(find.textContaining('Nothing was saved'), findsOneWidget);
    },
  );

  testWidgets('uncertain import without recovery never resubmits', (t) async {
    final saver = FakeSaver(outcome: ImportSaveOutcome.unknown);
    await t.pumpWidget(
      app(
        ImportReviewPage(model: ImportReviewModel([acct('one')]), saver: saver),
      ),
    );
    final submit = t
        .widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Import 1 account'),
        )
        .onPressed!;
    submit();
    await t.pumpAndSettle();
    submit();
    await t.pumpAndSettle();
    expect(saver.saved, hasLength(1));
    expect(
      t
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Recovery unavailable'),
          )
          .onPressed,
      isNull,
    );
  });

  testWidgets(
    'a former review cannot change a replacement while its save completes',
    (t) async {
      final prior = _DeferredRecoverySaver(), next = FakeSaver();
      await t.pumpWidget(
        app(
          ImportReviewPage(
            model: ImportReviewModel([acct('old')]),
            saver: prior,
          ),
        ),
      );
      await t.tap(find.text('Import 1 account'));
      await t.pump();
      await t.pumpWidget(
        app(
          ImportReviewPage(
            model: ImportReviewModel([acct('new')]),
            saver: next,
          ),
        ),
      );
      await t.pump();
      prior.response.complete(ImportSaveOutcome.saved);
      await t.pumpAndSettle();
      expect(find.textContaining('new'), findsOneWidget);
      expect(find.text('Import 1 account'), findsOneWidget);
      expect(next.saved, isEmpty);
      expect(prior.acknowledgements, 0);
    },
  );

  testWidgets(
    'review screenshot shows a skipped duplicate and the safe selected count',
    (t) async {
      final dir = Platform.environment['SCREENSHOT_DIR'];
      t.view.physicalSize = const Size(390, 740);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      if (dir != null) {
        await t.runAsync(() async {
          for (final (family, weights) in [
            ('Figtree', ['400', '500', '600', '700']),
            ('BricolageGrotesque', ['700', '800']),
          ]) {
            final font = FontLoader(family);
            for (final weight in weights) {
              font.addFont(
                Future.value(
                  ByteData.sublistView(
                    File('assets/fonts/$family-$weight.ttf').readAsBytesSync(),
                  ),
                ),
              );
            }
            await font.load();
          }
          final root = Platform.environment['FLUTTER_ROOT'];
          final path = File(
            '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
          );
          if (path.existsSync()) {
            await (FontLoader('MaterialIcons')..addFont(
                  Future.value(ByteData.sublistView(path.readAsBytesSync())),
                ))
                .load();
          }
        });
      }
      final capture = GlobalKey();
      await t.pumpWidget(
        app(
          RepaintBoundary(
            key: capture,
            child: ImportReviewPage(
              model: ImportReviewModel(
                [
                  acct('demo@example.test'),
                  acct('test@example.test', period: 60),
                ],
                existing: {('Example', 'demo@example.test')},
              ),
              saver: FakeSaver(),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Possible duplicate'), findsOneWidget);
      expect(find.text('Import 1 account'), findsOneWidget);
      if (dir != null) {
        await t.runAsync(() async {
          final render =
              capture.currentContext!.findRenderObject()
                  as RenderRepaintBoundary;
          final image = await render.toImage();
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          File('$dir/otp669-transfer-review.png').writeAsBytesSync(
            bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
          );
          image.dispose();
        });
      }
    },
  );

  testWidgets('review lists skipped entries and assumed parameters', (t) async {
    final o = ImportOutcome(
      [acct('one').withParameters()],
      [
        const SkippedEntry(
          2,
          OtpFormatError.unsupportedType,
          issuer: 'Bank',
          accountName: 'me',
        ),
      ],
    );
    final m = ImportReviewModel.fromOutcome(o);
    await t.pumpWidget(app(ImportReviewPage(model: m, saver: FakeSaver())));
    expect(find.textContaining('1 entry cannot be imported'), findsOneWidget);
    expect(find.textContaining('Bank (me): counter-based'), findsOneWidget);
  });
}

class _DeferredRecoverySaver extends FakeSaver
    implements RecoverableImportSaver, ImportAcknowledgementSource {
  final response = Completer<ImportSaveOutcome>();
  int checks = 0, acknowledgements = 0;

  @override
  Future<ImportSaveOutcome> save(List<OtpAccount> accounts) {
    saved.add(accounts);
    return response.future;
  }

  @override
  Future<ImportSaveOutcome> reconcile() async {
    checks++;
    return ImportSaveOutcome.notSaved;
  }

  @override
  Future<bool> acknowledgeShown() async {
    acknowledgements++;
    return true;
  }

  @override
  Future<bool> Function() captureShownAcknowledgement() => acknowledgeShown;
}

class ThrowingAckSaver extends FakeSaver
    implements RecoverableImportSaver, ImportAcknowledgementSource {
  int acks = 0;
  @override
  Future<ImportSaveOutcome> reconcile() async => ImportSaveOutcome.saved;
  @override
  Future<bool> acknowledgeShown() async {
    acks++;
    throw PlatformException(code: 'storage_unavailable');
  }

  @override
  Future<bool> Function() captureShownAcknowledgement() => acknowledgeShown;
}
