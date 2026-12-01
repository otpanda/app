import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/page_links.dart';

String enc(String id) => base64Url.encode(utf8.encode(id)).replaceAll('=', '');

void main() {
  group('pageRouteFromFragment', () {
    test('known pages open', () {
      for (final r in [
        'codes',
        'settings',
        'settings/account-security',
        'settings/account-security/passkeys',
        'settings/sources',
        'settings/display',
        'settings/sharing',
        'settings/transfer-codes',
        'settings/about',
      ]) {
        expect(pageRouteFromFragment('/$r'), r);
      }
    });

    test('old sources spelling maps to the Sources page', () {
      expect(pageRouteFromFragment('/sources'), 'settings/sources');
    });

    test('detail pages open with a canonical id', () {
      final a = 'accounts/${enc('entry-1')}';
      expect(pageRouteFromFragment('/$a'), a);
      final u = 'unassigned-details/${enc('s')}/${enc('e')}';
      expect(pageRouteFromFragment('/$u'), u);
    });

    test('anything else goes to Codes', () {
      for (final f in <String?>[
        null,
        '',
        '/',
        'codes',
        '/demo',
        '/invite',
        '/recovery',
        '/recovery/start',
        '/settings/unknown',
        '/accounts/!!',
        '/accounts/${enc('x')}/extra',
        '/native=abc',
        '/https://evil.example/',
        '/../codes',
        '/codes?x=1',
        '/${'a' * 1600}',
      ]) {
        expect(pageRouteFromFragment(f), 'codes', reason: '$f');
      }
    });
  });

  group('PageLinkInbox', () {
    const channel = MethodChannel('app.otpanda/links.test');

    test('a pushed link opens its page, a bad one opens Codes', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final got = <String>[];
      final inbox = PageLinkInbox(channel: channel, onRoute: got.add);
      for (final f in ['/settings/sources', '/demo']) {
        await TestDefaultBinaryMessengerBinding
            .instance
            .defaultBinaryMessenger
            .handlePlatformMessage(
              channel.name,
              channel.codec.encodeMethodCall(MethodCall('pageLink', f)),
              (_) {},
            );
      }
      expect(got, ['settings/sources', 'codes']);
      inbox.dispose();
    });

    test('takePending opens a link kept natively, none opens nothing', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final got = <String>[];
      String? pending = '/settings/display';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            expect(call.method, 'takePageLink');
            final l = pending;
            pending = null;
            return l;
          });
      final inbox = PageLinkInbox(channel: channel, onRoute: got.add);
      await inbox.takePending();
      await inbox.takePending();
      expect(got, ['settings/display']);
      inbox.dispose();
    });
  });
}
