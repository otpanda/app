import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/codes/detail_presentation.dart';
import 'package:otpanda_client/detail_routes.dart';

void main() {
  test('unavailable callback claims only the exact current route, once', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final details = c.read(codesDetails.notifier);
    final workspace = Object();
    final first = accountDetailRoute('first');
    final second = accountDetailRoute('second');
    details.sync(first, workspace, null);
    expect(c.read(codesDetails).owner, isNull);
    details.sync(first, workspace, 'owner');
    final before = c.read(codesDetails).ticket;
    details.sync(second, workspace, 'owner');
    expect(details.claimUnavailable(before), isFalse);
    final current = c.read(codesDetails).ticket;
    expect(details.claimUnavailable(current), isTrue);
    expect(details.claimUnavailable(current), isFalse);
    details.sync('codes', workspace, 'owner');
    details.sync(second, workspace, 'owner');
    expect(details.claimUnavailable(current), isFalse);
    expect(details.claimUnavailable(c.read(codesDetails).ticket), isTrue);
  });

  test(
    'controlled request binds only after the host selects the exact route',
    () {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final details = c.read(codesDetails.notifier);
      final first = Object(), second = Object();
      final a = accountDetailRoute('a'), b = accountDetailRoute('b');
      details.sync(a, first, 'first');
      details.open(b, second, 'second', controlled: true);
      expect(c.read(codesDetails).route, a);
      expect(c.read(codesDetails).workspace, same(first));
      details.sync(b, second, 'second');
      expect(c.read(codesDetails).route, b);
      expect(c.read(codesDetails).workspace, same(second));
      expect(c.read(codesDetails).owner, 'second');
    },
  );
}
