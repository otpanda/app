import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:otpanda_client/native/native_contacts.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.otpanda/contacts');

  test(
    'ChannelContactEmails maps results and never throws on bridge errors',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            switch (call.method) {
              case 'needsPermission':
                return true;
              case 'suggest':
                return [
                  {'email': 'dana@example.test', 'name': 'Dana'},
                  {'email': 'rami@example.test', 'name': 7},
                  'garbage',
                ];
              default:
                return null;
            }
          });
      const source = ChannelContactEmails();
      expect(await source.needsPermission(), true);
      final r = await source.suggest('dana');
      expect(r.length, 2);
      expect(r[0].email, 'dana@example.test');
      expect(r[0].name, 'Dana');
      expect(r[1].name, isNull, reason: 'non-string names dropped');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    },
  );

  test('ChannelContactEmails null suggest answer maps to empty', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => null);
    const source = ChannelContactEmails();
    expect(await source.suggest('x'), isEmpty);
    expect(
      await source.needsPermission(),
      true,
      reason: 'null needsPermission means treat as needed',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('UnavailableContactEmails hides suggestions', () async {
    const source = UnavailableContactEmails();
    expect(await source.needsPermission(), false);
    expect(await source.suggest('dana'), isEmpty);
  });
}
