import 'package:flutter_test/flutter_test.dart';

import 'package:otpanda_client/native/native_root_io.dart';

void main() {
  // A regular Android install mounts no offline workspace. The protected journal
  // path can only retire a mounted workspace registration and answers
  // unconfirmed without a single server call, so routing that install through it
  // left the user unable to sign out at all. It keeps the ordinary sign-out.
  test('an install with no offline workspace signs out the ordinary way', () {
    expect(
      usesProtectedSettingsSignOut(
        protectedLogoutActive: true,
        hasWorkspaceScope: false,
      ),
      isFalse,
    );
  });

  test('a mounted workspace uses the protected journal path', () {
    expect(
      usesProtectedSettingsSignOut(
        protectedLogoutActive: true,
        hasWorkspaceScope: true,
      ),
      isTrue,
    );
  });

  test('platforms without the protected path keep the ordinary flow', () {
    expect(
      usesProtectedSettingsSignOut(
        protectedLogoutActive: false,
        hasWorkspaceScope: true,
      ),
      isFalse,
    );
  });
}
