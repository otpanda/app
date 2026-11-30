import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:otpanda_client/main_page_batch.dart';
import 'package:otpanda_client/refresh_bar.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/totp_batch_contract.dart';
import 'package:otpanda_client/product_shell.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/main.dart';
import 'package:otpanda_client/branding.dart' show bareOttyImage;
import 'package:material_ui/material_ui.dart';

import 'product_shell_test.dart' show FakeTransport, TestCopyHint;

bool _fontsLoaded = false;

class BatchBridge extends FakeTransport implements TotpBatchBridge {
  BatchBridge(super.routes);
  int batches = 0;
  final requests = <List<String>>[];
  @override
  Future<SessionResponse> totpBatch(
    List<String> ids, {
    required int windowSeconds,
  }) async {
    batches++;
    requests.add(List.of(ids));
    return SessionResponse(
      200,
      jsonEncode({
        'serverNow': 45000,
        'coverageUntil': 600000,
        'totalCodes': 20 * ids.length,
        'entries': [
          for (final id in ids)
            {
              'entryId': id,
              'period': 30,
              'digits': 7,
              'validFrom': 30,
              'codes': List.filled(20, '0000001'),
            },
        ],
        'omitted': [],
      }),
    );
  }
}


void main() {
  testWidgets(
    'generated codes survive the codes view being removed and rebuilt (Settings round trip)',
    (t) async {
      t.view.physicalSize = const Size(390, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      SessionResponse ok(Object o) => SessionResponse(200, jsonEncode(o));
      final bridge = BatchBridge({
        '/v1/manage/session': ok({'ownerId': 'owner', 'expiresAt': 9999999}),
        '/v1/manage/entries': ok({
          'entries': [
            {
              'entry_id': 'a',
              'label': 'Kept',
              'service_id': 'custom-totp',
              'capabilities': {'manage': true},
              'account_name': 'me',
              'totp': true,
            },
          ],
        }),
        '/v1/manage/active-codes': ok({'records': []}),
        '/v1/manage/sources': ok({'sources': []}),
        '/v1/manage/unassigned': ok({'records': []}),
      });
      final c = ReadWorkspaceController(bridge: bridge, clock: () => 45000);
      addTearDown(c.dispose);
      final slot = MainPageBatchSlot();
      addTearDown(slot.dispose);
      await c.refresh();
      Widget shell() => MaterialApp(
        theme: otpandaTheme(),
        home: ProductShell(
          controller: c,
          batchClock: () => 0,
          batchSlot: slot,
          onCopyAssigned: (_) async {},
          onCopyPrivate: (_) async {},
          clock: () => 45000,
          onSignedOut: () {},
          copyHintStore: TestCopyHint(),
          batchPolicy: const BatchPolicy(
            maxEntries: 1,
            maxTotalCodes: 32,
            minPeriodSeconds: 20,
            maxPeriodSeconds: 86400,
            maxWindowSeconds: 600,
            minRemainingMs: 1000,
          ),
        ),
      );
      await t.pumpWidget(shell());
      await t.pump();
      await t.pump(const Duration(milliseconds: 50));
      expect(find.text('0000001'), findsOneWidget);
      final fetched = bridge.batches;
      await t.pumpWidget(const MaterialApp(home: SizedBox()));
      expect(slot.controller, isNotNull);
      await t.pumpWidget(shell());
      // First frame after return: the held code is already on screen.
      expect(find.text('0000001'), findsOneWidget);
      await t.pump(const Duration(milliseconds: 50));
      expect(find.text('0000001'), findsOneWidget);
      expect(bridge.batches, fetched);
    },
  );
}
