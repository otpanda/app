import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/profile_cache.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;

import 'browser_account_test.dart' show Bridge;
import 'transfer/batch_import_saver_test.dart' show Journal;

import 'package:otpanda_client/import_recovery_journal.dart';

class Host extends Bridge implements BrowserImportBridge, ProfileCacheBridge {
  Host(this.journal) {
    status = 'restored';
  }
  final Journal journal;
  int begin = 0, finish = 0, proof = 0, exportBegins = 0, exportFinishes = 0;
  String? identityFailure;
  final exportOrder = <String>[];
  @override
  bool get importAvailable => status == 'restored';
  @override
  int get importEpoch => 1;
  @override
  Future<String?> importFile() async =>
      'otpauth://totp/Example:a?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Example';
  @override
  Future<String> importProve(String s, int e) async {
    proof++;
    return '{"id":"c","rawId":"c","type":"public-key","response":{"clientDataJSON":"a","authenticatorData":"a","signature":"a","userHandle":null}}';
  }

  @override
  Future<SessionResponse> importPost(String path, String raw, int epoch) async {
    if (path.endsWith('batch-begin')) {
      begin++;
      return SessionResponse(
        200,
        jsonEncode({
          'protocol': 2,
          'admissionId': 'B' * 32,
          'token': 'otpda_${'A' * 55}',
          'expiresAt': DateTime.now().millisecondsSinceEpoch + 60000,
          'options': {
            'challenge': 'A' * 43,
            'rpId': 'otpanda.github.io',
            'timeout': 60000,
            'userVerification': 'required',
            'allowCredentials': [],
          },
        }),
      );
    }
    if (path.endsWith('batch-finish')) {
      finish++;
      entries = [
        {
          'entry_id': 'saved',
          'label': 'Example',
          'service_id': 'custom-totp',
          'account_name': 'a',
          'capabilities': {'manage': true},
        },
      ];
      codes = [
        {
          'entryId': 'saved',
          'code': '123456',
          'receivedAt': DateTime.now().millisecondsSinceEpoch - 1000,
          'expiresAt': DateTime.now().millisecondsSinceEpoch + 25000,
        },
      ];
      return const SessionResponse(
        201,
        '{"status":"saved","entryIds":["saved"]}',
      );
    }
    return const SessionResponse(
      200,
      '{"status":"saved","entryIds":["saved"]}',
    );
  }

  @override
  Future<SessionResponse> read(String p) async {
    if (!p.contains('cache-v1')) return super.read(p);
    final bad = exportBegins > 0 ? identityFailure : null;
    if (exportBegins > 0) exportOrder.add('identity');
    if (bad == 'missing') return const SessionResponse(200, '{}');
    return SessionResponse(
      200,
      jsonEncode({
        'ownerId': bad == 'owner' ? 'different' : 'synthetic',
        'sessionId': bad == 'session'
            ? 'b' * 64
            : bad == 'malformed'
            ? 'X' * 64
            : 'a' * 64,
        'expiresAt':
            DateTime.now().millisecondsSinceEpoch +
            (bad == 'expired' ? -1 : 60000),
      }),
    );
  }

  @override
  Future<String?> importJournal(
    String action,
    String expected,
    String record,
  ) async => switch (action) {
    'notice' => null,
    'dismissNotice' => null,
    'read' => (await journal.read())?.encode(),
    'claim' => (await journal.claim(ImportAttempt.decode(record)!)).toString(),
    'replace' => (await journal.replace(
      ImportAttempt.decode(expected)!,
      ImportAttempt.decode(record)!,
    )).toString(),
    'clear' => (await journal.clear(
      ImportAttempt.decode(expected)!,
    )).toString(),
    _ => throw StateError('action'),
  };
  @override
  Future<SessionResponse> exportPost(String p, String b, int e) async {
    if (p.endsWith('export-list')) {
      return SessionResponse(
        200,
        jsonEncode({
          'entries': [
            for (final e in entries)
              {
                'entryId': e['entry_id'],
                'label': e['label'],
                'account': e['account_name'],
              },
          ],
          'nextCursor': null,
        }),
      );
    }
    if (p.endsWith('export-finish')) {
      exportFinishes++;
      return const SessionResponse(503, '{}');
    }
    exportBegins++;
    exportOrder.add('begin');
    if (identityFailure == 'retired') status = 'idle';
    return SessionResponse(
      200,
      jsonEncode({
        'ownerId': 'synthetic',
        'deviceId': 'device',
        'generation': 0,
        'entries': [
          {
            'entryId': 'saved',
            'version': '1' * 64,
            'label': 'Example',
            'account': 'a',
            'issuer': null,
            'catalogId': null,
          },
        ],
        'unavailable': [],
        'token': 'otpda_${'A' * 55}',
        'expiresAt': DateTime.now().millisecondsSinceEpoch + 60000,
        'options': {
          'rpId': 'otpanda.github.io',
          'challenge': 'A' * 43,
          'timeout': 60000,
          'userVerification': 'required',
          'allowCredentials': [],
        },
      }),
    );
  }

  @override
  Future<bool> exportDownload(String n, String t, int e) async => false;
  @override
  bool get profileRevoked => false;
  @override
  void onProfileRevoked(void Function() f) {}
  @override
  String profileRead(String o, String s) => '';
  @override
  void profileWrite(String o, String s, String e, String? p) {}
  @override
  void profileClear() {}
}

void main() {
  if (!const bool.fromEnvironment('TOTP_IMPORT_ENABLED') ||
      !const bool.fromEnvironment('TOTP_EXPORT_ENABLED')) {
    test(
      'mounted transfer scenarios require explicit release feature flags',
      () {
        expect(
          const bool.fromEnvironment('TOTP_IMPORT_ENABLED') &&
              const bool.fromEnvironment('TOTP_EXPORT_ENABLED'),
          false,
        );
      },
    );
    return;
  }

  testWidgets(
    'actual browser root file review save refresh and restart no second submission',
    (t) async {
      final journal = Journal(), host = Host(Journal());
      final h = Host(journal);
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Future<void> mount(Host b, String route) async {
        await t.pumpWidget(
          MaterialApp(
            theme: otpandaTheme(),
            home: BrowserAccountPage(
              bridge: b,
              workspaceEnabled: true,
              navigation: route,
            ),
          ),
        );
        await t.pumpAndSettle();
      }

      await mount(h, 'settings/transfer-codes');
      expect(find.text('Import from file'), findsOneWidget);
      await t.tap(find.text('Import from file'));
      await t.pumpAndSettle();
      expect(find.text('Import 1 account'), findsOneWidget);
      await t.tap(find.text('Import 1 account'));
      await t.pumpAndSettle();
      expect(find.text('Import saved.'), findsOneWidget);
      expect(h.begin, 1);
      expect(h.finish, 1);
      expect(journal.value, isNull);
      expect(find.text('Got it'), findsNothing);
      final view = t.binding.renderViews.first;
      await t.runAsync(() async {
        final image = await (view.debugLayer! as OffsetLayer).toImage(
          Offset.zero & view.size,
        );
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        final folder = Directory.systemTemp.createTempSync(
          'import-root-pixels-',
        );
        addTearDown(() => folder.deleteSync(recursive: true));
        await File('${folder.path}/saved.png')
            .writeAsBytes(data!.buffer.asUint8List());
        image.dispose();
      });
      await t.tap(find.text('Done'));
      await t.pumpAndSettle();
      await t.pumpWidget(const SizedBox());
      await t.pumpAndSettle();
      host.entries = h.entries;
      host.codes = h.codes;
      await mount(host, 'codes');
      expect(find.text('Example'), findsWidgets);
      expect(find.textContaining('123'), findsWidgets);
      expect(h.finish, 1);
      expect(host.finish, 0);
      expect(journal.value, isNull);
    },
  );
  for (final bad in [
    'owner',
    'session',
    'malformed',
    'expired',
    'missing',
    'retired',
  ]) {
    testWidgets(
      'mounted export rereads fresh identity and refuses $bad before prompt',
      (t) async {
        t.view.physicalSize = const Size(390, 1000);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final h = Host(Journal())..identityFailure = bad;
        h.entries = [
          {
            'entry_id': 'saved',
            'label': 'Example',
            'service_id': 'custom-totp',
            'account_name': 'a',
            'capabilities': {'manage': true},
          },
        ];
        await t.pumpWidget(
          MaterialApp(
            theme: otpandaTheme(),
            home: BrowserAccountPage(
              bridge: h,
              workspaceEnabled: true,
              navigation: 'settings/transfer-codes',
            ),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.text('Export with passkey'));
        await t.pumpAndSettle();
        await t.tap(find.text('Continue with 1'));
        await t.pumpAndSettle();
        await t.tap(find.text('Confirm with passkey'));
        await t.pumpAndSettle();
        expect(h.exportBegins, 1);
        expect(h.proof, 0);
        expect(h.exportFinishes, 0);
        expect(h.exportOrder.first, 'begin');
        if (bad != 'retired') expect(h.exportOrder, ['begin', 'identity']);
        await t.pumpWidget(const SizedBox());
        await t.pumpAndSettle();
      },
    );
  }
}
