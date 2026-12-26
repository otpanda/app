import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../organization_contract.dart';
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

// Separate render inputs. Feedback never drives host routing or command state.
final accountHostRouteState = accountHost.select(
  (v) => (phase: v.phase, busy: v.busy),
);

typedef AccountOperationFeedback = ({String notice, bool error});

final accountOperationFeedback = accountHost.select(
  (v) => (notice: v.notice, error: v.error),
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

  void show({
    required bool open,
    SettingsCategory? category,
    bool passkeys = false,
  }) => state = (open: open, category: category, passkeys: passkeys);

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

/// The current render binding for identity-scoped children. Session and
/// transport commands continue to validate the original live host identity.
/// The binding is a local generation, not a session identifier.
typedef AccountIdentityView = ({int epoch, String? owner, int binding});

final accountIdentityPresentation = Provider<AccountIdentityView>(
  (ref) => throw StateError('Missing account identity source'),
);

/// Read/write availability at the browser host. Organization documents and
/// authoritative owner/admission checks remain in their existing adapters.
typedef AccountOrganizationView = ({
  bool ready,
  bool busy,
  bool tagWrite,
  bool tagCheck,
});

final accountOrganization = Provider<AccountOrganizationView>(
  (ref) => throw StateError('Missing account organization source'),
);

/// Scoped repaint input for changes to the account host's borrowed
/// organization. The access sample only compares notices. The render path
/// samples the live gates again, and commands never use this provider.
typedef AccountCachedOrganizationAccess = ({bool mayPresent, bool mayEdit});
typedef AccountOrganizationNoticeView = ({
  int revision,
  AccountCachedOrganizationAccess? cachedAccess,
});

final accountOrganizationNotice =
    NotifierProvider<AccountOrganizationNotice, AccountOrganizationNoticeView>(
      AccountOrganizationNotice.new,
    );

final class AccountOrganizationNotice
    extends Notifier<AccountOrganizationNoticeView> {
  @override
  AccountOrganizationNoticeView build() => (revision: 0, cachedAccess: null);

  void changed(AccountCachedOrganizationAccess? access) =>
      state = (revision: state.revision + 1, cachedAccess: access);

  void admission(AccountCachedOrganizationAccess? access) {
    if (access != state.cachedAccess) changed(access);
  }
}

/// The Codes shell borrows the chosen store for its existing read-only
/// projection. The host samples admission live; an eligible visual state is
/// never a grant to issue a command against the borrowed store.
typedef AccountCodesOrganizationInput = ({
  AccountOrganizationView activity,
  String phase,
  bool usesDevice,
  OrganizationStore online,
  OrganizationStore? cachedDisplay,
  bool cachedEditingAvailable,
});
typedef AccountCodesOrganizationView = ({
  OrganizationStore? displayed,
  bool editingDisabled,
  bool checkNeeded,
  bool canCheck,
});

final accountCodesOrganization = Provider.autoDispose
    .family<AccountCodesOrganizationView, AccountCodesOrganizationInput>((
      ref,
      input,
    ) {
      final activity = input.activity;
      final useOnline = activity.ready && !input.usesDevice;
      return (
        displayed: useOnline ? input.online : input.cachedDisplay,
        editingDisabled:
            activity.busy ||
            activity.tagWrite ||
            (!useOnline && !input.cachedEditingAvailable),
        checkNeeded: activity.tagCheck,
        canCheck:
            input.phase == 'restored' && !activity.busy && !activity.tagWrite,
      );
    });

final accountShareSelection =
    NotifierProvider<
      AccountShareSelection,
      ({Object scope, Set<String> entries})?
    >(AccountShareSelection.new);

final class AccountShareSelection
    extends Notifier<({Object scope, Set<String> entries})?> {
  @override
  ({Object scope, Set<String> entries})? build() => null;

  void select(Object scope, Set<String> ids) =>
      state = (scope: scope, entries: Set.unmodifiable(ids));
}
