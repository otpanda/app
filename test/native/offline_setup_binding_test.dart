import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/offline_setup_binding.dart';

/// The empty-account verification waits for the binding that proves the setup,
/// and still fails closed when that binding never arrives, goes stale, or the
/// attempt is superseded.
void main() {
  test(
    'an already valid binding settles without asking for another read',
    () async {
      var reads = 0;
      final settled = await OfflineSetupBinding(
        verified: () => true,
        observe: () async => reads++,
        current: () => true,
      ).settle();

      expect(settled, isTrue);
      expect(
        reads,
        0,
        reason: 'no extra read when the binding is already valid',
      );
    },
  );

  test('a binding that arrives after the read settles the setup', () async {
    var bound = false;
    var reads = 0;
    final settled = await OfflineSetupBinding(
      verified: () => bound,
      observe: () async {
        reads++;
        if (reads == 3) bound = true;
      },
      current: () => true,
      step: Duration.zero,
    ).settle();

    expect(settled, isTrue);
    expect(reads, 3);
  });

  test('a binding that never becomes valid fails closed', () async {
    var reads = 0;
    final settled = await OfflineSetupBinding(
      verified: () => false,
      observe: () async => reads++,
      current: () => true,
      attempts: 4,
      step: Duration.zero,
    ).settle();

    expect(settled, isFalse);
    expect(reads, 4, reason: 'bounded, so an unavailable binding ends closed');
  });

  test('a superseded attempt never waits or reads', () async {
    var reads = 0;
    final settled = await OfflineSetupBinding(
      verified: () => true,
      observe: () async => reads++,
      current: () => false,
      step: Duration.zero,
    ).settle();

    expect(settled, isFalse);
    expect(reads, 0);
  });

  test(
    'an attempt that stops being current during the wait fails closed',
    () async {
      var reads = 0;
      var current = true;
      final settled = await OfflineSetupBinding(
        verified: () => false,
        observe: () async {
          reads++;
          current = false;
        },
        current: () => current,
        attempts: 5,
        step: Duration.zero,
      ).settle();

      expect(settled, isFalse);
      expect(reads, 1);
    },
  );

  test('a binding that goes stale after verifying is not proof', () async {
    var current = true;
    final settled = await OfflineSetupBinding(
      verified: () {
        current = false;
        return true;
      },
      observe: () async {},
      current: () => current,
      step: Duration.zero,
    ).settle();

    expect(settled, isFalse, reason: 'verification without a current scope');
  });
}
