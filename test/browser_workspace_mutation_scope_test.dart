import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/adaptive_panel.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/import_recovery_journal.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/totp_enrollment.dart';

import 'browser_import_root_test.dart' show Host;
import 'totp_enrollment_test.dart' as enrollment show Bridge;
import 'transfer/batch_import_saver_test.dart' show Journal;

class CountingJournal extends Journal {
  int successfulClears = 0;
  @override
  Future<bool> clear(ImportAttempt value) async {
    final ok = await super.clear(value);
    if (ok) successfulClears++;
    return ok;
  }
}

class PendingBrowserCommit extends Host {
  PendingBrowserCommit(super.journal);
  final response = Completer<void>();
  @override
  Future<SessionResponse> importPost(String path, String raw, int epoch) async {
    final reply = await super.importPost(path, raw, epoch);
    if (path.endsWith('batch-begin')) await response.future;
    return reply;
  }
}

class PendingAdd extends enrollment.Bridge {
  final reply = Completer<String>();
  @override
  Future<String> addTotp(
    String label,
    String account,
    String secret, {
    String? catalogId,
  }) {
    adds++;
    return reply.future;
  }
}

void main() {
  testWidgets(
    'leaving Transfer while the successful reply is held reopens recovery exactly once',
    (t) async {
      final journal = CountingJournal();
      final host = PendingBrowserCommit(journal);
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final epoch = DateTime.now().millisecondsSinceEpoch;
      final origin = t.binding.clock.now();
      int appClock() =>
          epoch + t.binding.clock.now().difference(origin).inMilliseconds;
      Future<void> route(String nav) async {
        await t.pumpWidget(
          MaterialApp(
            theme: otpandaTheme(),
            home: BrowserAccountPage(
              bridge: host,
              workspaceEnabled: true,
              navigation: nav,
              clock: appClock,
            ),
          ),
        );
        await t.pumpAndSettle();
      }

      await route('settings/transfer-codes');
      await t.tap(find.text('Import file'));
      await t.pumpAndSettle();
      await t.tap(find.text('Import 1 account'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(host.begin, 1);
      expect(journal.value?.outcome, 'pending');
      await route('codes');
      expect(find.text('Review import'), findsNothing);
      host.response.complete();
      await t.pump();
      await t.pumpAndSettle();
      expect(journal.value, isNotNull);
      expect(journal.successfulClears, 0);
      final readsBefore = host.readPaths
          .where((x) => x == '/v1/manage/entries')
          .length;
      await route('settings/transfer-codes');
      expect(journal.value, isNull);
      expect(journal.successfulClears, 1);
      expect(host.begin, 1);
      expect(host.finish, 0);
      await route('codes');
      await t.pump(const Duration(seconds: 16));
      await t.pumpAndSettle();
      expect(
        host.readPaths.where((x) => x == '/v1/manage/entries').length,
        greaterThan(readsBefore),
      );
      expect(find.text('Example'), findsWidgets);
      await route('settings/transfer-codes');
      expect(journal.successfulClears, 1);
      expect(host.begin, 1);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a successful old Add Account reply cannot produce a new identity receipt or another add',
    (t) async {
      final old = PendingAdd(), next = PendingAdd();
      final reported = <String?>[];
      var identity = Object();
      void Function(String)? scan;
      Widget app(enrollment.Bridge ownerBridge) => MaterialApp(
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () async {
              final owner = identity;
              reported.add(
                await addTotpDialog(
                  c,
                  ownerBridge,
                  identityAlive: () => identical(owner, identity),
                  camera: (received, _) {
                    scan = received;
                    return const SizedBox();
                  },
                ),
              );
            },
            child: const Text('Open Add'),
          ),
        ),
      );
      await t.pumpWidget(app(old));
      await t.tap(find.text('Open Add'));
      await t.pumpAndSettle();
      scan!(
        'otpauth://totp/Example:a?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Example',
      );
      await t.pumpAndSettle();
      final submit = t
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Add'))
          .onPressed!;
      submit();
      submit();
      await t.pump();
      expect(old.adds, 1);
      identity = Object();
      await t.pumpWidget(app(next));
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.byType(AdaptivePanel), findsNothing);
      expect(reported, [null]);
      await t.tap(find.text('Open Add'));
      await t.pumpAndSettle();
      expect(find.byType(AdaptivePanel), findsOneWidget);
      old.reply.complete('old-success-id');
      submit();
      await t.pumpAndSettle();
      expect(reported, [null]);
      expect(old.adds, 1);
      expect(next.adds, 0);
      expect(find.byType(AdaptivePanel), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );
}
