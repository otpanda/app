import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/account_security/organization_frame.dart';

void main() {
  test('the organization frame is provider state, not page state', () {
    // app#669: the frame can be read and driven without mounting the page, so
    // a screen no longer has to rebuild to read two booleans.
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(organizationFrame).ready, isFalse);
    expect(container.read(organizationFrame).busy, isFalse);

    final controller = container.read(organizationFrame.notifier);
    expect(controller.frame(ready: true, busy: true), isTrue);
    expect(container.read(organizationFrame).ready, isTrue);
    expect(container.read(organizationFrame).busy, isTrue);

    // Setting the values it already holds is not a change.
    expect(controller.frame(ready: true, busy: true), isFalse);
    expect(controller.frame(busy: false), isTrue);
    expect(container.read(organizationFrame).ready, isTrue);
    expect(container.read(organizationFrame).busy, isFalse);
  });

  test('load landed is remembered separately from ready and busy', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final controller = container.read(organizationFrame.notifier);
    expect(container.read(organizationFrame).loadLanded, isFalse);
    controller.loadLanded(true);
    expect(container.read(organizationFrame).loadLanded, isTrue);
    // A later frame change keeps it.
    controller.frame(ready: true);
    expect(container.read(organizationFrame).loadLanded, isTrue);
    controller.loadLanded(false);
    expect(container.read(organizationFrame).loadLanded, isFalse);
  });
}
