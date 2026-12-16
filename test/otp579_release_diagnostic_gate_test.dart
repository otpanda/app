import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/local_readiness_release_gate.dart';

void main() {
  test('release card requires all four eligibility conditions', () {
    for (var flags = 0; flags < 16; flags++) {
      expect(
        allowsStatusOnlyReleaseDiagnostic(
          release: flags & 1 != 0,
          android: flags & 2 != 0,
          enabled: flags & 4 != 0,
          defaultOrigin: flags & 8 != 0,
        ),
        flags == 15,
        reason: 'flag mask $flags',
      );
    }
  });
}
