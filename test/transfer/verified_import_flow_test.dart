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
    icons.addFont(Future.value(ByteData.sublistView(File(
      '${Platform.environment['FLUTTER_ROOT'] ?? '/downloads/otpanda/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    ).readAsBytesSync())));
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
    expect(find.text('Import from file'), findsNothing);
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
    await t.tap(find.text('Import from file'));
    await t.pumpAndSettle();
    await t.tap(find.text('Import 1 account'));
    await t.pumpAndSettle();
    // A clean save returns by itself, with no "Import saved" page.
    expect(find.text('Import saved.'), findsNothing);
    expect(find.text('Review import'), findsNothing);
    expect(j.value, isNull);
    expect(exposed, isNotNull);
    expect(find.text('Import from file'), findsOneWidget);
    expect(begins, 1);
    expect(finishes, 0);
    expect(j.value, null);
    expect(exposed, isNotNull);
    expect(find.text('Import from file'), findsOneWidget);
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
      await t.tap(find.text('Import from file'));
      await t.pumpAndSettle();
      await t.tap(find.text('Import 1 account'));
      await t.pumpAndSettle();
      expect(closed, 1);
      expect(t.takeException(), null);
    },
  );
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
      matching: find.byIcon(Icons.close),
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
