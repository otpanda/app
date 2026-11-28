import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/transfer/android_export_saver.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/export-save');
  final calls = <MethodCall>[];
  var current = true;
  var retireOnChoose = false;
  setUp(() {
    calls.clear();
    current = true;
    retireOnChoose = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'choose') {
            if (retireOnChoose) current = false;
            return 'ticket';
          }
          if (call.method == 'commit') return true;
          return null;
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );
  test('chooser receives metadata only, live identity commits once', () async {
    expect(
      await AndroidExportSaver(channel)
          .save('codes.json', 'synthetic-secret', () async => current),
      isTrue,
    );
    expect(calls.map((c) => c.method), ['choose', 'commit']);
    expect(calls.first.arguments, {'name': 'codes.json'});
    expect(calls.last.arguments, {
      'ticket': 'ticket',
      'text': 'synthetic-secret',
    });
  });
  test('identity lost during picker never sends plaintext', () async {
    retireOnChoose = true;
    expect(
      await AndroidExportSaver(channel)
          .save('codes.json', 'synthetic-secret', () async => current),
      isFalse,
    );
    expect(calls.map((c) => c.method), ['choose', 'cancel']);
    expect(calls.last.arguments, {'ticket': 'ticket'});
  });
  test('retired root never opens picker', () async {
    current = false;
    expect(
      await AndroidExportSaver(channel)
          .save('codes.json', 'synthetic-secret', () async => current),
      isFalse,
    );
    expect(calls, isEmpty);
  });
}
