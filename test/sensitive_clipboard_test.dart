import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/management_contract.dart';
import 'package:otpanda_client/sensitive_clipboard.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/sharing_contract.dart';
import 'package:otpanda_client/sharing_page.dart';

const _secret = 'synthetic_secret_value';

class _Transport implements ManagementTransport {
  @override
  Future<SessionResponse> request(
    String path,
    String method,
    Map<String, Object?>? body,
  ) async => SessionResponse(200, switch (path) {
    '/v1/manage/sharing/invite/create' =>
      '{"token":"$_secret","inviteId":"i1","expiresAt":9}',
    '/v1/manage/machine/token/create' =>
      '{"token":"$_secret","tokenId":"t1","expiresAt":null}',
    '/v1/manage/machine/profiles/list' => '{"profiles":[{"profileId":"p1","name":"Synthetic device","mode":"all","createdAt":1,"revokedAt":null,"entryIds":[],"tokens":[]}]}',
    '/v1/manage/sharing/contacts/list' => '{"contacts":[]}',
    _ when path.endsWith('invite/list') => '{"invites":[]}',
    _ when path.endsWith('entries/list') => '{"entries":[]}',
    _ => '{"ok":true}',
  });
}

void main() {
  final calls = <MethodCall>[];
  late Future<Object?> Function(MethodCall) host;
  final plain = <String>[];

  setUp(() {
    calls.clear();
    plain.clear();
    host = (_) async => true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(sensitiveClipboardChannel, (c) {
          calls.add(c);
          return host(c);
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (c) async {
          if (c.method == 'Clipboard.setData') {
            plain.add((c.arguments as Map)['text'] as String);
          }
          return null;
        });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(sensitiveClipboardChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  test('android: host copies as sensitive, no plain copy', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await copySensitive(_secret);
    expect(calls.single.method, 'copy');
    expect(calls.single.arguments, {'text': _secret});
    expect(plain, isEmpty);
  });

  test('android: missing host plugin falls back to a plain copy', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    host = (_) async => throw MissingPluginException();
    await copySensitive(_secret);
    expect(plain, [_secret]);
  });

  test('android: host error falls back to a plain copy', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    host = (_) async => throw PlatformException(code: 'clipboard');
    await copySensitive(_secret);
    expect(plain, [_secret]);
  });

  test('android: host answering false falls back to a plain copy', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    host = (_) async => false;
    await copySensitive(_secret);
    expect(plain, [_secret]);
  });

  for (final p in [
    TargetPlatform.iOS,
    TargetPlatform.linux,
    TargetPlatform.macOS,
    TargetPlatform.windows,
  ]) {
    test('$p: plain copy, host never called', () async {
      debugDefaultTargetPlatformOverride = p;
      await copySensitive(_secret);
      expect(calls, isEmpty);
      expect(plain, [_secret]);
    });
  }

  Future<void> open(WidgetTester t) async {
    t.view.physicalSize = const Size(900, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SharingPage(
            client: SharingClient(_Transport()),
            entries: const [ManagedEntry('e1', 'Mozilla', 'me', true)],
            share: (_) async {},
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  testWidgets('default invite-link copy goes through the sensitive host', (
    t,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await open(t);
    await t.tap(find.byKey(const Key('invite-button')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('mode-all')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('terms-confirm')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('secret-copy')));
    await t.pumpAndSettle();
    expect(calls.single.method, 'copy');
    expect((calls.single.arguments as Map)['text'], contains(_secret));
    expect(plain, isEmpty);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('default machine-token copy goes through the sensitive host', (
    t,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await open(t);
    await t.tap(find.byKey(const Key('new-token-p1')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('expiry-0')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('secret-copy')));
    await t.pumpAndSettle();
    expect(calls.single.arguments, {'text': _secret});
    expect(plain, isEmpty);
    debugDefaultTargetPlatformOverride = null;
  });
}
