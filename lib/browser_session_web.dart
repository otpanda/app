import 'dart:convert';
import 'dart:js_interop';

import 'browser_session_contract.dart';
import 'recently_deleted.dart';
import 'native/native_phone_requester.dart' show NativePhoneRequest;
import 'extension_connect.dart';
import 'desktop_connect.dart';
import 'extension_popup.dart';
import 'google_link.dart';
import 'gmail_source.dart';
import 'recovery_contract.dart';
import 'profile_cache.dart';
import 'session_contract.dart';

@JS('OTPandaSession')
external _Session get _session;

extension type _Recovery(JSObject _) implements JSObject {
  external JSPromise<JSString> status();
  external JSPromise<JSString> change(
    JSString kind,
    JSString target,
    JSBoolean warningAccepted,
  );
  external JSPromise<JSString> cancelRequest(JSString requestId);
  external JSPromise<JSString> renamePasskey(JSString id, JSString? label);
  external JSPromise<JSAny?> start(JSString email);
  external JSPromise<JSNumber> verify(JSString email, JSString code);
  external JSPromise<JSAny?> sendCompletionCode(JSString email);
  external JSPromise<JSString> complete(JSString email, JSString code);
}

@JS('OTPandaPhoneRequester')
external _PhoneRequesterFactory? get _phoneFactory;

@JS('navigator.locks')
external JSObject? get _webLocks;

extension type _PhoneRequesterFactory(JSObject _) implements JSObject {
  external _PhoneRequester create();
}

extension type _PhoneRequester(JSObject _) implements JSObject {
  external JSPromise<JSObject> start();
  external JSPromise<JSAny?> complete();
  external JSFunction watch(JSFunction changed);
}

extension type _PhoneShown(JSObject _) implements JSObject {
  external JSString? get status;
  external JSString? get requestId;
  external JSString? get number;
  external JSNumber? get expiresAt;
  external JSString? get qr;
}

extension type _Session(JSObject _) implements JSObject {
  external JSPromise<JSAny?> phoneClaim(JSBoolean remember);
  external _Recovery? get recovery;
  external JSPromise<JSString?> importFile();
  external JSPromise<_ReadResponse> exportPost(
    JSString path,
    JSString body,
    JSNumber epoch,
  );
  external JSPromise<JSBoolean> exportDownload(
    JSString name,
    JSString text,
    JSNumber epoch,
  );
  external JSBoolean importAvailable();
  external JSNumber importEpoch();
  external JSPromise<_ReadResponse> importPost(
    JSString path,
    JSString body,
    JSNumber epoch,
  );
  external JSPromise<JSAny?> importJournal(
    JSString action,
    JSString expected,
    JSString record,
  );
  external JSPromise<JSString> importProve(JSString request, JSNumber epoch);
  external JSPromise<JSString> entryEdit(
    JSString kind,
    JSString entryId,
    JSString value, [
    JSBoolean? clear,
  ]);
  external JSPromise<JSString> entryBin();
  external JSPromise<JSString> entryRestore(JSString entryId);
  external JSPromise<JSString> rulesCapabilities();
  external JSPromise<JSString> readRules();
  external JSPromise<JSAny?> deleteRule(JSString ruleId);
  external JSPromise<JSString> rulePrepare(JSString target);
  external JSPromise<JSString> ruleConfirm();
  external JSPromise<JSString> ruleReconcile();
  external JSString ruleState();
  external void ruleDismiss();
  external JSPromise<JSString> assignmentPrepare(JSString target);
  external JSPromise<JSString> assignmentConfirm();
  external JSPromise<JSString> assignmentReconcile();
  external JSString assignmentState();
  external void assignmentDismiss();
  external JSPromise<JSAny?> get ready;
  external JSString status();
  external JSString authPendingAction();
  external JSString authFailure();
  external JSBoolean sharingAvailable();
  external JSNumber sharingEpoch();
  external JSPromise<_ReadResponse> sharingPost(
    JSString path,
    JSString body,
    JSNumber epoch,
  );
  external JSBoolean invitePending();
  external JSBoolean inviteAutoAccept();
  external JSBoolean inviteOpen(JSString token);
  external JSPromise<_ReadResponse> inviteAccept();
  external void inviteDismiss();
  external JSNumber view();
  external JSPromise<JSAny?> maintain();
  external JSNumber accessExpiresAt();
  external JSFunction realtimeSubscribe(JSFunction listener);
  external void setView(JSNumber view);
  external JSString email();
  external JSString pendingLabel();
  external JSFunction protectionWatch(JSFunction listener);
  external JSPromise<JSString> protectionContinue(JSString action);
  external JSPromise<JSString> security(
    JSString action,
    JSBoolean enabled,
    JSString pendingId,
  );
  external JSPromise<JSString> clientApproval(
    JSString action,
    JSString pendingId,
    JSString number,
  );
  external JSPromise<JSAny?> googleContinue(JSString action, JSString proof);
  external JSPromise<JSAny?> googleStart(JSBoolean remember);
  external JSPromise<JSAny?> waitForAuthNavigation();
  external JSPromise<JSString> connectGoogle();
  external JSString googleLinkResult();
  external JSString desktopIntent();
  external JSPromise<JSString> desktopConnect();
  external void desktopCancel();
  external JSString extensionIntent();
  external JSPromise<JSString> extensionConnect();
  external void extensionCancel();
  external JSFunction? get extensionPopup;
  external JSBoolean firstPasskeyAvailable();
  external JSPromise<JSAny?> firstPasskey();
  external JSPromise<JSAny?> addPasskey();
  external JSPromise<JSAny?> signupEmail(JSString email, JSString proof);
  external JSPromise<JSAny?> start(JSString mode);
  external JSPromise<JSAny?> passkey();
  external JSString profileRead(JSString ownerId, JSString sessionId);
  external void profileWrite(
    JSString ownerId,
    JSString sessionId,
    JSString email,
    JSString? picture,
    JSString? name,
  );
  external void profileClear();
  external JSBoolean profileRevoked();
  external void onProfileRevoked(JSFunction listener);
  external void clear();
  external void logout();
  external JSPromise<JSBoolean> logoutAndWait();
  external JSPromise<_ReadResponse> gmailSourceStatus();
  external JSPromise<JSAny?> connectGmail();
  external JSPromise<JSString> takeGmailResult();
  external JSPromise<JSString> disconnectGmail(
    JSString sourceId,
    JSString rules,
  );
  external JSPromise<JSString> addTotp(
    JSString label,
    JSString account,
    JSString secret, [
    JSString? catalogId,
  ]);
  external JSPromise<_ReadResponse> totpCode(JSString entryId);
  external JSPromise<_ReadResponse> totpBatch(
    JSString entries,
    JSNumber window,
    JSNumber from,
  );
  external JSPromise<_ReadResponse> read(JSString path);
  external JSPromise<_ReadResponse> organize(JSString method, JSString body);
  external JSPromise<_ReadResponse> copied(
    JSString entryId,
    JSNumber createdAt,
  );
}

extension type _ReadResponse(JSObject _) implements JSObject {
  external JSNumber? get retryAfterSeconds;
  external JSNumber get status;
  external JSString get body;
}

BrowserSessionBridge createBrowserSession() => _Browser();

class _Browser
    implements
        ConfirmedLogoutBridge,
        BrowserSessionBridge,
        WorkspaceVersionsBridge,
        BrowserImportBridge,
        SessionViewBridge,
        SessionContinuityBridge,
        RealtimeBridge,
        ProtectionWatchBridge,
        ClientApprovalBridge,
        AssignmentBridge,
        RuleBridge,
        EntryManagementBridge,
        EntryDeleteBridge,
        EntryRemovalBridge,
        EntryBinBridge,
        AuthEntryBridge,
        FirstPasskeyBridge,
        AdditionalPasskeyBridge,
        RecoveryBridge,
        PasskeyLabelBridge,
        ProfileCacheBridge,
        TotpManagementBridge,
        FutureTotpBatchBridge,
        GmailSourceBridge,
        GoogleLinkBridge,
        GoogleConnectBridge,
        AuthProgressBridge,
        ExtensionConnectBridge,
        DesktopConnectBridge,
        ExtensionPopupBridge,
        SharingInviteBridge,
        SharingManagementBridge,
        PhoneRequesterBridge {
  // Each call builds its own requester. The pending key, request and claim live
  // in the page's IndexedDB under one Web Lock, so instances share state.
  _PhoneRequester _phone() {
    final f = _phoneFactory;
    if (f == null || _webLocks == null) {
      throw StateError('Phone sign-in unavailable');
    }
    return f.create();
  }

  @override
  bool get phoneAvailable => _phoneFactory != null && _webLocks != null;

  static final _requestId = RegExp(r'^[A-Za-z0-9_-]{12}$'),
      _rendezvous = RegExp(r'^otpda_[A-Za-z0-9_-]{55}$');

  /// Rebuilds the shared request from the requester's shown object. The QR is
  /// the requester's own string; the rendezvous is read back out of it so the
  /// page encodes the identical payload.
  NativePhoneRequest? _shown(_PhoneShown v) {
    final id = v.requestId?.toDart, qr = v.qr?.toDart;
    final exp = v.expiresAt?.toDartInt;
    if (id == null || qr == null || exp == null || !_requestId.hasMatch(id)) {
      return null;
    }
    final q = jsonDecode(qr);
    if (q is! List ||
        q.length != 4 ||
        q[0] != 'otpanda-phone-signin' ||
        q[1] != 1 ||
        q[2] != id ||
        q[3] is! String ||
        !_rendezvous.hasMatch(q[3] as String)) {
      return null;
    }
    final number = v.number?.toDart;
    return NativePhoneRequest(
      id,
      q[3] as String,
      number != null && RegExp(r'^\d{6}$').hasMatch(number) ? number : null,
      exp,
    );
  }

  @override
  Future<NativePhoneRequest> phoneStart() async {
    final shown = _shown(_PhoneShown(await _phone().start().toDart));
    if (shown == null) throw StateError('Invalid phone sign-in response');
    return shown;
  }

  @override
  Future<void> phoneRestart() async {
    await _phone().complete().toDart;
  }

  @override
  void Function() phoneWatch(
    void Function(String status, NativePhoneRequest? request) changed,
  ) {
    final stop = _phone().watch(
      ((JSObject raw) {
        final v = _PhoneShown(raw);
        final status = v.status?.toDart;
        if (status == null ||
            ![
              'pending',
              'approved',
              'denied',
              'expired',
              'unavailable',
            ].contains(status)) {
          return;
        }
        try {
          changed(status, _shown(v));
        } catch (_) {
          changed('unavailable', null);
        }
      }).toJS,
    );
    return () => stop.callAsFunction();
  }

  @override
  Future<void> phoneClaim({bool remember = true}) async {
    await _session.phoneClaim(remember.toJS).toDart;
  }

  @override
  Future<SessionResponse> exportPost(
    String path,
    String body,
    int epoch,
  ) async {
    final r = await _session
        .exportPost(path.toJS, body.toJS, epoch.toJS)
        .toDart;
    return SessionResponse(r.status.toDartInt, r.body.toDart);
  }

  @override
  Future<bool> exportDownload(String name, String text, int epoch) async =>
      (await _session.exportDownload(name.toJS, text.toJS, epoch.toJS).toDart)
          .toDart;
  @override
  Future<String?> importFile() async =>
      (await _session.importFile().toDart)?.toDart;
  @override
  bool get importAvailable => _session.importAvailable().toDart;
  @override
  int get importEpoch => _session.importEpoch().toDartInt;
  @override
  Future<SessionResponse> importPost(
    String path,
    String body,
    int epoch,
  ) async {
    final r = await _session
        .importPost(path.toJS, body.toJS, epoch.toJS)
        .toDart;
    return SessionResponse(r.status.toDartInt, r.body.toDart);
  }

  @override
  Future<String?> importJournal(
    String action,
    String expected,
    String record,
  ) async {
    final r = await _session
        .importJournal(action.toJS, expected.toJS, record.toJS)
        .toDart;
    if (r == null) return null;
    final value = r.dartify();
    return value is String ? value : jsonEncode(value);
  }

  @override
  Future<String> importProve(String request, int epoch) async =>
      (await _session.importProve(request.toJS, epoch.toJS).toDart).toDart;
  @override
  bool get sharingAvailable => _session.sharingAvailable().toDart;
  @override
  int get sharingEpoch => _session.sharingEpoch().toDartInt;
  @override
  Future<SessionResponse> sharingPost(
    String path,
    Map<String, Object?> body,
    int epoch,
  ) async {
    final r = await _session
        .sharingPost(path.toJS, jsonEncode(body).toJS, epoch.toJS)
        .toDart;
    return SessionResponse(r.status.toDartInt, r.body.toDart);
  }

  @override
  bool get invitePending => _session.invitePending().toDart;
  @override
  bool get inviteAutoAccept => _session.inviteAutoAccept().toDart;
  @override
  bool openInvite(String token) => _session.inviteOpen(token.toJS).toDart;
  @override
  void dismissInvite() => _session.inviteDismiss();
  @override
  Future<SessionResponse> acceptPendingInvite() async {
    final r = await _session.inviteAccept().toDart;
    return SessionResponse(r.status.toDartInt, r.body.toDart);
  }

  @override
  bool get extensionPopup => _session.extensionPopup != null;
  @override
  String get desktopIntent => _session.desktopIntent().toDart;
  @override
  Future<String> connectDesktop() async =>
      (await _session.desktopConnect().toDart).toDart;
  @override
  void cancelDesktop() => _session.desktopCancel();
  @override
  String get extensionIntent => _session.extensionIntent().toDart;
  @override
  Future<String> connectExtension() async =>
      (await _session.extensionConnect().toDart).toDart;
  @override
  void cancelExtension() => _session.extensionCancel();
  @override
  bool get googleConnectAvailable => true;
  @override
  Future<String> connectGoogle() async =>
      (await _session.connectGoogle().toDart).toDart;
  @override
  String takeGoogleLinkResult() => _session.googleLinkResult().toDart;
  @override
  bool get googleDisconnectAvailable => recoveryAvailable;
  @override
  Future<void> disconnectGoogle() =>
      recoveryChange(const RecoveryChange(RecoveryKind.googleUnlink));

  @override
  Future<SessionResponse> gmailSourceStatus() async {
    final r = await _session.gmailSourceStatus().toDart;
    return SessionResponse(r.status.toDartInt, r.body.toDart);
  }

  @override
  Future<void> connectGmail() async {
    await _session.connectGmail().toDart;
  }

  @override
  Future<String> takeGmailResult() async =>
      (await _session.takeGmailResult().toDart).toDart;

  @override
  Future<GmailDisconnectResult> disconnectGmail(
    String id, {
    String rules = 'keep',
  }) async => GmailDisconnectResult.fromJson(
    (await _session.disconnectGmail(id.toJS, rules.toJS).toDart).toDart,
  );

  @override
  Future<String> addTotp(
    String label,
    String account,
    String secret, {
    String? catalogId,
  }) async =>
      (await (catalogId == null
                  ? _session.addTotp(label.toJS, account.toJS, secret.toJS)
                  : _session.addTotp(
                      label.toJS,
                      account.toJS,
                      secret.toJS,
                      catalogId.toJS,
                    ))
              .toDart)
          .toDart;
  @override
  String profileRead(String ownerId, String sessionId) =>
      _session.profileRead(ownerId.toJS, sessionId.toJS).toDart;
  @override
  void profileWrite(
    String ownerId,
    String sessionId,
    String email,
    String? picture, {
    String? name,
  }) => _session.profileWrite(
    ownerId.toJS,
    sessionId.toJS,
    email.toJS,
    picture?.toJS,
    name?.toJS,
  );
  @override
  void profileClear() => _session.profileClear();
  @override
  bool get profileRevoked => _session.profileRevoked().toDart;
  @override
  void onProfileRevoked(void Function() listener) =>
      _session.onProfileRevoked(listener.toJS);

  @override
  Future<SessionResponse> totpBatch(
    List<String> entryIds, {
    required int windowSeconds,
  }) => totpBatchFrom(entryIds, windowSeconds: windowSeconds, fromSeconds: 0);

  @override
  Future<SessionResponse> totpBatchFrom(
    List<String> entryIds, {
    required int windowSeconds,
    required int fromSeconds,
  }) async {
    final r = await _session
        .totpBatch(
          jsonEncode(entryIds).toJS,
          windowSeconds.toJS,
          fromSeconds.toJS,
        )
        .toDart;
    return SessionResponse(r.status.toDartInt, r.body.toDart);
  }

  @override
  Future<SessionResponse> totpCode(String entryId) async {
    final r = await _session.totpCode(entryId.toJS).toDart;
    return SessionResponse(r.status.toDartInt, r.body.toDart);
  }

  @override
  Future<void> maintain() async {
    await _session.maintain().toDart;
  }

  @override
  int get accessExpiresAt => _session.accessExpiresAt().toDartInt;
  @override
  void Function() realtimeSubscribe(void Function(String reason) listener) {
    try {
      final stop = _session.realtimeSubscribe(
        ((JSString reason) => listener(reason.toDart)).toJS,
      );
      return () => stop.callAsFunction();
    } catch (_) {
      // Older bootstrap without the realtime client: nothing to subscribe to.
      return () {};
    }
  }

  @override
  int get restoredView => _session.view().toDartInt;
  @override
  void setView(int view) => _session.setView(view.toJS);

  void _outcome(String v) {
    if (v == 'ok') return;
    throw v == 'refused'
        ? const RecoveryRefused()
        : const RecoveryOutcomeUnknown();
  }

  _Recovery get _rec =>
      _session.recovery ?? (throw StateError('Recovery unavailable'));
  @override
  bool get recoveryAvailable => _session.recovery != null;
  @override
  bool get enrolledClientApprovalAvailable => false;
  @override
  Future<RecoveryStatus> recoveryStatus() async =>
      RecoveryStatus.fromJson(jsonDecode((await _rec.status().toDart).toDart));
  @override
  Future<void> recoveryChange(RecoveryChange c) async {
    _outcome(
      (await _rec
              .change(
                c.kind.wire.toJS,
                (c.target ?? '').toJS,
                c.warningAccepted.toJS,
              )
              .toDart)
          .toDart,
    );
  }

  @override
  Future<void> renamePasskey(String credentialId, String? label) async {
    _outcome(
      (await _rec.renamePasskey(credentialId.toJS, label?.toJS).toDart).toDart,
    );
  }

  @override
  Future<void> recoveryCancelRequest(String requestId) async {
    _outcome((await _rec.cancelRequest(requestId.toJS).toDart).toDart);
  }

  @override
  Future<void> emailRecoveryStart(String email) async {
    await _rec.start(email.toJS).toDart;
  }

  @override
  Future<DateTime> emailRecoveryVerify(String email, String code) async {
    final at = (await _rec.verify(email.toJS, code.toJS).toDart).toDartInt;
    return DateTime.fromMillisecondsSinceEpoch(at);
  }

  @override
  Future<void> emailRecoverySendCompletionCode(String email) async {
    await _rec.sendCompletionCode(email.toJS).toDart;
  }

  @override
  Future<void> emailRecoveryComplete(String email, String code) async {
    _outcome((await _rec.complete(email.toJS, code.toJS).toDart).toDart);
  }

  @override
  Future<void> addPasskey() async {
    await _session.addPasskey().toDart;
  }

  @override
  bool get firstPasskeyAvailable => _session.firstPasskeyAvailable().toDart;
  @override
  Future<void> firstPasskey() async {
    await _session.firstPasskey().toDart;
  }

  @override
  Future<void> googleContinue(String action, [String proof = '']) async {
    await _session.googleContinue(action.toJS, proof.toJS).toDart;
  }

  @override
  Future<void> googleStart(bool remember) async {
    await _session.googleStart(remember.toJS).toDart;
    await _session.waitForAuthNavigation().toDart;
  }

  @override
  void Function() protectionWatch(void Function(String reason) listener) {
    try {
      final stop = _session.protectionWatch(
        ((JSString reason) => listener(reason.toDart)).toJS,
      );
      return () => stop.callAsFunction();
    } catch (_) {
      // Older bootstrap without the watcher: the manual button still works.
      return () {};
    }
  }

  @override
  Future<String> protectionContinue(String action) async =>
      (await _session.protectionContinue(action.toJS).toDart).toDart;
  @override
  Future<String> security(
    String action, [
    bool enabled = false,
    String pendingId = '',
  ]) async =>
      (await _session
              .security(action.toJS, enabled.toJS, pendingId.toJS)
              .toDart)
          .toDart;
  @override
  Future<String> clientApproval(
    String action, [
    String pendingId = '',
    String number = '',
  ]) async =>
      (await _session
              .clientApproval(action.toJS, pendingId.toJS, number.toJS)
              .toDart)
          .toDart;
  @override
  String get pendingLabel => _session.pendingLabel().toDart;
  @override
  String get email => _session.email().toDart;
  @override
  Future<void> signupEmail(String email, [String proof = '']) async {
    await _session.signupEmail(email.toJS, proof.toJS).toDart;
  }

  Future<void> _removeEntry(String kind, String entryId) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(entryId)) {
      throw ArgumentError('Invalid entry');
    }
    if ((await _session.entryEdit(kind.toJS, entryId.toJS, ''.toJS).toDart)
            .toDart !=
        'ok') {
      throw StateError('Not confirmed');
    }
  }

  @override
  Future<DeletedEntries> fetchDeletedEntries() async {
    final raw = (await _session.entryBin().toDart).toDart;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      throw StateError('Not available');
    }
    final entries = decoded is Map ? decoded['entries'] : null;
    if (entries is! List) throw StateError('Not available');
    // The browser has no local queue of its own: a failed read here really is a
    // failed read, so it throws instead of reporting an offline list.
    return DeletedEntries([
      for (final item in entries) ?DeletedEntry.fromJson(item),
    ]);
  }

  @override
  Future<void> restoreEntry(String entryId) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(entryId)) {
      throw ArgumentError('Invalid entry');
    }
    await _session.entryRestore(entryId.toJS).toDart;
  }

  @override
  Future<void> deleteEntry(String entryId) => _removeEntry('delete', entryId);
  @override
  Future<void> removeSharedEntry(String entryId) =>
      _removeEntry('remove', entryId);

  @override
  Future<void> renameEntry(String entryId, String label) async {
    if ((await _session
                .entryEdit('rename'.toJS, entryId.toJS, label.toJS)
                .toDart)
            .toDart !=
        'ok') {
      throw StateError('Not confirmed');
    }
  }

  @override
  Future<void> updateAccount(String entryId, String? account) async {
    if ((await _session
                .entryEdit(
                  'account'.toJS,
                  entryId.toJS,
                  (account ?? '').toJS,
                  (account == null).toJS,
                )
                .toDart)
            .toDart !=
        'ok') {
      throw StateError('Not confirmed');
    }
  }

  @override
  Future<String> rulesCapabilities() async =>
      (await _session.rulesCapabilities().toDart).toDart;
  @override
  Future<String> readRules() async =>
      (await _session.readRules().toDart).toDart;
  @override
  Future<void> deleteRule(String ruleId) async {
    await _session.deleteRule(ruleId.toJS).toDart;
  }

  @override
  Future<String> rulePrepare(String target) async =>
      (await _session.rulePrepare(target.toJS).toDart).toDart;
  @override
  Future<String> ruleConfirm() async =>
      (await _session.ruleConfirm().toDart).toDart;
  @override
  Future<String> ruleReconcile() async =>
      (await _session.ruleReconcile().toDart).toDart;
  @override
  String get ruleState => _session.ruleState().toDart;
  @override
  void ruleDismiss() => _session.ruleDismiss();
  @override
  Future<String> assignmentPrepare(String target) async =>
      (await _session.assignmentPrepare(target.toJS).toDart).toDart;
  @override
  Future<String> assignmentConfirm() async =>
      (await _session.assignmentConfirm().toDart).toDart;
  @override
  Future<String> assignmentReconcile() async =>
      (await _session.assignmentReconcile().toDart).toDart;
  @override
  String get assignmentState => _session.assignmentState().toDart;
  @override
  void assignmentDismiss() => _session.assignmentDismiss();
  @override
  Future<void> get ready async {
    await _session.ready.toDart;
  }

  @override
  String get status => _session.status().toDart;
  @override
  String get authPendingAction {
    try {
      return _session.authPendingAction().toDart;
    } catch (_) {
      return '';
    }
  }

  @override
  String get authFailure {
    try {
      return _session.authFailure().toDart;
    } catch (_) {
      return '';
    }
  }

  @override
  Future<void> start(String mode) async {
    await _session.start(mode.toJS).toDart;
    // Every non-restore start is an API navigation, not an in-place ceremony.
    if (mode != 'restore') await _session.waitForAuthNavigation().toDart;
  }

  @override
  Future<void> passkey() async {
    await _session.passkey().toDart;
  }

  @override
  void clear() => _session.clear();
  @override
  void logout() => _session.logout();
  @override
  bool get retainsLocalOnLogoutFailure => false;
  @override
  Future<bool> logoutAndWait() async =>
      (await _session.logoutAndWait().toDart).toDart;
  @override
  Future<SessionResponse> organize(String method, String body) async {
    final r = await _session.organize(method.toJS, body.toJS).toDart;
    return SessionResponse(r.status.toDartInt, r.body.toDart);
  }

  @override
  Future<SessionResponse> copied(String entryId, int createdAt) async {
    final r = await _session.copied(entryId.toJS, createdAt.toJS).toDart;
    return SessionResponse(r.status.toDartInt, r.body.toDart);
  }

  @override
  /// Which areas moved since the versions this device holds (app#725). The JS
  /// session allowlists the path and its query, so the string is built here and
  /// validated there.
  @override
  Future<SessionResponse> readVersions(WorkspaceAreaVersions held) => read(
    '/v1/manage/versions?${workspaceVersionsQuery(held)}',
  );

  @override
  Future<SessionResponse> read(String path) async {
    final response = await _session.read(path.toJS).toDart;
    return SessionResponse(
      response.status.toDartInt,
      response.body.toDart,
      retryAfterSeconds: response.retryAfterSeconds?.toDartInt,
    );
  }
}
