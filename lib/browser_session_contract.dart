import 'native/native_phone_requester.dart' show NativePhoneRequest;
import 'session_contract.dart';

abstract interface class BrowserSessionBridge {
  Future<void> get ready;
  String get status;
  Future<void> start(String mode);
  Future<void> passkey();
  void clear();
  void logout();
  Future<SessionResponse> read(String path);
  Future<SessionResponse> organize(String method, String body);
  Future<SessionResponse> copied(String entryId, int createdAt);
}

/// Asking which areas changed (app#725). Native and web implement it; a bridge
/// without it - the extension - falls back to the full read, so correctness
/// never depends on this endpoint existing.
abstract interface class WorkspaceVersionsBridge {
  Future<SessionResponse> readVersions(WorkspaceAreaVersions held);
}

/// Native-only successor staging. Every request attempt needs the original
/// Settings/host lease at the actual dispatch boundary, not just at the call.
abstract interface class SuccessorSnapshotReadBridge {
  Future<SessionResponse> readSuccessorSnapshot(
    String path,
    bool Function() canDispatch,
  );
}

/// Native organization writes ordinarily retry after authorization failure.
/// The Tags dialog cannot assume a late 401 means the write was refused.
abstract interface class SingleDispatchTagBridge {
  Future<SessionResponse> writeTagsOnce(String body);
}

/// Separate capability, not inferred from an ordinary signed-in bridge.
abstract interface class AssignmentBridge {
  Future<String> assignmentPrepare(String target);
  Future<String> assignmentConfirm();
  Future<String> assignmentReconcile();
  String get assignmentState;
  void assignmentDismiss();
}

/// Lasting sender rule actions, separate from one-code assignment.
abstract interface class RuleBridge {
  /// Raw JSON of GET /v1/manage/rules/capabilities. Throws on any failure or a
  /// session change while in flight. Parse with parseRulesCapability.
  Future<String> rulesCapabilities();
  Future<String> readRules();
  Future<void> deleteRule(String ruleId);
  Future<String> rulePrepare(String target);
  Future<String> ruleConfirm();
  Future<String> ruleReconcile();
  String get ruleState;
  void ruleDismiss();
}

/// App-owned email entry, separate from access/session authority.
abstract interface class AuthEntryBridge {
  String get email;
  Future<void> googleContinue(String action, [String proof = '']);
  Future<void> googleStart(bool remember);
  String get pendingLabel;
  Future<String> protectionContinue(String action);
  Future<String> security(
    String action, [
    bool enabled = false,
    String pendingId = '',
  ]);
  Future<void> signupEmail(String email, [String proof = '']);
}

abstract interface class FirstPasskeyBridge {
  bool get firstPasskeyAvailable;
  Future<void> firstPasskey();
}

abstract interface class AdditionalPasskeyBridge {
  Future<void> addPasskey();
}

/// Navigation identifiers only. No records, search, forms or proof state.
abstract interface class SessionViewBridge {
  int get restoredView;
  void setView(int view);
}

/// Renews only the current tab session; never supplies fresh security proof.
abstract interface class SessionContinuityBridge {
  Future<void> maintain();
  int get accessExpiresAt;
}

/// Content-free realtime hints. The listener receives a reason ('connect' after
/// every open, 'changed' on a server hint) and must only trigger an ordinary
/// authenticated refresh; hints carry no data. Returns an unsubscribe function.
/// Signed-in client as second factor for a new-device sign-in. status returns
/// JSON {pending:[{pendingId, expiresInMs, choices:[3 numbers]}]} for rows this
/// session may decide. approve returns 'approved' or 'denied' (wrong number
/// denies the attempt for good); deny returns 'denied'. Throws on refusal.
abstract interface class ClientApprovalBridge {
  Future<String> clientApproval(
    String action, [
    String pendingId = '',
    String number = '',
  ]);
}

abstract interface class RealtimeBridge {
  void Function() realtimeSubscribe(void Function(String reason) listener);
}

/// Content-free nudges for the waiting browser. The listener gets 'open',
/// 'changed' or 'closed' and must only re-read the pending status through
/// [AuthEntryBridge.protectionContinue]('check'); the nudge carries no data and
/// grants nothing. Returns a stop function. Separate from [AuthEntryBridge] so
/// existing implementations are unaffected.
abstract interface class ProtectionWatchBridge {
  void Function() protectionWatch(void Function(String reason) listener);
}

/// New TOTP creation never exposes stored seed material.
abstract interface class TotpManagementBridge {
  /// [catalogId] is the optional catalogue association chosen in the picker.
  /// It is left out of the request entirely when null (a custom entry).
  Future<String> addTotp(
    String label,
    String account,
    String secret, {
    String? catalogId,
  });
  Future<SessionResponse> totpCode(String entryId);
}

/// Owned-entry edits. A separate capability: a bridge without it shows no edit
/// controls. Implementations throw when the change is not confirmed. They
/// never retry on their own, because the server may have already committed it.
abstract interface class EntryManagementBridge {
  Future<void> renameEntry(String entryId, String label);
  Future<void> updateAccount(String entryId, String? account);
}

/// Separate on purpose: delete has its own adapter and is offered only when
/// the bridge implements it.
abstract interface class EntryRemovalBridge {
  Future<void> removeSharedEntry(String entryId);
}

abstract interface class EntryDeleteBridge {
  Future<void> deleteEntry(String entryId);
}

/// Optional: a bridge whose client can only sometimes create TOTP entries
/// (for example no passkey provider on this device). Shells hide the add
/// action instead of showing a dead button. Absent means always available.
abstract interface class TotpCreationCapability {
  bool get canAddTotp;
}

/// Private extra websites per entry, for the signed-in viewer only. A shared
/// recipient edits their own list, never the owner's. Replace semantics: read
/// first, send the whole list. Both throw when not confirmed and never retry.
abstract interface class EntryDomainsBridge {
  /// entryId -> exact HTTPS hosts. An entry with none is absent or empty.
  Future<Map<String, List<String>>> readEntryDomains();

  /// Replaces this viewer's list for one entry. Returns the normalized list
  /// that was sent.
  Future<List<String>> replaceEntryDomains(
    String entryId,
    List<String> domains,
  );
}

/// Memory-only generated-code batches. Never returns seeds.
abstract interface class TotpBatchBridge {
  Future<SessionResponse> totpBatch(
    List<String> entryIds, {
    required int windowSeconds,
  });
}

/// Optional bounded future-start extension. Old bridges remain current-only.
abstract interface class FutureTotpBatchBridge implements TotpBatchBridge {
  Future<SessionResponse> totpBatchFrom(
    List<String> entryIds, {
    required int windowSeconds,
    required int fromSeconds,
  });
}

/// Host holds a tab-only invite secret. It never crosses this interface.
abstract interface class SharingInviteBridge {
  bool get invitePending;
  bool get inviteAutoAccept;
  bool openInvite(String token);
  Future<SessionResponse> acceptPendingInvite();
  void dismissInvite();
}

/// Explicit host capability; epoch is an opaque retirement marker, never a bearer.
abstract interface class SharingManagementBridge {
  bool get sharingAvailable;
  int get sharingEpoch;
  Future<SessionResponse> sharingPost(
    String path,
    Map<String, Object?> body,
    int epoch,
  );
}

/// Browser transfer capability; bearer and IndexedDB remain in the JS host.
abstract interface class BrowserImportBridge {
  bool get importAvailable;
  int get importEpoch;
  Future<SessionResponse> importPost(String path, String body, int epoch);
  Future<String?> importJournal(String action, String expected, String record);
  Future<String> importProve(String request, int epoch);
  Future<String?> importFile();
  Future<SessionResponse> exportPost(String path, String body, int epoch);
  Future<bool> exportDownload(String name, String text, int epoch);
}

/// Presentation only. Never used as session or verification authority.
abstract interface class AuthProgressBridge {
  String get authPendingAction;
  String get authFailure;
}

/// Web phone sign-in requester. Separate capability: the page only offers the
/// button where the browser can keep the pending request durably (non-extractable
/// key in IndexedDB plus a Web Lock). Access never reaches Dart: [phoneClaim]
/// adopts the session inside the existing session consumer, then the caller
/// refreshes the root as for any other sign-in.
abstract interface class PhoneRequesterBridge {
  bool get phoneAvailable;
  Future<NativePhoneRequest> phoneStart();

  /// Discards the pending request so the next [phoneStart] begins a new one.
  Future<void> phoneRestart();
  void Function() phoneWatch(
    void Function(String status, NativePhoneRequest? request) changed,
  );
  Future<void> phoneClaim({bool remember = true});
}

/// Implemented by a bridge that keeps changes on the device until they reach
/// the server. Signing out discards them, so the sign-out screen warns first.
abstract interface class UnsyncedWorkBridge {
  /// How many changes or keys have not synced yet. Zero when nothing is waiting.
  int get unsyncedCount;
}

/// Browser logout can report local-only completion when server confirmation fails.
abstract interface class ConfirmedLogoutBridge {
  bool get retainsLocalOnLogoutFailure;
  Future<bool> logoutAndWait();
}

/// A native receipt separates remote confirmation from local completion.
/// The old workspace is never presented after a confirmed outcome.
enum ScopedSignOutResult {
  unconfirmed,
  confirmedWithoutLocalRetirement,
  confirmedRetirementInProgress,
  confirmedCleanupPending,
  complete,
}

/// One explicit Android Settings decision. The target is captured before the
/// count and carried through the dialog and exact positive receipt.
typedef SettingsDeviceSignOutTarget = ({
  int? pendingCount,
  bool Function() current,
  bool Function() mayPresentResult,
  Future<ScopedSignOutResult> Function() execute,
});

abstract interface class ScopedNativeSignOutBridge {
  bool get canUseProtectedSignOut;
  Future<ScopedSignOutResult> signOutWithProtectedReceipt();
}

/// Optional capability for clients that cannot always perform a passkey
/// step-up in a pending Google sign-in. The web bridge already supports it.
abstract interface class ProtectionPasskeyCapability {
  bool get protectionPasskeyAvailable;
}
