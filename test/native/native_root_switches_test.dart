import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_device_startup.dart';

void main() {
  test(
    'planned native device features are visible while runtime proof remains required',
    () {
      expect(nativeAuthEnabled, isTrue);
    },
  );
}
