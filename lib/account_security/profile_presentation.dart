import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../profile_cache.dart';

/// An accepted account read. Only typed fields cross into presentation.
typedef AccountOverview = ({
  String email,
  int passkeys,
  bool google,
  int recoveryDevices,
  String? name,
  String? picture,
});

AccountOverview? parseAccountOverview(Object? response) {
  if (response case {
    'email': final String email,
    'passkeys': final int passkeys,
    'google': final bool google,
    'recoveryDevices': final int recoveryDevices,
  }) {
    return (
      email: email,
      passkeys: passkeys,
      google: google,
      recoveryDevices: recoveryDevices,
      name: switch (response['name']) {
        final String value => value,
        _ => null,
      },
      picture: switch (response['picture']) {
        final String value => value,
        _ => null,
      },
    );
  }
  return null;
}

/// Presentation only. Cache writes and session fences remain with the host.
typedef AccountProfileView = ({
  AccountOverview? overview,
  CachedProfile? cached,
  bool loading,
  bool stale,
});

final settingsProfile = NotifierProvider<SettingsProfile, AccountProfileView>(
  SettingsProfile.new,
);

final class SettingsProfile extends Notifier<AccountProfileView> {
  @override
  AccountProfileView build() =>
      (overview: null, cached: null, loading: false, stale: false);

  void overview(AccountOverview? value) => state = (
    overview: value,
    cached: state.cached,
    loading: state.loading,
    stale: state.stale,
  );

  void cache(CachedProfile? value) => state = (
    overview: state.overview,
    cached: value,
    loading: state.loading,
    stale: state.stale,
  );

  void loading(bool value) => state = (
    overview: state.overview,
    cached: state.cached,
    loading: value,
    stale: state.stale,
  );

  void stale(bool value) => state = (
    overview: state.overview,
    cached: state.cached,
    loading: state.loading,
    stale: value,
  );
}

/// The host samples these safe capabilities; only the live command path may
/// act on the bridge. A projected button is not permission to run a command.
typedef SignInMethodCapabilities = ({
  bool firstPasskey,
  bool additionalPasskey,
  bool connectGoogle,
  bool disconnectGoogle,
});

typedef SignInMethodsView = ({
  bool loading,
  int? passkeyCount,
  bool googleConnected,
  bool hasPasskey,
  bool addPasskey,
  bool connectGoogle,
  bool disconnectGoogle,
  bool repeatGoogleSignIn,
});

final settingsSignInMethods = Provider.autoDispose
    .family<SignInMethodsView, SignInMethodCapabilities>((ref, capabilities) {
      final overview = ref.watch(settingsProfile.select((v) => v.overview));
      final count = overview?.passkeys;
      final google = overview?.google == true;
      return (
        loading: overview == null,
        passkeyCount: count,
        googleConnected: google,
        hasPasskey: count != null && count >= 1,
        addPasskey: count == 0
            ? capabilities.firstPasskey
            : count != null && count > 0 && capabilities.additionalPasskey,
        connectGoogle: capabilities.connectGoogle,
        disconnectGoogle: capabilities.disconnectGoogle,
        repeatGoogleSignIn: count == 0 && google && !capabilities.firstPasskey,
      );
    });
