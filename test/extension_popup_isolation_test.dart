import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/extension_popup.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/session_contract.dart';

import 'theme_screens_test.dart' show fonts, shot;

class IdentityBridge implements BrowserSessionBridge, RealtimeBridge {
  String state = 'restored', identity = 'old';
  final reads = <String>[];
  Completer<SessionResponse>? codeGate, entryGate;
  void Function(String)? hint;
  int now = 1800000000000;
  @override
  String get status => state;
  @override
  Future<void> get ready async {}
  @override
  Future<void> start(String mode) async {
    identity = 'new';
    state = 'restored';
  }

  @override
  void logout() {
    state = 'idle';
  }

  @override
  void clear() {
    state = 'idle';
  }

  @override
  Future<SessionResponse> read(String path) async {
    reads.add('$identity:$path');
    if (path.endsWith('active-codes')) {
      if (codeGate != null) return codeGate!.future;
      return codes(identity, now);
    }
    if (entryGate != null) return entryGate!.future;
    return SessionResponse(
      200,
      jsonEncode({
        'entries': [
          {
            'entry_id': identity,
            'service_name': '$identity service',
            'account_name': '$identity account',
            'capabilities': {'manage': false},
          },
        ],
      }),
    );
  }

  @override
  void Function() realtimeSubscribe(void Function(String) listener) {
    hint = listener;
    return () => hint = null;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

SessionResponse codes(String id, int now) => SessionResponse(
  200,
  jsonEncode({
    'records': [
      {
        'entryId': id,
        'code': id == 'old' ? '111111' : '222222',
        'receivedAt': now - 1000,
        'expiresAt': now + 60000,
      },
    ],
  }),
);
void main() {
  testWidgets(
    'display tick expires a row without a read; stale copy never uses the clipboard',
    (t) async {
      final capture = Platform.environment['THEME_SHOTS'] != null;
      if (capture) await fonts(t);
      final b = IdentityBridge();
      t.view.physicalSize = const Size(390, 600);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final clipboard =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var clipboardWrites = 0;
      clipboard.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') clipboardWrites++;
        return null;
      });
      addTearDown(
        () => clipboard.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await t.pumpWidget(
        RepaintBoundary(
          key: const Key('shot-root'),
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: otpandaTheme(),
            home: ExtensionPopupView(bridge: b, clock: () => b.now),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('old service'), findsOneWidget);
      final readCount = b.reads.length;
      final copy = t
          .widget<TextButton>(find.widgetWithText(TextButton, '111111'))
          .onPressed!;
      copy();
      await t.pumpAndSettle();
      expect(clipboardWrites, 1);
      expect(find.text('Copied'), findsOneWidget);
      b.now += 3000;
      await t.pump(const Duration(seconds: 3));
      expect(find.text('Copied'), findsNothing);
      if (capture) await shot(t, 'extension-popup-active-390');
      b.now += 57000;
      copy(); // Old callback, before the next visible clock tick.
      await t.pump(const Duration(seconds: 1));
      expect(clipboardWrites, 1);
      expect(find.text('111111'), findsNothing);
      expect(find.textContaining('No codes right now'), findsOneWidget);
      expect(b.reads.length, readCount);
      if (capture) await shot(t, 'extension-popup-expired-390');
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('replacing the bridge retires the popup with its delayed rows', (
    t,
  ) async {
    final old = IdentityBridge()..codeGate = Completer<SessionResponse>();
    final next = IdentityBridge()..identity = 'new';
    Widget page(IdentityBridge b) => MaterialApp(
      home: ExtensionPopupView(bridge: b, clock: () => b.now),
    );
    await t.pumpWidget(page(old));
    await t.pumpAndSettle();
    expect(find.text('Loading your codes...'), findsOneWidget);
    final oldHint = old.hint!;
    await t.pumpWidget(page(next));
    await t.pumpAndSettle();
    old.codeGate!.complete(codes('old', old.now));
    oldHint('identity-lost');
    await t.pumpAndSettle();
    expect(find.text('222222'), findsOneWidget);
    expect(find.text('old service'), findsNothing);
    expect(find.text('111111'), findsNothing);
    expect(next.reads, hasLength(2));
    expect(old.reads, hasLength(1));
    await t.pumpWidget(const SizedBox());
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'clipboard completion from a retired identity cannot mark a fresh row copied',
    (t) async {
      final b = IdentityBridge();
      final pending = Completer<void>();
      final clipboard =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var writes = 0;
      clipboard.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          writes++;
          await pending.future;
        }
        return null;
      });
      addTearDown(
        () => clipboard.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await t.pumpWidget(
        MaterialApp(
          home: ExtensionPopupView(bridge: b, clock: () => b.now),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('111111'));
      await t.pumpAndSettle();
      expect(writes, 1);
      await t.tap(find.text('Sign out'));
      await t.pumpAndSettle();
      await t.tap(find.text('Sign in'));
      await t.pumpAndSettle();
      pending.complete();
      await t.pumpAndSettle();
      expect(find.text('222222'), findsOneWidget);
      expect(find.text('Copied'), findsNothing);
      expect(find.text('111111'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'local logout failure stays private and stale failure cannot replace new identity',
    (t) async {
      final b = IdentityBridge();
      await t.pumpWidget(
        MaterialApp(
          home: ExtensionPopupView(bridge: b, clock: () => b.now),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Sign out'));
      await t.pumpAndSettle();
      final oldListener = b.hint!;
      oldListener('logout-failed');
      await t.pump();
      expect(find.textContaining('Sign out did not complete'), findsOneWidget);
      expect(find.text('111111'), findsNothing);
      await t.tap(find.text('Sign in'));
      await t.pumpAndSettle();
      expect(find.text('222222'), findsOneWidget);
      oldListener('logout-failed');
      await t.pump();
      expect(find.textContaining('Sign out did not complete'), findsNothing);
      expect(find.text('222222'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'other surface identity invalidation clears displayed private state immediately',
    (t) async {
      final b = IdentityBridge();
      await t.pumpWidget(
        MaterialApp(
          home: ExtensionPopupView(bridge: b, clock: () => b.now),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('111111'), findsOneWidget);
      expect(find.text('old service'), findsOneWidget);
      b.state = 'idle';
      b.hint!('identity-lost');
      await t.pump();
      expect(find.text('111111'), findsNothing);
      expect(find.text('old service'), findsNothing);
      expect(find.text('Sign in'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('old delayed read cannot block or populate new sign-in', (
    t,
  ) async {
    final b = IdentityBridge();
    await t.pumpWidget(
      MaterialApp(
        home: ExtensionPopupView(bridge: b, clock: () => b.now),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('111111'), findsOneWidget);
    final old = Completer<SessionResponse>();
    b.codeGate = old;
    b.now += 3000;
    b.hint!('changed');
    await t.pumpAndSettle();
    await t.tap(find.text('Sign out'));
    await t.pumpAndSettle();
    expect(find.text('111111'), findsNothing);
    b.codeGate = null;
    await t.tap(find.text('Sign in'));
    await t.pumpAndSettle();
    expect(
      find.text('222222'),
      findsOneWidget,
      reason: 'new identity must load before old read completes',
    );
    old.complete(codes('old', b.now));
    await t.pumpAndSettle();
    expect(find.text('111111'), findsNothing);
    expect(find.text('222222'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('old entries completion cannot replace new identity names', (
    t,
  ) async {
    final b = IdentityBridge()..entryGate = Completer<SessionResponse>();
    final old = b.entryGate!;
    await t.pumpWidget(
      MaterialApp(
        home: ExtensionPopupView(bridge: b, clock: () => b.now),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.text('Sign out'));
    await t.pumpAndSettle();
    b.entryGate = null;
    await t.tap(find.text('Sign in'));
    await t.pumpAndSettle();
    expect(find.text('new service'), findsOneWidget);
    old.complete(
      const SessionResponse(
        200,
        '{"entries":[{"entry_id":"old","service_name":"old late service","capabilities":{"manage":false}}]}',
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('new service'), findsOneWidget);
    expect(find.text('old late service'), findsNothing);
    expect(find.text('111111'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('old error and finally do not end a new identity held read', (
    t,
  ) async {
    final b = IdentityBridge();
    await t.pumpWidget(
      MaterialApp(
        home: ExtensionPopupView(bridge: b, clock: () => b.now),
      ),
    );
    await t.pumpAndSettle();
    final old = Completer<SessionResponse>();
    b.codeGate = old;
    b.now += 3000;
    b.hint!('changed');
    await t.pumpAndSettle();
    await t.tap(find.text('Sign out'));
    await t.pumpAndSettle();
    final fresh = Completer<SessionResponse>();
    b.codeGate = fresh;
    await t.tap(find.text('Sign in'));
    await t.pumpAndSettle();
    old.complete(const SessionResponse(503, '{}'));
    await t.pumpAndSettle();
    expect(find.textContaining('Could not load'), findsNothing);
    expect(find.text('Loading your codes...'), findsOneWidget);
    fresh.complete(codes('new', b.now));
    await t.pumpAndSettle();
    expect(find.text('222222'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
    'worker signed-out state followed by explicit new signin rejects old read',
    (t) async {
      final b = IdentityBridge();
      await t.pumpWidget(
        MaterialApp(
          home: ExtensionPopupView(bridge: b, clock: () => b.now),
        ),
      );
      await t.pumpAndSettle();
      final old = Completer<SessionResponse>();
      b.codeGate = old;
      b.now += 3000;
      b.hint!('changed');
      await t.pumpAndSettle();
      b.state = 'idle';
      await t.pump(const Duration(seconds: 1));
      b.codeGate = null;
      await t.tap(find.text('Sign in'));
      await t.pumpAndSettle();
      old.complete(codes('old', b.now));
      await t.pumpAndSettle();
      expect(find.text('222222'), findsOneWidget);
      expect(find.text('111111'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );
}
