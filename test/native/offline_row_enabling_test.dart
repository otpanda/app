import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_offline_setting.dart';

void main() {
  test('the row enabling flag is provider state, not widget state', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(offlineRowEnabling), isFalse);
    container.read(offlineRowEnabling.notifier).set(true);
    expect(container.read(offlineRowEnabling), isTrue);
    container.read(offlineRowEnabling.notifier).set(true);
    expect(container.read(offlineRowEnabling), isTrue);
    container.read(offlineRowEnabling.notifier).set(false);
    expect(container.read(offlineRowEnabling), isFalse);
  });
}
