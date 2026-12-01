import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/google_link.dart';
import 'package:otpanda_client/session_contract.dart';

import 'security_updates_test.dart'
    show HeldOverviewBridge, SecurityBridge, open;

class GoogleBridge extends SecurityBridge implements GoogleLinkBridge {
  @override
  bool get googleDisconnectAvailable => true;
  @override
  Future<void> disconnectGoogle() async {}
  @override
  Future<SessionResponse> read(String path) async {
    if (path == '/v1/manage/account') {
      return SessionResponse(
        200,
        jsonEncode({
          'email': 'fixture@example.test',
          'passkeys': 1,
          'google': true,
          'recoveryDevices': 0,
        }),
      );
    }
    return super.read(path);
  }
}

class ConnectBridge extends SecurityBridge implements GoogleConnectBridge {
  @override
  bool get googleConnectAvailable => true;
  @override
  Future<String> connectGoogle() async => 'retry';
  @override
  String takeGoogleLinkResult() => '';
  @override
  Future<SessionResponse> read(String path) async {
    if (path == '/v1/manage/account') {
      return SessionResponse(
        200,
        jsonEncode({
          'email': 'fixture@example.test',
          'passkeys': 0,
          'google': false,
          'recoveryDevices': 0,
        }),
      );
    }
    return super.read(path);
  }
}

void sized(WidgetTester t, double w) {
  t.view.physicalSize = Size(w, 900);
  t.view.devicePixelRatio = 1;
  t.platformDispatcher.textScaleFactorTestValue = 2;
  addTearDown(() {
    t.view.reset();
    t.platformDispatcher.clearTextScaleFactorTestValue();
  });
}

void main() {
  for (final w in [320.0, 390.0]) {
    testWidgets(
      'account and security page lays out clean at ${w.toInt()}px, 2x text',
      (t) async {
        sized(t, w);
        final b = GoogleBridge()
          ..status = 'restored'
          ..clockNow = 100000;
        await open(t, b);
        expect(t.takeException(), isNull);
        // Every row action is still there and enabled.
        final disconnect = t.widget<OutlinedButton>(
          find.ancestor(
            of: find.text('Disconnect'),
            matching: find.byType(OutlinedButton),
          ),
        );
        expect(disconnect.onPressed, isNotNull);
        expect(find.text('Google'), findsOneWidget);
        expect(find.text('Connected'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'the connect variant lays out clean at ${w.toInt()}px, 2x text',
      (t) async {
        sized(t, w);
        final b = ConnectBridge()
          ..status = 'restored'
          ..clockNow = 100000;
        await open(t, b);
        expect(t.takeException(), isNull);
        final connect = t.widget<OutlinedButton>(
          find.ancestor(
            of: find.text('Connect'),
            matching: find.byType(OutlinedButton),
          ),
        );
        expect(connect.onPressed, isNotNull);
        expect(find.text('Not connected'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'the loading placeholder lays out clean at ${w.toInt()}px, 2x text',
      (t) async {
        sized(t, w);
        final b = HeldOverviewBridge()
          ..status = 'restored'
          ..clockNow = 100000
          ..heldOverview = Completer<SessionResponse>();
        // The overview never lands: pumpAndSettle would wait on the loading
        // shimmer, so pump fixed frames instead.
        await t.pumpWidget(
          MaterialApp(
            home: BrowserAccountPage(
              bridge: b,
              clock: () => 100000,
              accountOnly: true,
              navigation: 'settings/account-security',
              loginEnabled: true,
            ),
          ),
        );
        await t.pump();
        await t.pump(const Duration(milliseconds: 200));
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('the sign-in entry scaffold lays out clean at 320px, 2x text', (
    t,
  ) async {
    sized(t, 320);
    final b = SecurityBridge()
      ..status = 'idle'
      ..clockNow = 100000;
    await open(t, b);
    expect(t.takeException(), isNull);
    // The demo action stays reachable: a shorter label at this scale.
    final demo = t.widget<TextButton>(
      find.ancestor(of: find.text('Demo'), matching: find.byType(TextButton)),
    );
    expect(demo.onPressed, isNotNull);
    expect(t.getSemantics(find.text('Demo')).label, contains('Temporary demo'));
    await t.pumpWidget(const SizedBox());
  });
}
