import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/account_security/scoped_read.dart';

void main() {
  test(
    'changes during a read share the flight and discard the old result',
    () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final reads = <Completer<int>>[];
      final provider = NotifierProvider(
        () => ScopedAccountRead<int>(
          read: () {
            final next = Completer<int>();
            reads.add(next);
            return next.future;
          },
          current: () => true,
          cached: 0,
        ),
      );
      final published = <ScopedReadState<int>>[];
      c.listen(provider, (_, next) => published.add(next));
      final notifier = c.read(provider.notifier);
      final flight = notifier.refresh();
      expect(reads, hasLength(1));
      expect(c.read(provider), (value: 0, loading: true, failed: false));
      expect(identical(notifier.refresh(), flight), isTrue);
      expect(identical(notifier.refresh(), flight), isTrue);
      reads.first.complete(1);
      await Future<void>.delayed(Duration.zero);
      expect(reads, hasLength(2));
      expect(published.any((s) => s.value == 1), isFalse);
      reads.last.complete(2);
      await flight;
      expect(c.read(provider), (value: 2, loading: false, failed: false));
    },
  );

  test('finishing a detached read never publishes its response', () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final result = Completer<int>();
    var current = true;
    final provider = NotifierProvider(
      () => ScopedAccountRead<int>(
        read: () => result.future,
        current: () => current,
        cached: 0,
      ),
    );
    final flight = c.read(provider.notifier).refresh();
    current = false;
    result.complete(1);
    await flight;
    expect(c.read(provider).value, 0);
  });

  test(
    'a failed read never auto-retries or discards display-only data',
    () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      var reads = 0;
      final provider = NotifierProvider(
        () => ScopedAccountRead<int>(
          read: () async {
            reads++;
            throw StateError('unavailable');
          },
          current: () => true,
          cached: 0,
        ),
      );
      await c.read(provider.notifier).refresh();
      expect(reads, 1);
      expect(c.read(provider), (value: 0, loading: false, failed: true));
    },
  );
}
