// Disposable emulator only. Real AndroidKeyStore and production platform host,
// not server authentication or a provider ceremony.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:otpanda_client/native/android_adapters.dart';
import 'package:otpanda_client/native/native_phone_requester.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const phase = String.fromEnvironment(
    'PHONE_CUSTODY_PHASE',
    defaultValue: 'prepare',
  );
  testWidgets('production Android phone custody phase $phase', (t) async {
    const custody = ChannelPhoneRequestCustody();
    const phone = AndroidPhoneRequestKey();
    final ordinary = AndroidKeystoreAdapter();
    const a = 'abcdefghijkl', b = 'mnopqrstuvwx';
    if (phase == 'prepare') {
      await nativeChannel.invokeMethod('clearDeviceId');
      await ordinary.deleteKey();
      final public = await phone.beginNewKey();
      await custody.write(
        jsonEncode({
          'v': 1,
          'id': a,
          'rendezvous': 'test-only',
          'number': null,
          'expiresAt': 4102444800000,
          'verifier': 'v' * 64,
          'nonce': 'n' * 16,
          'public': base64Url.encode(public).replaceAll('=', ''),
        }),
      );
      expect(await custody.read(), isNotNull);
      expect(await custody.pendingPublicKey(), public);
    } else {
      final raw = await custody.read();
      expect(
        raw,
        isNotNull,
        reason: 'encrypted record must survive app process replacement',
      );
      final record = jsonDecode(raw!) as Map<String, dynamic>;
      final public = base64Url.decode(
        base64Url.normalize(record['public'] as String),
      );
      expect(await custody.pendingPublicKey(), public);
      expect(await phone.signDer(Uint8List.fromList([1, 2, 3])), isNotEmpty);
      await phone.adopt(a, Uint8List.fromList(public));
      expect(await nativeChannel.invokeMethod<String>('readDeviceId'), a);
      expect(await custody.read(), isNull);
      expect(
        await ordinary.ensureKey(),
        public,
        reason: 'adopted active signing key must be the pending key',
      );
      await phone.adopt(
        a,
        Uint8List.fromList(public),
      ); // idempotent after cleanup
      final next = await phone.beginNewKey();
      await custody.write(
        jsonEncode({
          ...record,
          'public': base64Url.encode(next).replaceAll('=', ''),
        }),
      );
      await nativeChannel.invokeMethod('writeDeviceId', {'id': b});
      await expectLater(phone.adopt(a, next), throwsA(anything));
      expect(await nativeChannel.invokeMethod<String>('readDeviceId'), b);
      await custody.clear();
      expect(
        await ordinary.ensureKey(),
        public,
        reason: 'pending cleanup must not delete active key',
      );
      await nativeChannel.invokeMethod('clearDeviceId');
      await ordinary.deleteKey();
      expect(await custody.read(), isNull);
      expect(await nativeChannel.invokeMethod<String>('readDeviceId'), isNull);
    }
  });
}
