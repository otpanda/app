import 'package:otpanda_client/transfer/qr_import_detector.dart';
import 'package:otpanda_client/transfer/universal_scanner.dart';
import 'package:otpanda_client/transfer/import_review.dart';
import 'package:otpanda_client/offline_totp/google_migration.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';

import 'dart:typed_data';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/totp_enrollment.dart';

class Bridge implements BrowserSessionBridge, TotpManagementBridge {
  int adds = 0, reads = 0;
  bool fail = false;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
  @override
  Future<String> addTotp(
    String label,
    String account,
    String secret, {
    String? catalogId,
  }) async {
    adds++;
    if (fail) throw const ClientFailure();
    return 'entry';
  }

  @override
  Future<SessionResponse> read(String path) async => SessionResponse(
    200,
    jsonEncode({
      'ownerId': 'owner',
      'expiresAt': DateTime.now().millisecondsSinceEpoch + 60000,
    }),
  );
  @override
  Future<SessionResponse> totpCode(String entryId) async {
    reads++;
    final now = DateTime.now().millisecondsSinceEpoch,
        start = now ~/ 30000 * 30;
    return SessionResponse(
      200,
      jsonEncode({
        'entryId': entryId,
        'code': '123456',
        'period': 30,
        'validFrom': start,
        'validUntil': start + 30,
        'serverNow': now,
      }),
    );
  }
}

class BatchSaver implements ImportSaver {
  int calls = 0;
  @override
  bool get atomic => true;
  @override
  Future<ImportSaveOutcome> save(List<OtpAccount> a) async {
    calls++;
    return ImportSaveOutcome.saved;
  }
}

void main() {
  qrTests();
  testWidgets(
    'existing add scanner auto-dispatches Google export to whole batch review',
    (t) async {
      final bridge = Bridge(), saver = BatchSaver();
      void Function(String)? scan;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () => addTotpDialog(
                c,
                bridge,
                importSaver: saver,
                camera: (onText, onError) {
                  scan = onText;
                  return const SizedBox();
                },
              ),
              child: const Text('Add'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      final a = OtpAccount(
        issuer: null,
        accountName: 'synthetic',
        secret: Uint8List.fromList(List.filled(20, 42)),
      );
      scan!(encodeMigrationUris([a], batchId: 77).single);
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      expect(saver.calls, 0);
      expect(bridge.adds, 0);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(saver.calls, 0);
      expect(bridge.adds, 0);
    },
  );

  testWidgets(
    'open dialog: saver missing at first scan shows a transient message, the next frame proceeds once the saver arrives',
    (t) async {
      final bridge = Bridge(), saver = BatchSaver();
      ImportSaver? current;
      void Function(String)? scan;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () => addTotpDialog(
                c,
                bridge,
                importSaverNow: () => current,
                camera: (onText, onError) {
                  scan = onText;
                  return const SizedBox();
                },
              ),
              child: const Text('Add'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      final a = OtpAccount(
        issuer: null,
        accountName: 'synthetic',
        secret: Uint8List.fromList(List.filled(20, 42)),
      );
      final uri = encodeMigrationUris([a], batchId: 77).single;
      scan!(uri);
      await t.pumpAndSettle();
      expect(find.textContaining('not ready yet'), findsOneWidget);
      expect(find.text('Review import'), findsNothing);
      current = saver;
      scan!(uri);
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      expect(saver.calls, 0);
    },
  );

  Future<void Function(String)> openDialog(
    WidgetTester t,
    Bridge bridge, {
    ImportSaver? captured,
    ImportSaver? Function()? now,
    bool Function()? alive,
  }) async {
    void Function(String)? scan;
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () => addTotpDialog(
              c,
              bridge,
              importSaver: captured,
              importSaverNow: now,
              identityAlive: alive,
              camera: (onText, onError) {
                scan = onText;
                return const SizedBox();
              },
            ),
            child: const Text('Add'),
          ),
        ),
      ),
    );
    await t.tap(find.text('Add'));
    await t.pumpAndSettle();
    return scan!;
  }

  String uri() => encodeMigrationUris([
    OtpAccount(
      issuer: null,
      accountName: 'synthetic',
      secret: Uint8List.fromList(List.filled(20, 42)),
    ),
  ], batchId: 77).single;

  testWidgets(
    'live lookup returning null never falls back to a captured saver',
    (t) async {
      final bridge = Bridge(), old = BatchSaver();
      final scan = await openDialog(t, bridge, captured: old, now: () => null);
      scan(uri());
      await t.pumpAndSettle();
      expect(find.textContaining('not ready yet'), findsOneWidget);
      expect(find.text('Review import'), findsNothing);
      expect(old.calls, 0);
    },
  );

  testWidgets(
    'sign-out while open (saver seen, then null) closes the dialog and saves nothing',
    (t) async {
      final bridge = Bridge(), a = BatchSaver();
      ImportSaver? live = a;
      final scan = await openDialog(t, bridge, now: () => live);
      scan(uri());
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      live = null;
      expect(find.byType(AlertDialog), findsOneWidget);
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(a.calls, 0);
      expect(bridge.adds, 0);
    },
  );

  testWidgets(
    'identity switch A to B while open closes the dialog by itself, B is never used, nothing saved',
    (t) async {
      final bridge = Bridge(), a = BatchSaver(), b = BatchSaver();
      ImportSaver? live = a;
      final scan = await openDialog(t, bridge, now: () => live);
      scan(
        'otpauth-migration://offline?data=x',
      ); // malformed: collected nothing, pins A
      await t.pump();
      expect(find.byType(AlertDialog), findsOneWidget);
      live = b;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(a.calls + b.calls, 0);
      expect(bridge.adds, 0);
    },
  );

  testWidgets(
    'identity switch between two scans: no review opens with the new owner',
    (t) async {
      final bridge = Bridge(), a = BatchSaver(), b = BatchSaver();
      ImportSaver? live = a;
      final scan = await openDialog(t, bridge, now: () => live);
      scan(uri());
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      live = b;
      scan(uri());
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsNothing);
      expect(a.calls + b.calls, 0);
    },
  );

  testWidgets(
    'a throwing detector shows a visible safe message in the Add dialog',
    (t) async {
      final bridge = Bridge();
      importQrDetectors.insert(
        0,
        (s) => s == 'boom' ? throw StateError('x') : null,
      );
      addTearDown(() => importQrDetectors.removeAt(0));
      final scan = await openDialog(t, bridge, captured: BatchSaver());
      scan('boom');
      await t.pumpAndSettle();
      expect(
        find.text('That QR code could not be processed. Try again.'),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('a scanned but unreadable Google export says it was scanned', (
    t,
  ) async {
    late void Function(String) feed;
    await t.pumpWidget(
      MaterialApp(
        home: UniversalScannerPage(
          camera: (onText, onError) {
            feed = onText;
            return const SizedBox();
          },
        ),
      ),
    );
    feed('otpauth-migration://offline?data=AAAA');
    await t.pumpAndSettle();
    expect(find.textContaining('The QR code was scanned'), findsOneWidget);
  });

  testWidgets(
    'a sign-in code and an unknown QR are named in the Import scanner',
    (t) async {
      late void Function(String) feed;
      await t.pumpWidget(
        MaterialApp(
          home: UniversalScannerPage(
            camera: (onText, onError) {
              feed = onText;
              return const SizedBox();
            },
          ),
        ),
      );
      feed('["otpanda-phone-signin",1,"abcdefghijkl","otpda_${'A' * 55}"]');
      await t.pumpAndSettle();
      expect(find.textContaining('This is a sign-in code'), findsOneWidget);
      expect(find.textContaining('Sign in another device'), findsOneWidget);
      feed('hello');
      await t.pumpAndSettle();
      expect(
        find.text('That QR code is not an authenticator setup or export code.'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'a throwing detector shows a visible safe message in the Import scanner',
    (t) async {
      importQrDetectors.insert(
        0,
        (s) => s == 'boom' ? throw StateError('x') : null,
      );
      addTearDown(() => importQrDetectors.removeAt(0));
      late void Function(String) feed;
      await t.pumpWidget(
        MaterialApp(
          home: UniversalScannerPage(
            camera: (onText, onError) {
              feed = onText;
              return const SizedBox();
            },
          ),
        ),
      );
      feed('boom');
      await t.pumpAndSettle();
      expect(
        find.text('That QR code could not be processed. Try again.'),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ACTIVE review: saver becomes null (sign-out) closes the visible review and the dialog, nothing saved',
    (t) async {
      final bridge = Bridge(), a = BatchSaver();
      ImportSaver? live = a;
      final scan = await openDialog(t, bridge, now: () => live);
      scan(uri());
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      live = null;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      expect(a.calls, 0);
      expect(bridge.adds, 0);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ACTIVE review: owner switch A to B closes review and dialog, neither saver is called',
    (t) async {
      final bridge = Bridge(), a = BatchSaver(), b = BatchSaver();
      ImportSaver? live = a;
      final scan = await openDialog(t, bridge, now: () => live);
      scan(uri());
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      live = b;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      expect(a.calls + b.calls, 0);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ENTRY form: identity gone clears the entered key and closes the dialog, nothing added',
    (t) async {
      final bridge = Bridge();
      var alive = true;
      final scan = await openDialog(
        t,
        bridge,
        now: () => null,
        alive: () => alive,
      );
      scan(
        'otpauth://totp/Example:a?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Example',
      );
      await t.pumpAndSettle();
      expect(find.byType(TextField), findsWidgets);
      expect(find.byType(AlertDialog), findsOneWidget);
      alive = false;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(bridge.adds, 0);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'scanner saves batch and returns refresh signal without single enrollment',
    (t) async {
      final bridge = Bridge(), saver = BatchSaver();
      void Function(String)? scan;
      String? result;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () async {
                result = await addTotpDialog(
                  c,
                  bridge,
                  importSaver: saver,
                  camera: (onText, onError) {
                    scan = onText;
                    return const SizedBox();
                  },
                );
              },
              child: const Text('Add'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      scan!(
        encodeMigrationUris([
          OtpAccount(
            issuer: null,
            accountName: 'synthetic',
            secret: Uint8List.fromList(List.filled(20, 42)),
          ),
        ], batchId: 78).single,
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Import 1 account'));
      await t.pumpAndSettle();
      await t.tap(find.text('Done'));
      await t.pumpAndSettle();
      expect(saver.calls, 1);
      expect(bridge.adds, 0);
      expect(result, '');
    },
  );

  testWidgets(
    'scanner marks owned issuer/account matches as possible duplicates',
    (t) async {
      final bridge = Bridge(), saver = BatchSaver();
      void Function(String)? scan;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () => addTotpDialog(
                c,
                bridge,
                importSaver: saver,
                existingImports: {(null, 'synthetic')},
                camera: (onText, onError) {
                  scan = onText;
                  return const SizedBox();
                },
              ),
              child: const Text('Add'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      scan!(
        encodeMigrationUris([
          OtpAccount(
            issuer: null,
            accountName: 'synthetic',
            secret: Uint8List.fromList(List.filled(20, 42)),
          ),
        ], batchId: 79).single,
      );
      await t.pumpAndSettle();
      expect(find.textContaining('possible duplicate'), findsWidgets);
      expect(find.text('Import 0 accounts'), findsOneWidget);
      expect(saver.calls, 0);
    },
  );
  testWidgets(
    'missing passkey routes to account settings before secret entry',
    (t) async {
      final bridge = MissingPasskeyBridge();
      var opened = false;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () async {
                await totpPrerequisite(c, bridge, () => opened = true);
              },
              child: const Text('Start'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Start'));
      await t.pumpAndSettle();
      expect(find.text('Add a passkey first'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      await t.tap(find.text('Account & security'));
      await t.pumpAndSettle();
      expect(opened, isTrue);
      expect(bridge.adds, 0);
    },
  );
  testWidgets(
    'enrollment validates, hides secret and requires explicit verification',
    (t) async {
      final bridge = Bridge();
      String? result;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () async {
                result = await addTotpDialog(
                  c,
                  bridge,
                  camera: (_, _) => const SizedBox.expand(),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Open'));
      await t.pumpAndSettle();
      await t.tap(find.text('Enter key manually'));
      await t.pumpAndSettle();
      expect(t.widget<TextField>(find.byType(TextField)).obscureText, isTrue);
      await t.enterText(find.byType(TextField), 'SYNTHETICKEY');
      await t.pump();
      expect(
        t
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Next'))
            .onPressed,
        isNull,
      );
      await t.enterText(find.byType(TextField), 'jbsw y3dp ehpk 3pxp');
      await t.pump();
      await t.tap(find.text('Next'));
      await t.pumpAndSettle();
      await t.tap(find.text('Verify and add'));
      await t.pump();
      expect(bridge.adds, 0);
      expect(find.text('Enter a name.'), findsOneWidget);
      await t.enterText(find.byType(TextField).at(0), 'Example');
      await t.tap(find.text('Verify and add'));
      await t.pumpAndSettle();
      expect(bridge.adds, 1);
      expect(result, 'entry');
    },
  );
  testWidgets('generated code loads automatically and clears on background', (
    t,
  ) async {
    final bridge = Bridge();
    await t.pumpWidget(
      MaterialApp(
        home: TotpEntryDialog(bridge: bridge, entryId: 'entry'),
      ),
    );
    await t.pump();
    await t.pump();
    expect(bridge.reads, 1);
    expect(find.text('123456'), findsOneWidget);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await t.pump();
    expect(find.text('123456'), findsNothing);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    await t.pump();
    expect(bridge.reads, 2);
    await t.pumpWidget(const SizedBox());
  });
}

class MissingPasskeyBridge extends Bridge {
  @override
  Future<SessionResponse> read(String path) async =>
      const SessionResponse(200, '{"passkeys":0}');
}

void qrTests() {}
