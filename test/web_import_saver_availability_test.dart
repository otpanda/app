import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/session_contract.dart';

import 'browser_import_root_test.dart' show Host;
import 'transfer/batch_import_saver_test.dart' show Journal;

/// Synthetic reproduction of the Add-key route's "Google export import is not
/// available on this client yet." message: it appears whenever the shell is
/// built with no import saver, and the web saver needs the optional
/// /v1/manage/session?view=cache-v1 identity read to succeed.
class _Flaky extends Host {
  _Flaky(super.journal, this.mode);
  final String mode;
  int identityReads = 0;
  final gate = Completer<SessionResponse>();
  @override
  Future<SessionResponse> read(String p) async {
    if (!p.contains('cache-v1')) return super.read(p);
    identityReads++;
    if (mode == 'always500') return const SessionResponse(500, '{}');
    if (mode == 'first500' && identityReads == 1) {
      return const SessionResponse(500, '{}');
    }
    if (mode == 'oldapi404') return const SessionResponse(404, '{}');
    if (identityReads > 1 && mode == 'otherOwner') {
      return SessionResponse(
        200,
        jsonEncode({
          'ownerId': 'someone-else',
          'sessionId': 'c' * 64,
          'expiresAt': DateTime.now().millisecondsSinceEpoch + 60000,
        }),
      );
    }
    if (identityReads > 1 && mode == 'expired') {
      return SessionResponse(
        200,
        jsonEncode({
          'ownerId': 'synthetic',
          'sessionId': 'a' * 64,
          'expiresAt': DateTime.now().millisecondsSinceEpoch - 1,
        }),
      );
    }
    if (identityReads > 1 && mode == 'late') {
      return gate.future;
    }
    if (mode == 'otherOwner' || mode == 'expired' || mode == 'late') {
      return const SessionResponse(500, '{}');
    }
    return super.read(p);
  }
}

Future<ProductShell> _shell(WidgetTester t, Host h) async {
  await t.pumpWidget(
    MaterialApp(
      theme: otpandaTheme(),
      home: BrowserAccountPage(bridge: h, workspaceEnabled: true),
    ),
  );
  await t.pumpAndSettle();
  return t.widget<ProductShell>(find.byType(ProductShell));
}

void main() {
  testWidgets('healthy identity read: saver present at once', (t) async {
    final h = _Flaky(Journal(), 'ok');
    final shell = await _shell(t, h);
    expect(shell.importSaver, isNotNull);
    expect(h.identityReads, 1);
  });
  testWidgets(
    'one failed identity read recovers by itself (was: unavailable for the whole session)',
    (t) async {
      final h = _Flaky(Journal(), 'first500');
      expect((await _shell(t, h)).importSaver, isNull);
      await t.pump(const Duration(seconds: 3));
      await t.pumpAndSettle();
      expect(
        t.widget<ProductShell>(find.byType(ProductShell)).importSaver,
        isNotNull,
      );
      expect(h.identityReads, 2);
      await t.pump(const Duration(seconds: 30));
      expect(
        h.identityReads,
        2,
        reason: 'no further reads once the key is held',
      );
    },
  );
  for (final mode in ['always500', 'oldapi404']) {
    testWidgets(
      '$mode: bounded retries (3), then stays unavailable, never an identity guess',
      (t) async {
        final h = _Flaky(Journal(), mode);
        expect((await _shell(t, h)).importSaver, isNull);
        await t.pump(const Duration(seconds: 60));
        expect(h.identityReads, 4);
        expect(
          t.widget<ProductShell>(find.byType(ProductShell)).importSaver,
          isNull,
        );
      },
    );
  }
  testWidgets('stale: a key already held is never re-read or replaced', (
    t,
  ) async {
    final h = _Flaky(Journal(), 'ok');
    await _shell(t, h);
    await t.pump(const Duration(seconds: 60));
    expect(h.identityReads, 1);
  });
  for (final mode in ['otherOwner', 'expired']) {
    testWidgets(
      '$mode answer on retry is never adopted; budget still bounded',
      (t) async {
        final h = _Flaky(Journal(), mode);
        expect((await _shell(t, h)).importSaver, isNull);
        await t.pump(const Duration(seconds: 60));
        expect(
          t.widget<ProductShell>(find.byType(ProductShell)).importSaver,
          isNull,
        );
        expect(h.identityReads, 4);
      },
    );
  }
  testWidgets(
    'late response after the page is gone changes nothing and throws nothing',
    (t) async {
      final h = _Flaky(Journal(), 'late');
      await _shell(t, h);
      await t.pump(const Duration(seconds: 3));
      expect(h.identityReads, 2);
      await t.pumpWidget(const SizedBox());
      h.gate.complete(
        SessionResponse(
          200,
          jsonEncode({
            'ownerId': 'synthetic',
            'sessionId': 'a' * 64,
            'expiresAt': DateTime.now().millisecondsSinceEpoch + 60000,
          }),
        ),
      );
      await t.pump(const Duration(seconds: 30));
      expect(h.identityReads, 2);
    },
  );
}
