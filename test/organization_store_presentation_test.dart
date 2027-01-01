import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/account_security/organization_store_presentation.dart';

void main() {
  test('the organization store is provider state, not page state', () {
    // app#669: the document the page shows can be read without mounting it.
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final store = container.read(organizationStore);
    expect(container.read(organizationStore), same(store));

    container.read(organizationStore.notifier).reset();
    expect(container.read(organizationStore), isNot(same(store)));
  });
}
