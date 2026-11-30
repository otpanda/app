import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_contacts.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('blank or address-only names become no name; real names stay', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          ChannelContactEmails.channel,
          (call) async => [
            {'email': 'a@example.test', 'name': ''},
            {'email': 'b@example.test', 'name': 'B@Example.test'},
            {'email': 'c@example.test'},
            {'email': 'd@example.test', 'name': ' Dana Fixture '},
          ],
        );
    final r = await const ChannelContactEmails().suggest('x');
    expect(r.map((e) => e.name), [null, null, null, 'Dana Fixture']);
    expect(r.map((e) => e.email), [
      'a@example.test',
      'b@example.test',
      'c@example.test',
      'd@example.test',
    ]);
  });
}
