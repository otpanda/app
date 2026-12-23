import 'dart:async';
import 'package:otpanda_client/transfer/transfer_flow.dart';
import 'package:otpanda_client/transfer/import_review.dart';
import 'package:otpanda_client/transfer/batch_import_saver.dart';

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'dart:convert';

import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/import_recovery_journal.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/transfer/verified_import_flow.dart';

import 'batch_import_saver_test.dart' show Journal;

void main() {
  setUpAll(() async {
    final icons = FontLoader('MaterialIcons');
    icons.addFont(
      Future.value(
        ByteData.sublistView(
          File(
            '${Platform.environment['FLUTTER_ROOT'] ?? '/downloads/otpanda/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
          ).readAsBytesSync(),
        ),
      ),
    );
    await icons.load();
    for (final entry in {
      'Figtree': [
        'Figtree-400.ttf',
        'Figtree-500.ttf',
        'Figtree-600.ttf',
        'Figtree-700.ttf',
      ],
      'BricolageGrotesque': [
        'BricolageGrotesque-700.ttf',
        'BricolageGrotesque-800.ttf',
      ],
    }.entries) {
      final font = FontLoader(entry.key);
      for (final file in entry.value) {
        font.addFont(
          Future.value(
            ByteData.sublistView(File('assets/fonts/$file').readAsBytesSync()),
          ),
        );
      }
      await font.load();
    }
  });

  final rec = ImportAttempt(
    ownerId: 'owner',
    deviceId: 'device',
    nonce: 'v2:${'A' * 32}',
    admissionId: 'B' * 32,
    count: 2,
  );
  testWidgets('while the import check is still running no error card shows', (
    t,
  ) async {
    final session = Completer<({int status, String body})>();
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: Scaffold(
          body: VerifiedImportFlow(
            deviceId: 'device',
            current: () async => true,
            readSession: () => session.future,
            post: (p, b) async =>
                (status: 200, body: <String, dynamic>{'status': 'fenced'}),
            journal: Journal(),
          ),
        ),
      ),
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    expect(find.byType(OtpNotice), findsNothing);
    expect(find.text('Check again'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    session.complete((status: 200, body: '{"ownerId":"owner"}'));
    await t.pumpAndSettle();
    expect(find.byType(OtpNotice), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });
  testWidgets('startup terminal shown before explicit ack allows import', (
    t,
  ) async {
    final j = Journal()..value = rec;
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: Scaffold(
          body: VerifiedImportFlow(
            deviceId: 'device',
            current: () async => true,
            readSession: () async => (status: 200, body: '{"ownerId":"owner"}'),
            post: (p, b) async =>
                (status: 200, body: <String, dynamic>{'status': 'fenced'}),
            journal: j,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('That import attempt was not saved.'), findsOneWidget);
    await t.runAsync(() async {
      final boundary = t.renderObject<RenderRepaintBoundary>(
        find.byType(RepaintBoundary).first,
      );
      final image = await boundary.toImage();
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      final output = Directory('build/test-evidence')
        ..createSync(recursive: true);
      await File('${output.path}/import-recovery-terminal-390.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
    expect(j.value, null);
    expect(find.text('Done'), findsNothing);
    expect(find.text('Import file'), findsNothing);
  });
  testWidgets('saved recovery remains acknowledgeable if refresh fails', (
    t,
  ) async {
    final j = Journal()..value = rec.terminal('saved');
    var refreshed = 0;
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: Scaffold(
          body: VerifiedImportFlow(
            deviceId: 'device',
            current: () async => true,
            readSession: () async => (status: 200, body: '{"ownerId":"owner"}'),
            post: (p, b) async =>
                (status: 200, body: <String, dynamic>{'status': 'saved'}),
            journal: j,
            onSaved: () async {
              refreshed++;
              throw StateError('refresh');
            },
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('was saved, but'), findsOneWidget);
    expect(find.text('Done'), findsNothing);
    expect(j.value, isNull);
    expect(refreshed, 1);
    expect(j.value, null);
    expect(t.takeException(), null);
  });
  testWidgets('queued Check again taps run one read and disable while pending', (t) async {
    var reads = 0;
    final retry = Completer<({int status, String body})>();
    await t.pumpWidget(MaterialApp(home: Scaffold(body: VerifiedImportFlow(
      deviceId: 'device',
      current: () async => true,
      readSession: () async {
        reads++;
        if (reads == 1) return (status: 503, body: '{}');
        return retry.future;
      },
      post: (p, b) async => (status: 503, body: null),
      journal: Journal(),
      readFile: () async => null,
    ))));
    await t.pumpAndSettle();
    final check = find.widgetWithText(FilledButton, 'Check again');
    final fire = t.widget<FilledButton>(check).onPressed!;
    fire();
    fire();
    await t.pump();
    expect(reads, 2);
    expect(t.widget<FilledButton>(check).onPressed, isNull);
    retry.complete((status: 200, body: '{"ownerId":"owner"}'));
    await t.pumpAndSettle();
    expect(find.text('Import file'), findsOneWidget);
  });

  testWidgets('retired recovery UI ignores a late terminal reread', (t) async {
    final journal = _DeferredTerminalJournal()..value = rec.terminal('saved');
    var refreshed = 0;
    await t.pumpWidget(MaterialApp(home: Scaffold(body: VerifiedImportFlow(
      deviceId: 'device',
      current: () async => true,
      readSession: () async => (status: 200, body: '{"ownerId":"owner"}'),
      post: (p, b) async => (status: 503, body: null),
      journal: journal,
      onSaved: () async { refreshed++; },
    ))));
    await t.pump();
    expect(journal.reads, 2);
    await t.pumpWidget(const SizedBox());
    journal.late.complete(journal.value);
    await t.pumpAndSettle();
    expect(journal.clears, 0);
    expect(journal.value?.outcome, 'saved');
    expect(refreshed, 0);
    expect(t.takeException(), isNull);
  });

  testWidgets('foreign recovery blocks new work without wipe', (t) async {
    final j = Journal()..value = rec;
    var posts = 0;
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: Scaffold(
          body: VerifiedImportFlow(
            deviceId: 'different',
            current: () async => true,
            readSession: () async => (status: 200, body: '{"ownerId":"owner"}'),
            post: (p, b) async {
              posts++;
              return (status: 200, body: <String, dynamic>{'status': 'fenced'});
            },
            journal: j,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(
      find.textContaining('different signed-in account or device'),
      findsOneWidget,
    );
    expect(find.text('Done'), findsNothing);
    expect(j.value, rec);
    expect(posts, 0);
  });
  testWidgets('saved then Cancel returns recovery, retires saver until ack', (
    t,
  ) async {
    final j = Journal();
    BatchImportSaver? exposed;
    var begins = 0, finishes = 0;
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: Scaffold(
          body: VerifiedImportFlow(
            deviceId: 'device',
            current: () async => true,
            readSession: () async => (status: 200, body: '{"ownerId":"owner"}'),
            post: (p, b) async {
              if (p.endsWith('batch-begin')) {
                begins++;
                return (
                  status: 201,
                  body: <String, dynamic>{
                    'protocol': 3,
                    'status': 'saved',
                    'entryIds': ['one'],
                  },
                );
              }
              finishes++;
              return (status: 503, body: null);
            },
            journal: j,
            onSaver: (s) => exposed = s,
            readFile: () async => 'otpauth://totp/Synthetic:a?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Synthetic',
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(exposed, isNotNull);
    await t.tap(find.text('Import file'));
    await t.pumpAndSettle();
    await t.tap(find.text('Import 1 account'));
    await t.pumpAndSettle();
    // A clean save returns by itself, with no "Import saved" page.
    expect(find.text('Import saved.'), findsNothing);
    expect(find.text('Review import'), findsNothing);
    expect(j.value, isNull);
    expect(exposed, isNotNull);
    expect(find.text('Import file'), findsOneWidget);
    expect(begins, 1);
    expect(finishes, 0);
    expect(j.value, null);
    expect(exposed, isNotNull);
    expect(find.text('Import file'), findsOneWidget);
  });
  testWidgets(
    'refresh failure still retires review and runs recovery callback',
    (t) async {
      var closed = 0;
      await t.pumpWidget(
        MaterialApp(
          theme: buildOtpandaTheme(Brightness.light),
          home: Scaffold(
            body: TransferFlow(
              saver: FakeFlowSaver(),
              readFile: () async => 'otpauth://totp/Synthetic:a?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Synthetic',
              onSaved: () async => throw StateError('refresh'),
              onReviewClosed: () async {
                closed++;
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Import file'));
      await t.pumpAndSettle();
      await t.tap(find.text('Import 1 account'));
      await t.pumpAndSettle();
      expect(closed, 1);
      expect(t.takeException(), null);
    },
  );
  testWidgets('a pending file picker has one owner and gates another way in', (t) async {
    final old = FakeFlowSaver(), next = FakeFlowSaver();
    final pending = Completer<String?>();
    var reads = 0, callbacks = 0;
    Widget app(ImportSaver saver, Future<String?> Function() read) => MaterialApp(
      home: Scaffold(body: TransferFlow(saver: saver, readFile: read,
        onReviewClosed: () async { callbacks++; },
      )),
    );
    await t.pumpWidget(app(old, () { reads++; return pending.future; }));
    final pick = find.widgetWithText(OutlinedButton, 'Import file');
    final scan = find.widgetWithText(FilledButton, 'Scan QR code');
    final oldPick = t.widget<OutlinedButton>(pick).onPressed!;
    final oldScan = t.widget<FilledButton>(scan).onPressed!;
    oldPick();
    oldPick();
    oldScan();
    await t.pumpAndSettle();
    expect(reads, 1);
    expect(t.widget<FilledButton>(scan).onPressed, isNull);
    await t.pumpWidget(app(next, () async => null));
    pending.complete('otpauth://totp/Example:old?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Example');
    await t.pumpAndSettle();
    expect(find.text('Review import'), findsNothing);
    expect(t.widget<FilledButton>(scan).onPressed, isNotNull);
    expect(reads, 1);
    expect(callbacks, 0);
  });

  testWidgets('replacing Transfer owner retires the exact import review route', (t) async {
    final old = FakeFlowSaver(), next = FakeFlowSaver();
    var callbacks = 0;
    Widget app(ImportSaver saver) => MaterialApp(home: Scaffold(body: TransferFlow(
      saver: saver,
      readFile: () async => 'otpauth://totp/Example:demo?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Example',
      onReviewClosed: () async { callbacks++; },
    )));
    await t.pumpWidget(app(old));
    await t.tap(find.text('Import file'));
    await t.pumpAndSettle();
    expect(find.text('Review import'), findsOneWidget);
    await t.pumpWidget(app(next));
    await t.pumpAndSettle();
    expect(find.text('Review import'), findsNothing);
    expect(find.text('Import file'), findsOneWidget);
    expect(callbacks, 0);
  });

  testWidgets('a picker failure leaves a readable notice and reopens the controls', (t) async {
    t.view.physicalSize = const Size(390, 740);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final key = GlobalKey();
    await t.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildOtpandaTheme(Brightness.light),
      builder: (_, child) => RepaintBoundary(key: key, child: child!),
      home: Scaffold(body: TransferFlow(saver: FakeFlowSaver(), readFile: () async => throw StateError('picker'))),
    ));
    await t.tap(find.text('Import file'));
    await t.pumpAndSettle();
    expect(find.text('Could not open the file. Nothing was saved.'), findsOneWidget);
    expect(t.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Import file')).onPressed, isNotNull);
    final dir = Platform.environment['SCREENSHOT_DIR'];
    if (dir != null) {
      await t.runAsync(() async {
        final boundary = key.currentContext!.findRenderObject() as RenderRepaintBoundary;
        final image = await boundary.toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        File('$dir/otp669-transfer-file-notice.png').writeAsBytesSync(data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
        image.dispose();
      });
    }
  });

  testWidgets('saved result notice names the count and dismisses in-banner', (
    t,
  ) async {
    final j = _NoticeJournal()
      ..notice = jsonEncode({
        'v': 1,
        'ownerId': 'owner',
        'outcome': 'saved',
        'count': 3,
        'resultId': 'R' * 32,
      });
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: Scaffold(
          body: VerifiedImportFlow(
            deviceId: 'device',
            current: () async => true,
            readSession: () async => (status: 200, body: '{"ownerId":"owner"}'),
            post: (p, b) async => (status: 503, body: null),
            journal: j,
            readFile: () async => null,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('3 accounts imported successfully.'), findsOneWidget);
    expect(find.textContaining('previous import'), findsNothing);
    // The dismiss X belongs inside the banner, like every other notice.
    final close = find.descendant(
      of: find.byType(OtpNotice),
      matching: find.byWidgetPredicate(
        (w) =>
            w is CustomPaint &&
            w.painter != null &&
            w.painter.runtimeType.toString() == '_NoticeClosePainter',
      ),
    );
    expect(close, findsOneWidget);
    await t.tap(close);
    await t.pumpAndSettle();
    expect(find.text('3 accounts imported successfully.'), findsNothing);
    expect(j.dismissed, isNotNull);
    expect(j.notice, isNull);
  });
  testWidgets('a not-saved result notice is an error, not a warning', (
    t,
  ) async {
    final j = _NoticeJournal()
      ..notice = jsonEncode({
        'v': 1,
        'ownerId': 'owner',
        'outcome': 'fenced',
        'count': 2,
        'resultId': 'R' * 32,
      });
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: Scaffold(
          body: VerifiedImportFlow(
            deviceId: 'device',
            current: () async => true,
            readSession: () async => (status: 200, body: '{"ownerId":"owner"}'),
            post: (p, b) async => (status: 503, body: null),
            journal: j,
            readFile: () async => null,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('That import attempt was not saved.'), findsOneWidget);
    expect(
      t.widget<OtpNotice>(find.byType(OtpNotice)).severity,
      OtpNoticeSeverity.error,
    );
  });

  for (final size in const [Size(1280, 800), Size(390, 844)]) {
    testWidgets(
      'notice card lines up with the page column and its X mirrors the left icon at ${size.width.toInt()}px',
      (t) async {
        final j = _NoticeJournal()
          ..notice = jsonEncode({
            'v': 1,
            'ownerId': 'owner',
            'outcome': 'saved',
            'count': 11,
            'resultId': 'R' * 32,
          });
        t.view.physicalSize = size;
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final shotKey = GlobalKey();
        if (Platform.environment['SCAN_SHOTS'] != null) {
          for (final f in ['Figtree', 'BricolageGrotesque']) {
            final l = FontLoader(f);
            for (final w
                in f == 'Figtree' ? [400, 500, 600, 700] : [700, 800]) {
              l.addFont(
                Future.value(
                  ByteData.sublistView(
                    File('assets/fonts/$f-$w.ttf').readAsBytesSync(),
                  ),
                ),
              );
            }
            await l.load();
          }
          final icons = FontLoader('MaterialIcons')
            ..addFont(
              Future.value(
                ByteData.sublistView(
                  File(
                    '/downloads/otpanda/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
                  ).readAsBytesSync(),
                ),
              ),
            );
          await icons.load();
        }
        await t.pumpWidget(
          RepaintBoundary(
            key: shotKey,
            child: MaterialApp(
              theme: buildOtpandaTheme(Brightness.dark),
              home: Scaffold(
                body: VerifiedImportFlow(
                  deviceId: 'device',
                  current: () async => true,
                  readSession: () async =>
                      (status: 200, body: '{"ownerId":"owner"}'),
                  post: (p, b) async => (status: 503, body: null),
                  journal: j,
                  readFile: () async => null,
                ),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        final notice = t.getRect(find.byType(OtpNotice));
        final column = t.getRect(find.byType(ListView).first);
        expect(notice.left, column.left + 16);
        expect(notice.right, column.right - 16);
        final left = t.getCenter(find.byIcon(Icons.check_circle_outline));
        final right = t.getCenter(
          find.byWidgetPredicate(
            (w) =>
                w is CustomPaint &&
                w.painter != null &&
                w.painter.runtimeType.toString() == '_NoticeClosePainter',
          ),
        );
        expect(left.dx - notice.left, closeTo(notice.right - right.dx, 0.5));
        expect(left.dy, closeTo(right.dy, 0.5));
        // The X is drawn at the font's own proportion for the close glyph
        // (smaller ink than the left icon's, by the owner's call) and kept
        // centred with symmetric insets.
        expect(
          t.widget<Icon>(find.byIcon(Icons.check_circle_outline)).size,
          22,
        );
        final dir = Platform.environment['SCAN_SHOTS'];
        if (dir != null) {
          await t.runAsync(() async {
            final b =
                shotKey.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            final img = await b.toImage();
            final data = await img.toByteData(format: ui.ImageByteFormat.png);
            File('$dir/notice-${size.width.toInt()}.png')
                .writeAsBytesSync(data!.buffer.asUint8List());
          });
        }
      },
    );
  }

  testWidgets('saved result notice uses singular for one account', (t) async {
    final j = _NoticeJournal()
      ..notice = jsonEncode({
        'v': 1,
        'ownerId': 'owner',
        'outcome': 'saved',
        'count': 1,
        'resultId': 'R' * 32,
      });
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: Scaffold(
          body: VerifiedImportFlow(
            deviceId: 'device',
            current: () async => true,
            readSession: () async => (status: 200, body: '{"ownerId":"owner"}'),
            post: (p, b) async => (status: 503, body: null),
            journal: j,
            readFile: () async => null,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('1 account imported successfully.'), findsOneWidget);
  });
  testWidgets('result notice without a valid count is ignored', (t) async {
    final j = _NoticeJournal()
      ..notice = jsonEncode({
        'v': 1,
        'ownerId': 'owner',
        'outcome': 'saved',
        'resultId': 'R' * 32,
      });
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: Scaffold(
          body: VerifiedImportFlow(
            deviceId: 'device',
            current: () async => true,
            readSession: () async => (status: 200, body: '{"ownerId":"owner"}'),
            post: (p, b) async => (status: 503, body: null),
            journal: j,
            readFile: () async => null,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('imported successfully'), findsNothing);
    expect(t.takeException(), null);
  });
}

class _DeferredTerminalJournal extends Journal {
  int reads = 0, clears = 0;
  final late = Completer<ImportAttempt?>();
  @override
  Future<ImportAttempt?> read() {
    reads++;
    return reads == 2 ? late.future : super.read();
  }

  @override
  Future<bool> clear(ImportAttempt expected) {
    clears++;
    return super.clear(expected);
  }
}

class _NoticeJournal extends Journal implements ImportResultNoticeJournal {
  String? notice;
  String? dismissed;
  @override
  Future<String?> readNotice(String ownerId) async => notice;
  @override
  Future<void> dismissNotice(String ownerId, String expected) async {
    dismissed = expected;
    notice = null;
  }
}

class FakeFlowSaver implements ImportSaver {
  @override
  bool get atomic => true;
  @override
  Future<ImportSaveOutcome> save(dynamic accounts) async =>
      ImportSaveOutcome.saved;
}
