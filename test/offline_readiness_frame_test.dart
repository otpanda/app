import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/account_security/offline_readiness_frame.dart';

void main() {
  test('the readiness frame is provider state, not page state', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(offlineReadinessFrame).epoch, 0);
    expect(container.read(offlineReadinessFrame).busy, isFalse);

    final controller = container.read(offlineReadinessFrame.notifier);
    expect(controller.bump(), 1);
    expect(controller.bump(), 2);
    expect(container.read(offlineReadinessFrame).epoch, 2);

    controller.busy(true);
    expect(container.read(offlineReadinessFrame).busy, isTrue);
    controller.busy(false);
    expect(container.read(offlineReadinessFrame).busy, isFalse);
    // Setting what it already holds changes nothing.
    controller.busy(false);
    expect(container.read(offlineReadinessFrame).epoch, 2);
  });
}
