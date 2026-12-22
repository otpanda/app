import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../profile_cache.dart';

/// Presentation only. Persistent profile cache and validation stay with the
/// host and its existing sign-in fences.
typedef AccountProfileView = ({
  Map<String, dynamic>? overview,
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

  void overview(Map<String, dynamic>? value) => state = (
    overview: value == null ? null : Map.unmodifiable(value),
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
