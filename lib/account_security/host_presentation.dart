import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../settings_hub.dart';

/// The host publishes its visible phase and operation feedback once. Settings
/// watches the same state used for the host's status/progress decisions.
typedef AccountHostView = ({
  String phase,
  bool busy,
  String notice,
  bool error,
});

final accountHost = NotifierProvider<AccountHost, AccountHostView>(
  AccountHost.new,
);

final class AccountHost extends Notifier<AccountHostView> {
  @override
  AccountHostView build() =>
      (phase: 'loading', busy: true, notice: '', error: true);

  void phase(String phase) => state = (
    phase: phase,
    busy: state.busy,
    notice: state.notice,
    error: state.error,
  );

  void busy(bool busy) => state = (
    phase: state.phase,
    busy: busy,
    notice: state.notice,
    error: state.error,
  );

  void notice(String notice) => state = (
    phase: state.phase,
    busy: state.busy,
    notice: notice,
    error: state.error,
  );

  void error(bool error) => state = (
    phase: state.phase,
    busy: state.busy,
    notice: state.notice,
    error: error,
  );
}

typedef AccountRouteView = ({
  bool open,
  SettingsCategory? category,
  bool passkeys,
});

final accountRoute = NotifierProvider<AccountRoute, AccountRouteView>(
  AccountRoute.new,
);

final class AccountRoute extends Notifier<AccountRouteView> {
  @override
  AccountRouteView build() => (open: false, category: null, passkeys: false);

  void open(bool open) =>
      state = (open: open, category: state.category, passkeys: state.passkeys);

  void category(SettingsCategory? category) =>
      state = (open: state.open, category: category, passkeys: state.passkeys);

  void passkeys(bool passkeys) =>
      state = (open: state.open, category: state.category, passkeys: passkeys);
}

typedef AccountOfflineReadinessView = ({bool? ready, String? owner});

final accountOfflineReadiness =
    NotifierProvider<AccountOfflineReadiness, AccountOfflineReadinessView>(
      AccountOfflineReadiness.new,
    );

final class AccountOfflineReadiness
    extends Notifier<AccountOfflineReadinessView> {
  @override
  AccountOfflineReadinessView build() => (ready: null, owner: null);

  void clear() => state = (ready: null, owner: null);
  void update(String owner, bool? ready) =>
      state = (ready: ready, owner: owner);
}
