import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/native/native_app_lock.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_bridge.dart';
import 'package:otpanda_client/native/native_root_io.dart';
import 'package:otpanda_client/native/native_offline_enrollment.dart';
import 'package:otpanda_client/native/native_offline_setting.dart';
import 'package:otpanda_client/native/native_workspace_coordinator.dart';
import 'package:otpanda_client/native/native_session.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/offline_totp/durable_organization_outbox.dart';
import 'package:otpanda_client/offline_totp/durable_workspace_edits.dart';
import 'package:otpanda_client/offline_totp/encrypted_workspace_database.dart';
import 'package:otpanda_client/offline_totp/native_workspace_cache.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/pending_add_store.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/product_shell.dart';

class _Keys implements NativeKeystore {
  @override
  Future<Uint8List> signDer(Uint8List message, {bool pending = false}) async =>
      Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
  @override
  Future<bool> hasPendingKey() async => false;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Store implements NativeSecureStore {
  @override
  Future<String?> readDeviceId() async => 'DEV';
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Browser implements BrowserHandoff {
  @override
  Future<Uri?> run(Uri url) async => null;
}

class _Google implements GoogleIdTokenSource {
  @override
  bool get available => false;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}

class _FocusLockPlatform implements LocalLockPlatform {
  int checks = 0;
  bool hold = false;
  @override
  Future<bool> enabled() async => true;
  @override
  Future<void> setEnabled(bool value) async =>
      throw StateError('Unexpected setting write');
  @override
  Future<bool> verify() async {
    checks++;
    return !hold;
  }
}

void main() {
  setUpAll(() async {
    final font = FontLoader('Figtree')
      ..addFont(
        File('assets/fonts/Figtree-400.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      );
    await font.load();
    if (Platform.environment['OTPANDA_RECONNECT_SCREENSHOT'] != null) {
      final sdkRoot = Platform.environment['FLUTTER_ROOT'];
      final fonts = {
        'CodeMono': 'assets/fonts/CodeMono-Regular.ttf',
        if (sdkRoot != null)
          'MaterialIcons':
              '$sdkRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
      };
      for (final font in fonts.entries) {
        final loader = FontLoader(font.key)
          ..addFont(File(font.value).readAsBytes().then(ByteData.sublistView));
        await loader.load();
      }
    }
  });

  for (final action in [
    'codes',
    'warm-readiness-match',
    'warm-readiness-mismatch',
    'frequency-cached',
    'focus-inactive',
    'focus-exact-signout-worker',
    'focus-exact-signout-worker-timeout',
    'focus-exact-signout-worker-disposed-root',
    'focus-exact-signout-pending-new-root',
    'focus-refocus-connected',
    'focus-refocus-held-rollover',
    'focus-refocus-held-rollover-late',
    'focus-refocus-held-rollover-repeated',
    'focus-refocus-held-rollover-revoked',
    'binding-after-enrollment',
    'binding-after-enrollment-workspace-transport',
    'binding-after-enrollment-route-scope',
    'binding-after-enrollment-stale-local-proof',
    'binding-after-enrollment-stale-local-proof-denied',
    'binding-after-enrollment-refused',
    'binding-after-enrollment-late-catalog',
    'binding-after-enrollment-scope-retires',
    'binding-after-enrollment-session-retires',
    'focus-background',
    'focus-phone-locked-offline-rollover',
    'focus-app-unlock-offline-rollover',
    'focus-copy',
    'focus-local-edit',
    'focus-offline-tags-remount',
    'focus-offline-tags-reconnect',
    'focus-reconnect-codes-warm',
    'reconnect-codes-cold',
    'reconnect-codes-cold-auto',
    'reconnect-codes-cold-auto-eager',
    'reconnect-codes-cold-auto-fresh',
    'reconnect-codes-cold-auto-mismatch',
    'reconnect-codes-cold-auto-staged-key-loss',
    'reconnect-codes-cold-auto-unsettled-storage',
    'reconnect-codes-cold-auto-late-staged-key-loss',
    'reconnect-codes-cold-auto-timeout',
    'reconnect-codes-cold-auto-lost-focus',
    'reconnect-codes-cold-auto-retired-during-preparation',
    'focus-offline-tags-reconnect-lost-reply',
    'focus-local-read',
    'focus-biometric-grace',
    'disconnect',
    'online-off-retired-available',
    'online-off-retired-unavailable',
    'online-off-retired-overlap',
    'online-off-retired-overlap-denied',
    'online-off-retired-overlap-success',
    'online-off-retired-overlap-backgrounded',
    'online-off-retired-overlap-retired-session',
    'disconnect-catalog-unavailable',
    'disconnect-remount-unavailable',
    'off',
    'legacy',
    'mismatch',
    'keep',
    'discard',
    'stale',
    'report',
    'keep-restart',
    'discard-restart',
    'discard-live',
    'reenable',
    'reenable-ready-catalog',
    'reenable-ready-catalog-revoked',
    'reenable-ready-catalog-foreground-lost',
    'auto-keep',
    'auto-reenable',
    'auto-mismatched-registration',
    'auto-missing-workspace-key',
  ]) {
    testWidgets('cold offline root, admitted synthetic workspace: $action', (
      t,
    ) async {
      const owner = 'synthetic-owner';
      const install = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
      const entry = 'synthetic-entry';
      final heldSignOut = action.startsWith('focus-exact-signout-worker');
      final timedOutSignOut = action.endsWith('worker-timeout');
      final disposeDuringSignOut = action.endsWith('worker-disposed-root');
      final pendingBoot = action.endsWith('pending-new-root');
      var nativePending = pendingBoot;
      final nativeWorker = Completer<String>();
      var signOutWorkerCalls = 0, signOutCaptures = 0, logoutPosts = 0;
      var nativeFinishes = 0;
      var cleanupRetries = 0, statusSweeps = 0;
      var didRenew = false, trySuccessor = false;
      final cachedOrder = action == 'frequency-cached';
      final lateBinding = action.startsWith('binding-after-enrollment');
      final workspaceTransport = action.endsWith('-workspace-transport');
      final routeScope = action.endsWith('-route-scope');
      var failWorkspaceRead = false, watchLockedReads = false;
      final lockedWorkspaceReads = <String>[];
      final staleLocalProof = action.contains('-stale-local-proof');
      final postBindDenied = action.endsWith('-local-proof-denied');
      final staleOffBinding = Completer<void>();
      var staleOffBindingReads = 0;
      final refuseBinding = action.endsWith('-refused');
      final lateCatalog = action.endsWith('-late-catalog');
      final dropScope = action.endsWith('-scope-retires');
      final dropSession = action.endsWith('-session-retires');
      final holdBinding = dropScope || dropSession;
      final bindingReply = Completer<void>();
      var bindingReadsHeld = 0, recoveryCalls = 0;
      var retiredBindingSession = false;
      final focus = action.startsWith('focus-') || lateBinding;
      final reconnectTags = action.startsWith('focus-offline-tags-reconnect');
      final reconnectCodes = action.contains('reconnect-codes');
      final autoReconnect = action.contains('-cold-auto');
      final eagerOwner = action.endsWith('-eager');
      final freshCold = action.endsWith('-auto-fresh');
      final coldMismatch = action.endsWith('-auto-mismatch');
      final coldTimeout = action.endsWith('-auto-timeout');
      final coldLostFocus = action.endsWith('-auto-lost-focus');
      final coldRetired = action.endsWith('-auto-retired-during-preparation');
      final unsettledStorage = action.endsWith('-unsettled-storage');
      final stagedKeyLoss = action.endsWith('-staged-key-loss');
      final lateStagedKeyLoss = action.endsWith('-late-staged-key-loss');
      final stagedGenerationGate = lateStagedKeyLoss ? Completer<void>() : null;
      final refusedCold =
          coldMismatch ||
          coldTimeout ||
          coldLostFocus ||
          coldRetired ||
          stagedKeyLoss ||
          unsettledStorage;
      final coldBindingGate = coldTimeout || coldLostFocus || coldRetired
          ? Completer<void>()
          : null;
      var coldBindingReads = 0;
      var stagedGenerations = 0,
          stagedLossReceiptReads = 0,
          stagedCatalogReads = 0;
      final networkFixture = focus || reconnectCodes;
      Completer<void>? reconnectRenewal, reconnectSessionCheck;
      var reconnectRenewals = 0, reconnectSessionChecks = 0;
      final onlineRefocus = action == 'focus-refocus-connected';
      final refocusRollover = action.startsWith('focus-refocus-held-rollover');
      final repeatRefocus = action.endsWith('held-rollover-repeated');
      final revokeRefocus = action.endsWith('held-rollover-revoked');
      final lateRefocusRollover =
          repeatRefocus || action.endsWith('held-rollover-late');
      Completer<void>? refocusSessionCheck;
      var refocusSessionChecks = 0;
      final loseTagReply = action.endsWith('-lost-reply');
      var bindingCalls = 0;
      var checkedBinding = false;
      final lockedRollover = action.endsWith('-offline-rollover');
      final lockingFocus =
          action == 'focus-biometric-grace' ||
          action == 'focus-app-unlock-offline-rollover';
      var steadyClock = DateTime.now().millisecondsSinceEpoch;
      if (reconnectCodes || lateCatalog) {
        // Start outside the precompute window. The late-catalog case expects
        // its first new period to be generated offline, not precomputed online.
        steadyClock = steadyClock ~/ 30000 * 30000 + 5000;
      }
      if (onlineRefocus || refocusRollover) {
        steadyClock = steadyClock ~/ 30000 * 30000 + 2000;
      }
      final generatedSeconds = <int>[];
      var rolloverFloor = 9007199254740991;
      final lockPlatform = _FocusLockPlatform();
      var lockTime = Duration.zero;
      final lock = lockingFocus || routeScope
          ? LocalLockController(
              lockPlatform,
              monotonic: () => lockTime,
              wallClock: () => DateTime.utc(2026, 1, 1).add(lockTime),
            )
          : null;
      const second = 'other-focus-item';
      final pinnedDocument = <String, Object?>{
        'revision': 1,
        'tags': <Object?>[],
        'entries': [
          {'entryId': entry, 'pinned': true, 'tagIds': <Object?>[]},
        ],
        'ranking': [
          {'entryId': second, 'score': 50},
        ],
      };
      final dir = Directory.systemTemp.createTempSync('otpanda-offline-root-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/workspace.db';
      Uint8List key() => Uint8List.fromList(List.filled(32, 19));
      final db = EncryptedWorkspaceDatabase.open(
        path: path,
        key: key(),
        owner: owner,
        install: install,
        epoch: 0,
        allowCreate: true,
      );
      final snapshot = NativeWorkspaceSnapshot(
        ownerId: owner,
        installId: install,
        epoch: 0,
        savedAtMs: DateTime.now().millisecondsSinceEpoch,
        entries: [
          const ManagedEntry(entry, 'Synthetic service', '', true, true),
          if (cachedOrder)
            const ManagedEntry('ranked', 'Frequent service', '', true, true),
          if (focus && !lateCatalog && !staleLocalProof && !refocusRollover)
            const ManagedEntry(second, 'Alphabetical other', '', true, true),
        ],
        codes: const [],
        sources: const [],
        unassigned: const [],
      );
      final cache = NativeWorkspaceCache(db)..save(snapshot);
      if (cachedOrder) cache.saveCodesFrequency({'ranked': 19});
      if (focus) {
        db.transaction(
          () => db.put('syncState', 'bootstrap', {
            'revision': 1,
            'incarnations': {entry: 'focus-pinned', second: 'focus-other'},
          }),
        );
        DurableOrganizationOutbox(db).refreshBaseline(
          revision: 1,
          document: {
            'tags': pinnedDocument['tags'],
            'entries': pinnedDocument['entries'],
          },
          owned: {entry, second},
          incarnations: {entry: 'focus-pinned', second: 'focus-other'},
        );
      }
      final warmReadiness = action.startsWith('warm-readiness-');
      final disconnect = action.startsWith('disconnect');
      final onlineOff = action.startsWith('online-off-');
      final overlappedOff = action.startsWith('online-off-retired-overlap');
      final olderAdmissionSucceeds = action.endsWith('-overlap-success');
      final backgroundedDuringOff = action.endsWith('-backgrounded');
      final sessionRetiresAfterOff = action.endsWith('-retired-session');
      final retiredAvailable =
          action == 'online-off-retired-available' ||
          action == 'online-off-retired-overlap' ||
          olderAdmissionSucceeds ||
          backgroundedDuringOff ||
          sessionRetiresAfterOff;
      final olderAdmission = Completer<void>();
      var holdOlderAdmission = false;
      var heldAdmissions = 0;

      final allowReport = Completer<void>();
      bool reportAccepted = false;
      int recoveryReads = 0, retiredReads = 0;
      final automatic = action.startsWith('auto-');
      final wrongRegistration = action == 'auto-mismatched-registration';
      final noWrappingKey = action == 'auto-missing-workspace-key';
      final reenableReadyCatalog = action.startsWith('reenable-ready-catalog');
      final revokeSuccessorBinding = action == 'reenable-ready-catalog-revoked';
      final backgroundSuccessorRead =
          action == 'reenable-ready-catalog-foreground-lost';
      final heldSuccessorEntries = Completer<void>();
      var rejectedSuccessorProofs = 0;
      final reenabling =
          action == 'reenable' ||
          action == 'auto-reenable' ||
          reenableReadyCatalog;
      // His phone races a routine pull against the manual enable: the app pulls
      // on every open, so a pull is often in flight when he taps the switch.
      // Hold the first pull-only request until the tap has happened, then let
      // it finish, so the test reproduces that order deterministically.
      final routinePullGate = Completer<void>();
      var routinePullHeld = false, tapDone = false, sawSetupDialog = false;
      var freshEntries = 0, freshCatalogReads = 0;
      final keepOnReconnect = action == 'keep-restart' || action == 'auto-keep';
      final liveRecovery = action == 'discard-live';
      final fullQueue =
          keepOnReconnect || action == 'discard-restart' || liveRecovery;
      const incarnation = 'fixture-incarnation';
      const textOp = 'fixture-text-operation';
      const tagOp = 'fixture-tag-operation';
      if (fullQueue) {
        db.transaction(
          () => db.put('syncState', 'bootstrap', {
            'revision': 1,
            'incarnations': {entry: incarnation},
          }),
        );
        DurableWorkspaceEdits(db).applyLocal(snapshot, [
          WorkspaceEdit(
            ownerId: owner,
            entryId: entry,
            incarnation: incarnation,
            field: 'label',
            value: 'Pending label',
            stamp: EditStamp(10, install, textOp),
          ),
        ]);
        DurableOrganizationOutbox(db).applyDraft(
          expected: const {'tags': [], 'entries': []},
          draft: const {
            'tags': [
              {'id': 'fixture-tag', 'label': 'Pending tag'},
            ],
            'entries': [],
          },
          owned: const {entry},
          incarnations: const {entry: incarnation},
          draftIncarnations: const {entry: incarnation},
          stamp: () => EditStamp(11, install, tagOp),
        );
      }
      final hasPending = {
        'keep',
        'discard',
        'keep-restart',
        'discard-restart',
        'discard-live',
        'reenable',
        if (reenableReadyCatalog) action,
        'auto-keep',
        'auto-reenable',
        'auto-mismatched-registration',
        'auto-missing-workspace-key',
      }.contains(action);
      if (hasPending) {
        PendingAddStore(db).addBatch([
          PendingAdd.fromAccount(
            OtpAccount(
              issuer: 'Fixture',
              accountName: 'Pending',
              secret: Uint8List.fromList(List.filled(20, 5)),
            ),
            localId: 'local-fixturefixturefixture',
            batchNonce: 'v2:BBBBBBBBBBBBBBBBBBBBBB',
            admissionId: 'AAAAAAAAAAAAAAAAAAAAAA',
            createdAtMs: 10,
          ),
        ]);
      }
      db.close();

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      void native(String name, Future<Object?> Function(MethodCall) handler) {
        final channel = MethodChannel('app.otpanda/$name');
        messenger.setMockMethodCallHandler(channel, handler);
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }

      for (final name in ['google', 'native', 'app-lock']) {
        native(name, (_) async => false);
      }
      if (heldSignOut || pendingBoot) {
        native(
          'native',
          (call) async => switch (call.method) {
            'nativeSignOutPending' => nativePending,
            'beginExactNativeSignOut' => () {
              expectSync(call.arguments['ticket'], 'original-ticket');
              nativePending = true;
              return true;
            }(),
            'finishExactNativeSignOut' => () {
              expectSync(call.arguments['ticket'], 'original-ticket');
              nativeFinishes++;
              if (!nativeWorker.isCompleted) return false;
              nativePending = false;
              return true;
            }(),
            'captureRegistrationForSignOut' => () {
              expectSync(call.arguments['device'], 'DEV');
              signOutCaptures++;
              return 'original-ticket';
            }(),
            'isSignOutRegistrationCurrent' =>
              call.arguments['ticket'] == 'original-ticket',
            'retireRegistrationAfterReceipt' => await () async {
              expectSync(call.arguments['ticket'], 'original-ticket');
              expectSync(logoutPosts, 1);
              signOutWorkerCalls++;
              return nativeWorker.future;
            }(),
            _ => false,
          },
        );
      }
      var prompted = 0, published = false, manuallyEnabled = false;
      String? successorPhase;
      final steps = <String>[];
      final seedPublic = Uint8List.fromList([4, ...List.filled(64, 1)]);
      const nextKey = 'cccccccccccccccccccccccccccccccc';
      final stepToken = 'otpda_${'T' * 55}';
      final enrollToken = 'otpda_${'E' * 55}';
      native('passkey', (call) async {
        if (!reenabling && !lateBinding) return false;
        if (call.method == 'available') return true;
        expectSync(call.method, 'get');
        prompted++;
        steps.add('passkey');
        return jsonEncode({
          'id': 'fixture',
          'rawId': 'fixture',
          'type': 'public-key',
          'response': {
            'clientDataJSON': 'fixture',
            'authenticatorData': 'fixture',
            'signature': 'fixture',
          },
        });
      });
      var otherWorkspace = false,
          cleared = false,
          stale = false,
          simulateLoss = false;
      Completer<void>? heldDiscovery;
      var heldDiscoveries = 0;
      var readNegativeCatalog = 0;
      var verifiedCatalogMissing = lateCatalog, unreadableCatalog = false;
      var unreadableCatalogReads = 0;
      final bound =
          action == 'off' ||
          disconnect ||
          onlineOff ||
          networkFixture ||
          hasPending ||
          action == 'stale' ||
          action == 'report';
      var online = disconnect || onlineOff || focus,
          queuedReport = false,
          liveOrganization = false;
      final overlapReport = Completer<SessionResponse>();
      final restart = fullQueue || reenabling || automatic;
      final acknowledged = <Object?>[],
          sent = <Object?>[],
          uploaded = <Object?>[];
      final deliveredMetadata = <String>{};
      final deliveredTagEdits = <Map<String, Object?>>[];
      String? remoteTagId, remoteTagLabel;
      var remoteMembership = false, remotePinned = true, holdTagReplay = false;
      var organizationPuts = 0;
      Map<String, Object?>? lostCreate;
      final notice = {
        'keyId': 'a' * 32,
        'installId': install,
        'generation': 1,
        'signature': 'A' * 86,
      };
      final erases = <Object?>[];
      Map<String, Object?> scope([int epoch = 0]) => {
        'owner': owner,
        'install': install,
        'epoch': epoch,
        'namespace': 'fixture',
        'path': otherWorkspace ? '$path.other' : path,
      };
      native(
        'workspace-admission',
        (call) async => switch (call.method) {
          'captureOrdinarySignOutSelection' when heldSignOut => () {
            expectSync(call.arguments, {
              'ticket': 'original-ticket',
              'owner': owner,
              'scope': {'install': install, 'epoch': 0, 'namespace': 'fixture'},
            });
            return true;
          }(),
          'automaticRecovery'
              when automatic &&
                  online &&
                  cleared &&
                  !published &&
                  call.arguments['sessionId'] == 'b' * 64 =>
            {'scope': scope(), 'reason': 'key_lost'},
          'automaticRecovery' when wrongRegistration && online && cleared =>
            throw PlatformException(code: 'SESSION_MISMATCH'),
          'automaticRecovery' => () {
            recoveryCalls++;
            return null;
          }(),
          'prepareAutomaticRecovery'
              when automatic &&
                  successorPhase == 'confirmed' &&
                  !published &&
                  call.arguments['sessionId'] == 'b' * 64 &&
                  call.arguments['next'] == 1 =>
            {'scope': scope(), 'reason': 'key_lost'},
          'finishAutomaticRecovery'
              when automatic &&
                  successorPhase == 'confirmed' &&
                  call.arguments['sessionId'] == 'b' * 64 &&
                  call.arguments['previous'] == 0 &&
                  call.arguments['next'] == 1 &&
                  call.arguments['reason'] == 'key_lost' =>
            () {
              steps.add('publish');
              published = true;
              return {'scope': scope(1)};
            }(),
          'prepareRollover'
              when reenabling &&
                  !automatic &&
                  successorPhase == 'confirmed' &&
                  !published &&
                  call.arguments['sessionId'] == 'b' * 64 &&
                  call.arguments['next'] == 1 =>
            {'scope': scope(), 'queue': 'keep'},
          'finishRollover'
              when reenabling &&
                  !automatic &&
                  successorPhase == 'confirmed' &&
                  call.arguments['sessionId'] == 'b' * 64 &&
                  call.arguments['previous'] == 0 &&
                  call.arguments['next'] == 1 =>
            () {
              steps.add('publish');
              published = true;
              return {'scope': scope(1)};
            }(),
          'requireBoundSession'
              when published && revokeSuccessorBinding && freshEntries != 0 =>
            () {
              rejectedSuccessorProofs++;
              throw PlatformException(code: 'SESSION_MISMATCH');
            }(),
          'requireBoundSession' when published => {'scope': scope(1)},
          'discover' when published => {
            'status': 'ready',
            'createAllowed': false,
            'reason': null,
            'scope': scope(1),
          },
          'discover' when cleared => {
            'status': 'unavailable',
            'createAllowed': false,
            'reason': 'DISABLED',
            'scope': null,
          },
          'retiredForUpload' when onlineOff && online && cleared => () {
            retiredReads++;
            return retiredAvailable
                ? {'scope': scope(), 'queue': 'keep'}
                : null;
          }(),
          'retiredForUpload' when !automatic && restart && online && cleared =>
            {
              'scope': scope(),
              'queue': action.startsWith('discard') ? 'discard' : 'keep',
            },
          'discover' => await () async {
            final gate = heldDiscovery;
            if (gate != null) {
              heldDiscoveries++;
              await gate.future;
            }
            return {
              'status': 'ready',
              'createAllowed': false,
              'reason': null,
              'scope': scope(),
            };
          }(),
          'admit' when disconnect || onlineOff || networkFixture => {
            'scope': scope(),
            'createAllowed': false,
          },
          'confirm' when disconnect || onlineOff || networkFixture => {
            'scope': scope(),
          },
          'bindSession' when lateBinding => () {
            bindingCalls++;
            if (successorPhase != 'confirmed' || refuseBinding) {
              throw PlatformException(code: 'SESSION_MISMATCH');
            }
            expectSync(call.arguments, {
              'owner': owner,
              'epoch': 0,
              'sessionId': 'b' * 64,
            });
            checkedBinding = true;
            return {'scope': scope()};
          }(),
          'requireBoundSession' when staleLocalProof && !checkedBinding =>
            await () async {
              staleOffBindingReads++;
              await staleOffBinding.future;
              // This check observed the old journal before binding finished.
              throw PlatformException(code: 'SESSION_MISMATCH');
            }(),
          'requireBoundSession' when postBindDenied && checkedBinding =>
            throw PlatformException(code: 'SESSION_MISMATCH'),
          'requireBoundSession' when lateBinding && !checkedBinding =>
            throw PlatformException(code: 'SESSION_MISMATCH'),
          'requireRenewalBinding'
              when reconnectCodes && !focus && bound && !cleared =>
            await () async {
              expectSync(call.arguments, {
                'owner': owner,
                'install': install,
                'epoch': 0,
                'device': 'DEV',
              });
              coldBindingReads++;
              if (coldBindingReads == 1 && coldBindingGate != null) {
                await coldBindingGate.future;
              }
              if (coldMismatch && coldBindingReads == 2) {
                throw PlatformException(code: 'SESSION_MISMATCH');
              }
              return {'scope': scope()};
            }(),
          'requireBoundSession' when bound && !cleared => {'scope': scope()},
          'requireBoundSession' when action == 'mismatch' => {
            'scope': {...scope(), 'owner': 'different-owner'},
          },
          _ => throw PlatformException(code: 'SESSION_MISMATCH'),
        },
      );
      native('wrapping-key', (call) async {
        if (call.method != 'wrappingKeyRead') {
          fail('Unexpected wrapping-key mutation');
        }
        if (noWrappingKey && cleared) return null;
        return {'key': key()};
      });
      var nativeGenerations = 0;
      Completer<void>? heldGeneration, heldCatalog;
      var heldCatalogReads = 0;
      native('seed-custody', (call) async {
        switch (call.method) {
          case 'syncRetryPending' when pendingBoot:
            cleanupRetries++;
            return {
              'keyDeletesPending': 0,
              'purgesOwed': 0,
              'unreadableOwners': 0,
            };
          case 'syncDiscoverOwners' when pendingBoot:
            statusSweeps++;
            return {'owners': [], 'unreadable': 0, 'complete': true};
          case 'syncInstallIdGet':
            return {'installId': install};
          case 'readOwnerState':
            return {
              'enabled': !cleared || manuallyEnabled,
              'epoch': cleared ? 1 : 0,
            };
          case 'enableOwner' when reenabling:
            expectSync(call.arguments, {'owner': owner, 'epoch': 1});
            manuallyEnabled = true;
            steps.add('enable');
            return null;
          case 'syncPermitsAutomaticEnrollment' when lateBinding:
            return true;
          case 'syncPrepareEnrollment' when reenabling || lateBinding:
            expectSync(call.arguments, {
              'owner': owner,
              'installId': install,
              'generation': 1,
            });
            successorPhase = 'prepared';
            return {
              'keyId': nextKey,
              'publicKey': seedPublic,
              'generation': 1,
              'installId': install,
            };
          case 'syncSignEnrollProof' when reenabling || lateBinding:
            expectSync(prompted, 1);
            successorPhase = 'signed';
            return 'A' * 86;
          case 'syncConfirmEnrollment' when reenabling || lateBinding:
            expectSync(call.arguments, {
              'owner': owner,
              'keyId': nextKey,
              'actionDigest': 'c' * 64,
            });
            expectSync(successorPhase, 'signed');
            successorPhase = 'confirmed';
            steps.add('confirm');
            return true;
          case 'syncEnrollmentJournal':
            return cleared || lateBinding
                ? (successorPhase == null
                      ? null
                      : {
                          'keyId': nextKey,
                          'publicKey': seedPublic,
                          'generation': 1,
                          'installId': install,
                          'phase': successorPhase,
                          'actionDigest': successorPhase == 'prepared'
                              ? null
                              : 'c' * 64,
                        })
                : {
                    'keyId': (stale ? 'b' : 'a') * 32,
                    'publicKey': Uint8List.fromList([4, ...List.filled(64, 1)]),
                    'generation': 1,
                    'installId': install,
                    'phase': 'confirmed',
                    'actionDigest': 'b' * 64,
                  };
          case 'syncNativeLossReceipt' when stagedKeyLoss:
            stagedLossReceiptReads++;
            return null;
          case 'syncNativeLossReceipt' when automatic && cleared:
            return {'through': 0, 'denied': true, 'complete': true};
          case 'syncDisableNotices':
            expectSync(call.arguments, {'owner': owner});
            return {
              'notices': [if (queuedReport) notice],
            };
          case 'syncAcknowledgeDisabled':
            acknowledged.add(call.arguments);
            queuedReport = false;
            return true;
          case 'syncDisableBound':
            erases.add(call.arguments);
            queuedReport = action == 'report' || reenabling || onlineOff;
            cleared = true;
            if (action == 'discard-restart' || liveRecovery) {
              throw PlatformException(code: 'INTERRUPTED_FIXTURE');
            }
            return {
              'seedsPurged': true,
              'keyDeleted': true,
              'epoch': 1,
              'retiredThrough': 0,
            };
          case 'readCatalog' when reenableReadyCatalog && cleared && published:
            freshCatalogReads++;
            return {
              'enabled': true,
              'epoch': 1,
              'pendingPurge': [],
              'entries': [
                {
                  'entry': entry,
                  'seedVersion': 1,
                  'epoch': 1,
                  'algorithm': 'sha1',
                  'digits': 6,
                  'periodSeconds': 30,
                  'protection': 'fixture',
                  'floor': 1,
                  'minAcceptedVersion': 1,
                },
              ],
            };
          case 'readCatalog' when cleared:
            return {
              'enabled': manuallyEnabled,
              'epoch': 1,
              'pendingPurge': [],
              'entries': [],
            };
          case 'readCatalog' when unreadableCatalog:
            unreadableCatalogReads++;
            throw PlatformException(code: 'UNAVAILABLE');
          case 'readCatalog' when verifiedCatalogMissing:
            readNegativeCatalog++;
            return {
              'enabled': true,
              'epoch': 0,
              'pendingPurge': [],
              'entries': [],
            };
          case 'readColdRenewalCatalog' when reconnectCodes && !focus:
          case 'readCatalog':
            final scoped = call.method == 'readColdRenewalCatalog';
            if (scoped) {
              stagedCatalogReads++;
              expectSync(call.arguments, {
                'owner': owner,
                'install': install,
                'epoch': 0,
                'namespace': scope()['namespace'],
                'device': 'DEV',
              });
              if (unsettledStorage) {
                throw PlatformException(code: 'METADATA_UNAVAILABLE');
              }
            }
            final catalogGate = scoped ? null : heldCatalog;
            if (catalogGate != null) {
              heldCatalog = null;
              heldCatalogReads++;
              await catalogGate.future;
            }
            return {
              'enabled': true,
              'epoch': 0,
              'pendingPurge': [],
              'entries': [
                {
                  'entry': entry,
                  'seedVersion': 1,
                  'epoch': 0,
                  'algorithm': 'sha1',
                  'digits': 6,
                  'periodSeconds': 30,
                  'protection': 'fixture',
                  'floor': 1,
                  'minAcceptedVersion': 1,
                },
              ],
            };
          case 'generateColdRenewalDisplay' when reconnectCodes && !focus:
            nativeGenerations++;
            stagedGenerations++;
            final args = call.arguments as Map;
            expectSync(args, {
              'owner': owner,
              'install': install,
              'epoch': 0,
              'namespace': scope()['namespace'],
              'device': 'DEV',
              'entry': entry,
              'seedVersion': 1,
              'unixSeconds': args['unixSeconds'],
            });
            expectSync(args['unixSeconds'] is int, true);
            if (stagedGenerationGate != null) await stagedGenerationGate.future;
            if (stagedKeyLoss) throw PlatformException(code: 'MISSING_KEY');
            return freshCold || coldMismatch ? '654321' : '123456';
          case 'generate':
            nativeGenerations++;
            if (lockedRollover || refocusRollover) {
              generatedSeconds.add(
                (call.arguments as Map)['unixSeconds'] as int,
              );
            }
            final held = heldGeneration;
            if (held != null) {
              heldGeneration = null;
              await held.future;
              if (refocusRollover) return '111111';
            }
            if (automatic && simulateLoss) {
              cleared = true;
              throw PlatformException(code: 'MISSING_KEY');
            }
            return ((lockedRollover || refocusRollover) &&
                        generatedSeconds.last >= rolloverFloor) ||
                    (lateCatalog && !online) ||
                    (freshCold && coldBindingReads >= 2)
                ? '654321'
                : '123456';
          default:
            throw MissingPluginException(call.method);
        }
      });
      final session = NativeSessionController(
        NativeAuth(
          post: (path, _) async => switch (path) {
            '/auth/native/challenge' => (
              status: 200,
              body: <String, dynamic>{
                'device_id': 'DEV',
                'nonce': 'n',
                'expires_at': 5,
              },
            ),
            '/auth/native/logout' when heldSignOut => () {
              logoutPosts++;
              return (status: 204, body: null);
            }(),
            '/auth/native/renew' when retiredBindingSession => (
              status: 401,
              body: null,
            ),
            '/auth/native/renew' when online => await () async {
              if (heldSignOut && trySuccessor) didRenew = true;
              if (reconnectRenewal case final gate?) {
                reconnectRenewals++;
                await gate.future;
              }
              return (
                status: 200,
                body: <String, dynamic>{
                  'access': 'synthetic-bearer',
                  'access_expires_at':
                      DateTime.now().millisecondsSinceEpoch + 3600000,
                },
              );
            }(),
            '/auth/native/renew' => (status: 503, body: null),
            _ => throw StateError('Unexpected auth network path $path'),
          },
          keystore: _Keys(),
          browser: _Browser(),
          google: _Google(),
          store: _Store(),
          apiOrigin: 'https://example.invalid',
          launchUrl: (_, _) => Uri.parse('https://example.invalid'),
        ),
        scheduleRetry: (_, _) => () {},
      );
      addTearDown(session.dispose);
      var bearerCalls = 0;
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      Widget root() => buildAndroidNativeRootForTest(
        workspaceClock: networkFixture || reenableReadyCatalog
            ? () => steadyClock
            : null,
        session: session,
        localLock: lock,
        request: (method, path, {body, query, required bearer}) async {
          bearerCalls++;
          if (watchLockedReads &&
              lock?.locked == true &&
              const {
                '/v1/manage/entries',
                '/v1/manage/active-codes',
                '/v1/manage/organization',
              }.contains(path)) {
            lockedWorkspaceReads.add(path);
          }
          if (failWorkspaceRead && path == '/v1/manage/entries') {
            return const SessionResponse(503, '{}');
          }
          if (online && path == '/v1/manage/session') {
            if (holdOlderAdmission) {
              holdOlderAdmission = false;
              heldAdmissions++;
              await olderAdmission.future;
              if (!olderAdmissionSucceeds) {
                return const SessionResponse(503, '{}');
              }
            }

            if (reconnectSessionCheck case final gate?) {
              reconnectSessionChecks++;
              await gate.future;
            }
            if (refocusSessionCheck case final gate?) {
              refocusSessionChecks++;
              await gate.future;
            }
            return SessionResponse(
              200,
              jsonEncode({
                'ownerId': owner,
                if (disconnect ||
                    onlineOff ||
                    networkFixture ||
                    reenableReadyCatalog)
                  'expiresAt': DateTime.now().millisecondsSinceEpoch + 3600000,
              }),
            );
          }
          if (online &&
              reconnectTags &&
              method == 'PUT' &&
              path == '/v1/manage/organization') {
            organizationPuts++;
            return const SessionResponse(409, '{}');
          }
          if (online &&
              reconnectTags &&
              path == '/v1/manage/workspace/metadata' &&
              method == 'POST') {
            final json = jsonDecode(body!) as Map;
            final isDefinition = json.containsKey('tagEdits');
            final key = isDefinition ? 'tagEdits' : 'edits';
            final edit = Map<String, Object?>.from(
              (json[key] as List).single as Map,
            );
            if (holdTagReplay) return const SessionResponse(503, '{}');
            deliveredTagEdits.add(edit);
            if (isDefinition) {
              if (edit['action'] == 'createTag') {
                if (lostCreate != null) {
                  expectSync(edit, lostCreate);
                } else {
                  remoteTagId = edit['tag'] as String;
                  remoteTagLabel = edit['value'] as String;
                  if (loseTagReply) {
                    lostCreate = edit;
                    holdTagReplay = true;
                    return const SessionResponse(503, '{}');
                  }
                }
              } else if (edit['action'] == 'renameTag' &&
                  edit['tag'] == remoteTagId) {
                remoteTagLabel = edit['value'] as String;
              } else {
                return const SessionResponse(422, '{"error":"tag_missing"}');
              }
              return SessionResponse(
                200,
                jsonEncode({
                  'tagWinners': [
                    {...edit, 'deleted': false},
                  ],
                }),
              );
            }
            if (edit['field'] == 'pinned') {
              remotePinned = edit['value'] as bool;
            } else if (remoteTagId != null &&
                edit['field'] == 'tag/$remoteTagId') {
              remoteMembership = edit['value'] as bool;
            } else {
              return const SessionResponse(422, '{"error":"tag_missing"}');
            }
            return SessionResponse(
              200,
              jsonEncode({
                'winners': [edit],
              }),
            );
          }
          if ((staleLocalProof || onlineOff) &&
              online &&
              path == '/v1/manage/recovery/status') {
            recoveryReads++;
            return SessionResponse(
              200,
              jsonEncode({
                'emailEscape': {'enabled': false, 'delayDays': 7},
                'passkeys': [],
                'sessions': [
                  {
                    'id': 'synthetic-device',
                    'clientKind': 'android',
                    'createdAt': 1700000000000,
                    'current': true,
                    'worksOffline': onlineOff
                        ? !reportAccepted
                        : successorPhase == 'confirmed',
                    'name': 'Synthetic Pixel',
                  },
                ],
              }),
            );
          }
          if (online && (networkFixture || reenableReadyCatalog)) {
            if (reenableReadyCatalog &&
                published &&
                path == '/v1/manage/entries') {
              freshEntries++;
              if (backgroundSuccessorRead) await heldSuccessorEntries.future;
            }
            final body = switch (path) {
              '/v1/manage/entries' => {
                'entries': [
                  {
                    'entry_id': entry,
                    'label': 'Synthetic service',
                    'service_id': 'custom-totp',
                    'capabilities': {'manage': true},
                  },
                  if (focus &&
                      !refocusRollover &&
                      !lateCatalog &&
                      !staleLocalProof &&
                      !reenableReadyCatalog)
                    {
                      'entry_id': second,
                      'label': 'Alphabetical other',
                      'service_id': 'custom-totp',
                      'capabilities': {'manage': true},
                    },
                ],
              },
              '/v1/manage/active-codes' ||
              '/v1/manage/unassigned' ||
              '/v1/manage/unassigned-context' => {'records': []},
              '/v1/manage/sources' => {'sources': []},
              '/v1/manage/organization' =>
                remoteTagId == null
                    ? pinnedDocument
                    : {
                        ...pinnedDocument,
                        'revision': 1 + deliveredTagEdits.length,
                        'tags': [
                          {'id': remoteTagId, 'label': remoteTagLabel},
                        ],
                        'entries': [
                          {
                            'entryId': entry,
                            'pinned': remotePinned,
                            'tagIds': [if (remoteMembership) remoteTagId],
                          },
                        ],
                      },
              '/v1/manage/workspace/bootstrap' when reconnectTags => {
                'revision': 'synthetic-organization-bootstrap',
                'complete': true,
                'entries': [
                  {
                    'entry': entry,
                    'role': 'owner',
                    'incarnation': 'focus-pinned',
                    'winners': [],
                  },
                  {
                    'entry': second,
                    'role': 'owner',
                    'incarnation': 'focus-other',
                    'winners': [],
                  },
                ],
              },
              _ => null,
            };
            if (body != null) return SessionResponse(200, jsonEncode(body));
          }
          if (online && path == '/v1/manage/session?view=cache-v1') {
            if (holdBinding && successorPhase == 'confirmed') {
              bindingReadsHeld++;
              await bindingReply.future;
            }
            return SessionResponse(
              200,
              jsonEncode({
                'ownerId': owner,
                'sessionId': (wrongRegistration ? 'd' : 'b') * 64,
              }),
            );
          }
          if (online &&
              (reenabling || lateBinding) &&
              path.startsWith('/v1/manage/seed-sync/')) {
            final op = path.split('/').last;
            // Enrollment operations are the user's own setup and must run; the
            // pull's own operations are what races it.
            const enrollmentOps = {
              'context',
              'stepup-begin',
              'enroll-begin',
              'enroll-finish',
              'report-disabled',
            };
            if (reenabling &&
                !routinePullHeld &&
                !tapDone &&
                !enrollmentOps.contains(op)) {
              routinePullHeld = true;
              await routinePullGate.future;
            }
            final exp = DateTime.now().millisecondsSinceEpoch + 60000;
            final reply = switch (op) {
              'context' => {'generation': 1},
              'stepup-begin' => {
                'token': stepToken,
                'expiresAt': exp,
                'options': {
                  'rpId': 'otpanda.github.io',
                  'userVerification': 'required',
                  'challenge': 'D' * 43,
                  'allowCredentials': [],
                },
              },
              'enroll-begin' => {
                'token': enrollToken,
                'challenge': {
                  'ownerId': owner,
                  'keyId': nextKey,
                  'installId': install,
                  'generation': 1,
                  'challenge': 'D' * 43,
                  'actionDigest': 'c' * 64,
                  'expiresAt': exp,
                },
              },
              'enroll-finish' => {'keyId': nextKey},
              _ => null,
            };
            if (reply != null) {
              steps.add(op);
              return SessionResponse(200, jsonEncode(reply));
            }
          }
          if (online &&
              path == '/v1/manage/totp/batch-begin' &&
              restart &&
              !reenabling) {
            final batch = jsonDecode(body!) as Map;
            uploaded.add(batch['admissionId']);
            return SessionResponse(
              201,
              jsonEncode({
                'status': 'saved',
                'protocol': 3,
                'admissionId': batch['admissionId'],
                'entryIds': ['confirmed-synthetic-id'],
              }),
            );
          }
          if (online &&
              fullQueue &&
              path == '/v1/manage/workspace/metadata' &&
              method == 'POST') {
            final j = jsonDecode(body!) as Map;
            if (j.keys.single == 'edits') {
              final edit = (j['edits'] as List).single as Map;
              expectSync(edit, {
                'owner': owner,
                'entry': entry,
                'incarnation': incarnation,
                'field': 'label',
                'value': 'Pending label',
                'editedAt': 10,
                'device': install,
                'operation': textOp,
              });
              deliveredMetadata.add(textOp);
              return SessionResponse(
                200,
                jsonEncode({
                  'winners': [edit],
                }),
              );
            }
            final edit = (j['tagEdits'] as List).single as Map;
            expectSync(edit, {
              'owner': owner,
              'tag': 'fixture-tag',
              'action': 'createTag',
              'value': 'Pending tag',
              'editedAt': 11,
              'device': install,
              'operation': tagOp,
            });
            deliveredMetadata.add(tagOp);
            return SessionResponse(
              200,
              jsonEncode({
                'tagWinners': [
                  {
                    'owner': owner,
                    'tag': 'fixture-tag',
                    'value': 'Pending tag',
                    'editedAt': 11,
                    'device': install,
                    'operation': tagOp,
                    'deleted': false,
                  },
                ],
              }),
            );
          }
          if (online &&
              liveOrganization &&
              method == 'GET' &&
              path == '/v1/manage/organization') {
            return const SessionResponse(
              200,
              '{"revision":2,"tags":[],"entries":[]}',
            );
          }
          if (online && path == '/v1/manage/seed-sync/report-disabled') {
            expectSync(method, 'POST');
            expectSync(bearer, 'synthetic-bearer');
            sent.add(jsonDecode(body!));
            if (reenabling) return overlapReport.future;
            if (onlineOff) {
              await allowReport.future;
              reportAccepted = true;
            }
            return SessionResponse(
              200,
              jsonEncode({
                'state': 'retired',
                'keyId': notice['keyId'],
                'installId': install,
                'generation': 1,
              }),
            );
          }
          return const SessionResponse(503, '{}');
        },
      );
      final liveRoot = root();
      final pendingScreenshot = GlobalKey();
      if (pendingBoot) {
        t.view.physicalSize = const Size(320, 640);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
      }
      await t.pumpWidget(
        pendingBoot
            ? RepaintBoundary(key: pendingScreenshot, child: liveRoot)
            : liveRoot,
      );
      for (var i = 0; i < 15; i++) {
        await t.pump(const Duration(milliseconds: 100));
        if (cachedOrder &&
            find.text('Synthetic service').evaluate().isNotEmpty) {
          final frequent = t.getTopLeft(find.text('Frequent service'));
          final other = t.getTopLeft(find.text('Synthetic service'));
          expect(
            frequent.dy < other.dy ||
                (frequent.dy == other.dy && frequent.dx < other.dx),
            isTrue,
            reason: 'the cached order applies in the same frame as the cached entries',
          );
        }
      }
      if (pendingBoot) {
        expect(
          find.text('This device is still finishing sign-out.'),
          findsOneWidget,
        );
        expect(session.phase, NativeSessionPhase.unknown);
        expect(find.byType(BrowserAccountPage), findsNothing);
        expect(
          cleanupRetries,
          0,
          reason: 'pending boot does not enqueue the startup retry',
        );
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        for (var i = 0; i < 10; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(
          cleanupRetries,
          0,
          reason: 'resuming a pending root must not enqueue the sweep retry',
        );
        expect(statusSweeps, 0);
        final previewPath =
            Platform.environment['OTPANDA_SIGNOUT_PENDING_SCREENSHOT'];
        if (previewPath != null) {
          await t.runAsync(() async {
            final boundary =
                pendingScreenshot.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            final image = await boundary.toImage(pixelRatio: 2);
            try {
              final png = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              await File(previewPath).writeAsBytes(png!.buffer.asUint8List());
            } finally {
              image.dispose();
            }
          });
        }
        nativePending = false;
        await t.tap(find.text('Check again'));
        for (var i = 0; i < 15; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(session.phase, NativeSessionPhase.signedIn);
        expect(
          find.text('This device is still finishing sign-out.'),
          findsNothing,
        );
        expect(
          cleanupRetries,
          1,
          reason: 'the startup retry is deferred, not discarded',
        );
        expect(statusSweeps, 0);
        // Even a root that has finished boot must recheck the process lease
        // before launching a lifecycle sweep.
        nativePending = true;
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        for (var i = 0; i < 10; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(cleanupRetries, 1);
        expect(statusSweeps, 0);
        nativePending = false;
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        for (var i = 0; i < 10; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(cleanupRetries, 2);
        expect(
          statusSweeps,
          1,
          reason: 'a positively ready root still sweeps on resume',
        );
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump();
        return;
      }
      if (heldSignOut) {
        t.view.physicalSize = const Size(390, 1240);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        Future<void> frames() async {
          for (var i = 0; i < 15; i++) {
            await t.pump(const Duration(milliseconds: 100));
          }
        }

        await frames();
        expect(session.phase, NativeSessionPhase.signedIn);
        final dynamic boot = t.state(find.byWidget(liveRoot));
        final workspace = boot.workspace as NativeWorkspaceCoordinator;
        final originalScope = workspace.scope;
        final generation = session.signOutSessionGeneration;
        expect(originalScope?.owner, owner);
        await t.tap(find.byTooltip('Account & security'));
        await frames();
        final capture = t
            .widget<BrowserAccountPage>(find.byType(BrowserAccountPage))
            .captureSettingsDeviceSignOut!;
        final target = await capture();
        expect(target, isNotNull);
        final settling = target!.execute();
        await frames();
        expect(signOutWorkerCalls, 1);
        expect(session.exactSignOutFinalizing, isTrue);
        trySuccessor = true;
        await session.forceRenew();
        expect(didRenew, isFalse);
        expect(await capture(), isNull);
        expect(signOutCaptures, 1);
        expect(session.signOutSessionGeneration, generation);
        expect(identical(workspace.scope, originalScope), isTrue);
        if (timedOutSignOut) {
          await t.pump(const Duration(seconds: 13));
          expect((await settling).name, 'confirmedRetirementInProgress');
          expect(session.exactSignOutFinalizing, isTrue);
          expect(nativeFinishes, 0);
          expect(await capture(), isNull);
          expect(identical(workspace.scope, originalScope), isTrue);
        }
        if (disposeDuringSignOut) {
          await t.pumpWidget(const SizedBox.shrink());
          await frames();
          expect(
            nativeFinishes,
            1,
            reason: 'disposal asks, but cannot cancel the claimed worker',
          );
          expect(session.exactSignOutFinalizing, isTrue);
          await t.pumpWidget(root());
          await frames();
          expect(
            find.text('This device is still finishing sign-out.'),
            findsOneWidget,
          );
          expect(didRenew, isFalse);
          nativeWorker.complete('superseded');
          await frames();
          expect((await settling).name, 'confirmedWithoutLocalRetirement');
          expect(nativeFinishes, 2);
          expect(session.exactSignOutFinalizing, isFalse);
          expect(
            find.text('This device is still finishing sign-out.'),
            findsOneWidget,
          );
          await t.tap(find.text('Check again'));
          await frames();
          expect(didRenew, isTrue);
          expect(session.session?.deviceId, 'DEV');
          expect(target.mayPresentResult(), isFalse);
          await t.pumpWidget(const SizedBox.shrink());
          await frames();
          return;
        }
        nativeWorker.complete('superseded');
        await frames();
        if (!timedOutSignOut) {
          expect((await settling).name, 'confirmedWithoutLocalRetirement');
        }
        expect(nativeFinishes, 1);
        expect(session.exactSignOutFinalizing, isFalse);
        await session.forceRenew();
        await frames();
        expect(didRenew, isTrue);
        expect(session.session?.deviceId, 'DEV');
        expect(session.signOutSessionGeneration, isNot(generation));
        expect(workspace.scope?.owner, owner);
        expect(target.mayPresentResult(), isFalse);
        await t.pumpWidget(const SizedBox.shrink());
        await frames();
        return;
      }
      if (lateBinding) {
        t.view.physicalSize = const Size(390, 1240);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        Future<void> settle() async {
          for (var i = 0; i < 15; i++) {
            await t.pump(const Duration(milliseconds: 100));
          }
        }

        await settle();
        expect(session.phase, NativeSessionPhase.signedIn);
        expect(find.text('Synthetic service'), findsOneWidget);
        expect(
          bindingCalls,
          greaterThan(0),
          reason: 'the ordinary initial pass tried binding',
        );
        expect(
          checkedBinding,
          isFalse,
          reason: 'no native binding before confirmed enrollment',
        );
        final beforeEnrollment = bindingCalls;
        await t.tap(find.byTooltip('Account & security'));
        await settle();
        await t.tap(find.text('Account & security'));
        await settle();
        final tile = find.byKey(const Key('offline-setting-toggle'));
        expect(t.widget<SwitchListTile>(tile).onChanged, isNotNull);
        expect(t.widget<SwitchListTile>(tile).value, isFalse);
        if (routeScope) {
          final dynamic boot = t.state(find.byWidget(liveRoot));
          final enrollment = boot.offlineEnrollment as NativeOfflineEnrollment;
          final page = find.byType(BrowserAccountPage);
          final row = find.byType(NativeOfflineSetting);
          final identity = session.identityEpoch;
          final generation = lock!.lockGeneration;
          bool rowMatches(String? owner, String generation) =>
              t.widget<NativeOfflineSetting>(row).key ==
              ValueKey<(int, String, String?)>((identity, generation, owner));
          expect(rowMatches(owner, generation), isTrue);
          final oldPage = t.widget<BrowserAccountPage>(page);
          // Enrollment owner is a Settings presentation input in its own
          // right. No native session, workspace or navigation event follows.
          enrollment.bindOwner(null);
          await settle();
          expect(session.identityEpoch, identity);
          expect(rowMatches(null, generation), isTrue);
          expect(
            t.widget<BrowserAccountPage>(page).sharingIdentity,
            oldPage.sharingIdentity,
          );
          enrollment.bindOwner(owner);
          await settle();
          expect(rowMatches(owner, generation), isTrue);

          // Rotate the local lock lifetime without changing the online
          // identity. The curtain must hide the Settings route immediately;
          // after unlocking, the same route has fresh bindings.
          lockPlatform.hold = true;
          watchLockedReads = true;
          lock.sessionChanged();
          await t.pump();
          expect(find.text('OTPanda is locked'), findsOneWidget);
          expect(row, findsNothing);
          expect(oldPage.mayRetainLocalDisplay!(), isFalse);
          await settle();
          expect(lock.lockGeneration != generation, isTrue);
          // The existing shell may refresh organization once when its
          // existing binding rotates. No additional Codes read is introduced.
          expect(lockedWorkspaceReads, ['/v1/manage/organization']);
          expect(session.phase, NativeSessionPhase.signedIn);
          expect(session.identityEpoch, identity);
          lockPlatform.hold = false;
          await lock.unlock();
          await settle();
          expect(find.text('OTPanda is locked'), findsNothing);
          expect(rowMatches(owner, lock.lockGeneration), isTrue);
          expect(t.widget<BrowserAccountPage>(page).sharingIdentity, (
            identity,
            lock.lockGeneration,
          ));
          expect(oldPage.mayRetainLocalDisplay!(), isFalse);
          await t.pumpWidget(const SizedBox.shrink());
          return;
        }
        if (workspaceTransport) {
          final state = t.state(find.byType(BrowserAccountPage)) as dynamic;
          final read = state.workspace as ReadWorkspaceController;
          final dynamic boot = t.state(find.byWidget(liveRoot));
          final native = boot.workspace as NativeWorkspaceCoordinator;
          final identity = session.identityEpoch;
          expect(read.hasLoaded, isTrue);
          expect(read.offlineView, isFalse);
          // Settings normally suspends automatic Codes polling. Drive its
          // already-bound controller through one explicit transport read,
          // without navigating away or changing the native session.
          read.resume();
          failWorkspaceRead = true;
          steadyClock += 16000;
          expect(read.canRefresh, isTrue);
          await read.refresh();
          await settle();
          expect(read.offlineView, isTrue);
          expect(read.message, isNotEmpty);
          expect(session.phase, NativeSessionPhase.signedIn);
          expect(session.identityEpoch, identity);
          expect(t.widget<SwitchListTile>(tile).value, isFalse);
          expect(t.widget<SwitchListTile>(tile).onChanged, isNull);

          // The projection also follows the coordinator's current binding,
          // not alerts from a detached view or the prior lifetime's state.
          native.unbind(read);
          await settle();
          expect(native.offlineView, isFalse);
          expect(t.widget<SwitchListTile>(tile).onChanged, isNotNull);
          native.bind(read);
          await settle();
          expect(t.widget<SwitchListTile>(tile).onChanged, isNull);

          failWorkspaceRead = false;
          steadyClock += 16000;
          await read.refresh();
          await settle();
          expect(read.offlineView, isFalse);
          expect(session.phase, NativeSessionPhase.signedIn);
          expect(session.identityEpoch, identity);
          expect(t.widget<SwitchListTile>(tile).onChanged, isNotNull);
          await t.pumpWidget(const SizedBox.shrink());
          return;
        }
        await t.tap(tile);
        await settle();
        expect(successorPhase, 'confirmed');
        final dynamic boot = t.state(find.byWidget(liveRoot));
        final enrollment = boot.offlineEnrollment as NativeOfflineEnrollment;
        final workspace = boot.workspace as NativeWorkspaceCoordinator;
        final previousRecovery = recoveryCalls;
        if (holdBinding) {
          expect(bindingReadsHeld, 1);
          expect(bindingCalls, beforeEnrollment);
          if (dropScope) {
            final identity = session.identityEpoch;
            expect(workspace.scope?.path, path);
            workspace.lock();
            expect(workspace.scope, isNull);
            otherWorkspace = true;
            final replacement = EncryptedWorkspaceDatabase.open(
              path: '$path.other',
              key: key(),
              owner: owner,
              install: install,
              epoch: 0,
              allowCreate: true,
            );
            NativeWorkspaceCache(replacement).save(snapshot);
            replacement.close();
            await workspace.discover();
            expect(workspace.scope?.path, '$path.other');
            expect(session.identityEpoch, identity);
          } else {
            final identity = session.identityEpoch;
            retiredBindingSession = true;
            await session.forceRenew();
            expect(session.phase, NativeSessionPhase.signInRequired);
            expect(session.identityEpoch, isNot(identity));
          }
          bindingReply.complete();
          await settle();
          expect(
            bindingCalls,
            beforeEnrollment,
            reason: 'stale read cannot bind a retired scope or identity',
          );
        } else {
          if (refuseBinding) {
            for (var i = 0; i < 3; i++) {
              await enrollment.refresh();
              await settle();
            }
          }
          expect(checkedBinding, !refuseBinding);
          expect(
            bindingCalls,
            beforeEnrollment + 1,
            reason: 'stable confirmed notifications do not keep retrying, including after native refusal',
          );
        }
        expect(
          recoveryCalls,
          previousRecovery,
          reason: 'binding recheck does not enter recovery',
        );
        if (staleLocalProof) {
          expect(staleOffBindingReads, 1);
          expect(checkedBinding, isTrue);
          expect(t.widget<SwitchListTile>(tile).value, isTrue);
          expect(find.text('Works offline'), findsOneWidget);
          // Positive-only: drop the entry, then restore it, with Settings still
          // mounted. The tag is the server row's answer; the local proof can
          // neither add it nor hide it.
          NativeWorkspaceSnapshot published(List<ManagedEntry> entries) =>
              NativeWorkspaceSnapshot(
                ownerId: owner,
                installId: install,
                epoch: 0,
                savedAtMs: DateTime.now().millisecondsSinceEpoch,
                entries: entries,
                codes: const [],
                sources: const [],
                unassigned: const [],
              );
          final shots = Platform.environment['OTP580_BADGE_SHOTS'];
          Future<void> shot(String name) async {
            if (shots == null) return;
            final boundary = t.renderObject<RenderRepaintBoundary>(
              find.byType(RepaintBoundary).first,
            );
            final bytes = await t.runAsync(() async {
              final image = await boundary.toImage();
              try {
                return (await image.toByteData(format: ui.ImageByteFormat.png))!
                    .buffer
                    .asUint8List();
              } finally {
                image.dispose();
              }
            });
            if (bytes != null) File('$shots/$name.png').writeAsBytesSync(bytes);
          }

          final holdCodes = Completer<void>();
          heldGeneration = holdCodes;
          workspace.runtime.publishAuthenticated(
            published(const [
              ManagedEntry(entry, 'Synthetic service', '', true, true),
            ]),
          );
          final pendingCodes = workspace.runtime.refreshLocalCodes();
          await settle();
          expect(
            find.text('Works offline'),
            findsOneWidget,
            reason: 'the server row still says it works offline',
          );
          await shot('badge-partial');
          holdCodes.complete();
          await pendingCodes;
          await settle();
          expect(
            find.text('Works offline'),
            findsOneWidget,
            reason: 'generation lands and the server row keeps the tag',
          );
          await shot('badge-complete');
          workspace.runtime.publishAuthenticated(published(const []));
          await workspace.runtime.refreshLocalCodes();
          await settle();
          expect(
            find.text('Works offline'),
            findsOneWidget,
            reason: 'the server row decides, and the local set cannot move it',
          );
          await shot('badge-cleared');
          workspace.runtime.publishAuthenticated(
            published(const [
              ManagedEntry(entry, 'Synthetic service', '', true, true),
            ]),
          );
          await workspace.runtime.refreshLocalCodes();
          await settle();
          expect(
            find.text('Works offline'),
            findsOneWidget,
            reason: 'the server row still carries the tag',
          );
          // A change that lands in the same turn as the proof read is the same
          // story: the tag is the server row, so neither the change nor the
          // answer on its way can move it.
          workspace.runtime.publishAuthenticated(
            published(const [
              ManagedEntry(entry, 'Synthetic service', '', true, true),
            ]),
          );
          scheduleMicrotask(
            () => workspace.runtime.publishAuthenticated(published(const [])),
          );
          await settle();
          expect(
            find.text('Works offline'),
            findsOneWidget,
            reason: 'the server row decides, not the local proof read',
          );
          expect(
            t.widget<SwitchListTile>(tile).onChanged,
            postBindDenied ? isNull : isNotNull,
            reason: 'only a fresh native positive can make the switch usable',
          );
          staleOffBinding.complete();
          await settle();
          expect(t.widget<SwitchListTile>(tile).value, isTrue);
          expect(
            t.widget<SwitchListTile>(tile).onChanged,
            postBindDenied ? isNull : isNotNull,
            reason: 'the stale reply must not change the fresh binding result',
          );
          // Warm mount: codes are already generated and nothing else happens,
          // so only the mount-time proof read can surface the tag.
          workspace.runtime.publishAuthenticated(
            published(const [
              ManagedEntry(entry, 'Synthetic service', '', true, true),
            ]),
          );
          await workspace.runtime.refreshLocalCodes();
          await settle();
          expect(find.text('Works offline'), findsOneWidget);
          // Remount the whole root: the panel opens warm, with generated codes
          // and no other event, so only the mount-time proof read can show it.
          await t.pumpWidget(const SizedBox.shrink());
          await t.pumpWidget(liveRoot);
          await settle();
          await t.tap(find.byTooltip('Account & security'));
          await settle();
          await t.tap(find.text('Account & security'));
          await settle();
          expect(
            find.text('Works offline'),
            findsOneWidget,
            reason: 'the server row carries the tag on a warm mount',
          );
        }
        if (lateCatalog) {
          expect(t.widget<SwitchListTile>(tile).value, isFalse);
          expect(await workspace.offlineReadiness(owner), isFalse);
          verifiedCatalogMissing = false;
          await workspace.runtime.refreshLocalCodes();
          await settle();
          expect(await workspace.offlineReadiness(owner), isTrue);
          final immediatelyOn = t.widget<SwitchListTile>(tile).value;
          await t.tap(find.byTooltip('Back to settings'));
          await settle();
          await t.tap(find.text('Account & security'));
          await settle();
          expect(
            t.widget<SwitchListTile>(tile).value,
            isTrue,
            reason: 'a new Settings read sees the exact native catalog',
          );
          await t.tap(find.byTooltip('Back to settings'));
          await settle();
          await t.tap(find.byTooltip('Back to codes'));
          await settle();
          online = false;
          steadyClock += 31000;
          final beforeGeneration = nativeGenerations;
          await session.forceRenew();
          await settle();
          expect(session.phase, NativeSessionPhase.offline);
          expect(
            find.text('654 321'),
            findsOneWidget,
            reason: 'not the previous value or any served online code',
          );
          expect(nativeGenerations, greaterThan(beforeGeneration));
          expect(
            immediatelyOn,
            isTrue,
            reason: 'the first Settings view must update on the same local readiness proof',
          );
        }
        await t.pumpWidget(const SizedBox.shrink());
        return;
      }
      if (reconnectCodes) {
        final digits = find.text('123 456');
        final freshDigits = find.text('654 321');
        if (focus) {
          expect(session.phase, NativeSessionPhase.signedIn);
          online = false;
          await session.forceRenew();
          for (var i = 0; i < 12; i++) {
            await t.pump(const Duration(milliseconds: 100));
          }
        }
        expect(session.phase, NativeSessionPhase.offline);
        expect(session.session != null, focus);
        final offlinePage = t.widget<BrowserAccountPage>(
          find.byType(BrowserAccountPage),
        );
        // A cold local-only shell must not offer server-scoped actions. A
        // warm paused session retains identity but the browser host hides
        // approvals and gates server-only Settings until transport returns.
        expect(offlinePage.pendingSignIns != null, focus);
        expect(offlinePage.sharingClient != null, focus);
        expect(offlinePage.transferPageBuilder != null, focus);
        expect(
          t.widget<ProductShell>(find.byType(ProductShell)).pendingSignIns,
          isNull,
        );
        expect(digits, findsOneWidget);
        final missingFrames = <String>[];
        final events = <String>[];
        String? previous;
        Future<void> checkFrames(String stage, int count) async {
          for (var n = 0; n < count; n++) {
            await t.pump(const Duration(milliseconds: 100));
            final newRegistration =
                freshCold && session.phase == NativeSessionPhase.signedIn;
            final visible = (newRegistration ? freshDigits : digits)
                .evaluate()
                .isNotEmpty;
            if (newRegistration) {
              expect(
                digits,
                findsNothing,
                reason: 'the old local proof cannot cross the handoff',
              );
            }
            final shells = find.byType(ProductShell).evaluate();
            final sh = shells.isEmpty
                ? null
                : shells.single.widget as ProductShell;
            final state =
                'visible=$visible ui=${sh != null} revision=${sh?.controller.publishedRevision} usable=${sh?.controller.store.ownerId == owner} generations=$nativeGenerations checks=$reconnectSessionChecks';
            if (state != previous) events.add('$stage:$n $state');
            previous = state;
            if (!visible) missingFrames.add('$stage:$n');
          }
        }

        online = true;
        final renewGate = reconnectRenewal = Completer<void>();
        final sessionGate = Completer<void>();
        if (!eagerOwner) reconnectSessionCheck = sessionGate;
        final renewing = session.forceRenew();
        await checkFrames('renewal pending', 6);
        expect(reconnectRenewals, greaterThan(0));
        reconnectRenewal = null;
        renewGate.complete();
        if (coldBindingGate != null || stagedGenerationGate != null) {
          await t.pump();
          expect(coldBindingReads, 1);
          expect(stagedGenerations, lateStagedKeyLoss ? 1 : 0);
          expect(session.phase, NativeSessionPhase.offline);
          expect(digits, findsOneWidget);
          final alsoRenewing = session.forceRenew();
          if (coldLostFocus) {
            t.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
            coldBindingGate!.complete();
          } else if (coldRetired) {
            expect(
              session.acceptProtectedLogout(
                'DEV',
                cleanupPending: false,
                expectedSessionGeneration: session.signOutSessionGeneration,
              ),
              isTrue,
            );
            coldBindingGate!.complete();
          } else {
            await t.pump(const Duration(milliseconds: 401));
          }
          await renewing;
          await alsoRenewing;
          expect(
            reconnectRenewals,
            1,
            reason: 'concurrent demand shares the cold handoff',
          );
        } else {
          await renewing;
        }
        expect(
          session.phase,
          coldRetired
              ? NativeSessionPhase.signedOut
              : NativeSessionPhase.signedIn,
        );
        if (refusedCold) {
          await t.pump();
          expect(digits, findsNothing, reason: 'old proof retired at renewal');
          expect(
            freshDigits,
            findsNothing,
            reason: 'unverified stage does not cross renewal',
          );
          if (coldTimeout) coldBindingGate!.complete();
          if (lateStagedKeyLoss) stagedGenerationGate!.complete();
          await t.pump();
          expect(stagedGenerations, stagedKeyLoss || coldMismatch ? 1 : 0);
          if (unsettledStorage) expect(stagedCatalogReads, 1);
          expect(
            stagedLossReceiptReads,
            0,
            reason: 'a speculative loss cannot request Dart retirement',
          );
          if (stagedKeyLoss) {
            final current = t.widget<BrowserAccountPage>(
              find.byType(BrowserAccountPage),
            );
            expect(current.localWorkspaceCodes, isNotNull);
            expect(erases, isEmpty);
            expect(cleared, isFalse);
          }
          expect(
            coldBindingReads,
            coldMismatch ? 2 : 1,
            reason: 'a late or inactive stage cannot resume',
          );
          reconnectSessionCheck = null;
          sessionGate.complete();
          await t.pumpWidget(const SizedBox.shrink());
          if (coldLostFocus) {
            t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          }
          return;
        }
        if (freshCold) {
          expect(coldBindingReads, 2);
          expect(stagedGenerations, 1);
          expect(stagedCatalogReads, 2);
          await t.pump();
          expect(
            freshDigits,
            findsOneWidget,
            reason: 'first published frame uses the fresh scoped read',
          );
          expect(digits, findsNothing);
          final capture = Platform.environment['OTPANDA_RECONNECT_SCREENSHOT'];
          if (capture != null) {
            final boundary = t.renderObject<RenderRepaintBoundary>(
              find.byType(RepaintBoundary).first,
            );
            final bytes = await t.runAsync(() async {
              final image = await boundary.toImage();
              try {
                return (await image.toByteData(format: ui.ImageByteFormat.png))!
                    .buffer
                    .asUint8List();
              } finally {
                image.dispose();
              }
            });
            if (bytes != null) File(capture).writeAsBytesSync(bytes);
          }
        }
        if (focus) {
          expect(stagedCatalogReads, 0);
          expect(stagedGenerations, 0);
          expect(
            coldBindingReads,
            0,
            reason: 'warm renewal never opens the staging lane',
          );
        }
        if (!autoReconnect) steadyClock += 16000;
        final shell = t.widget<ProductShell>(find.byType(ProductShell));
        final priorRevision = shell.controller.publishedRevision;
        final refresh = autoReconnect ? null : shell.controller.refresh();
        await checkFrames('session read pending', 8);
        if (!autoReconnect) expect(reconnectSessionChecks, greaterThan(0));
        reconnectSessionCheck = null;
        sessionGate.complete();
        await checkFrames('snapshot refresh', 70);
        await refresh;
        final restoredPage = t.widget<BrowserAccountPage>(
          find.byType(BrowserAccountPage),
        );
        expect(restoredPage.pendingSignIns, isNotNull);
        expect(restoredPage.sharingClient, isNotNull);
        expect(restoredPage.transferPageBuilder, isNotNull);
        if (!autoReconnect) {
          expect(
            shell.controller.publishedRevision,
            greaterThan(priorRevision),
          );
        }
        // Test-only trace. No production instrumentation or account data.
        for (final event in events) {
          debugPrint('PROBE $action $event');
        }
        if (!focus) {
          retiredBindingSession = true;
          await session.forceRenew();
          await t.pump();
          expect(session.phase, NativeSessionPhase.signInRequired);
          expect(
            freshCold ? freshDigits : digits,
            findsNothing,
            reason: 'confirmed revocation still clears',
          );
          await t.pumpWidget(const SizedBox.shrink());
          expect(
            missingFrames,
            isEmpty,
            reason: 'available code must not flash',
          );
          return;
        }
        expect(missingFrames, isEmpty, reason: 'available code must not flash');
        expect(digits, findsOneWidget);

        // A retained display does not bypass the separate copy-time read.
        final copies = <String>[];
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') {
            copies.add((call.arguments as Map)['text'] as String);
          }
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        final beforeCopy = nativeGenerations;
        await t.tap(digits);
        for (var i = 0; i < 10; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(copies, ['123456']);
        expect(nativeGenerations, greaterThan(beforeCopy));

        // An unavailable next period cannot keep the old digits on screen.
        final generationGate = heldGeneration = Completer<void>();
        steadyClock = (steadyClock ~/ 30000 + 1) * 30000;
        await t.pump(const Duration(seconds: 1));
        expect(digits, findsNothing, reason: 'the old code has expired');
        generationGate.complete();
        for (var i = 0; i < 10; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(digits, findsOneWidget, reason: 'the next period was generated');

        retiredBindingSession = true;
        await session.forceRenew();
        await t.pump();
        expect(session.phase, NativeSessionPhase.signInRequired);
        expect(digits, findsNothing, reason: 'confirmed revocation clears');
        await t.pumpWidget(const SizedBox.shrink());
        return;
      }
      if (refocusRollover) {
        final digits = find.text('123 456');
        final confirmedNext = find.text('654 321');
        final abandoned = find.text('111 111');
        expect(session.phase, NativeSessionPhase.signedIn);
        expect(digits, findsOneWidget);
        expect(find.byKey(const Key('offline-not-ready')), findsNothing);
        final nextPeriod = (steadyClock ~/ 30000 + 1) * 30000;
        rolloverFloor = nextPeriod ~/ 1000;
        final staleNext = heldGeneration = Completer<void>();
        // Advance wall time and the scheduler together. Stop as soon as the
        // adapter holds the precompute, before the ordinary read deadline.
        while (heldGeneration != null && steadyClock < nextPeriod - 1000) {
          steadyClock += 100;
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(generatedSeconds.where((s) => s == rolloverFloor), hasLength(1));
        expect(
          heldGeneration,
          isNull,
          reason: 'native next period read is in flight',
        );
        expect(digits, findsOneWidget);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        expect(
          digits,
          findsOneWidget,
          reason: 'the unexpired period survives blur',
        );
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pump();
        expect(digits, findsOneWidget);
        if (repeatRefocus) {
          for (var i = 0; i < 3; i++) {
            t.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
            await t.pump();
            t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
            await t.pump();
            expect(digits, findsOneWidget);
            expect(
              generatedSeconds.where((s) => s == rolloverFloor),
              hasLength(1),
            );
          }
        }
        if (revokeRefocus) {
          retiredBindingSession = true;
          await session.forceRenew();
          await t.pump();
          expect(session.phase, NativeSessionPhase.signInRequired);
          expect(digits, findsNothing);
          staleNext.complete();
          final remaining = nextPeriod - steadyClock;
          steadyClock = nextPeriod;
          await t.pump(Duration(milliseconds: remaining));
          for (var i = 0; i < 20; i++) {
            await t.pump(const Duration(milliseconds: 100));
            expect(abandoned, findsNothing);
            expect(confirmedNext, findsNothing);
          }
          expect(
            generatedSeconds.where((s) => s == rolloverFloor),
            hasLength(1),
          );
          await t.pumpWidget(const SizedBox.shrink());
          return;
        }
        if (!lateRefocusRollover) {
          staleNext.complete();
          await t.pump();
        }
        final remaining = nextPeriod - steadyClock;
        steadyClock = nextPeriod;
        await t.pump(Duration(milliseconds: remaining));
        if (lateRefocusRollover) {
          expect(digits, findsNothing, reason: 'the old period has expired');
          expect(
            confirmedNext,
            findsNothing,
            reason: 'no overlap with the held read',
          );
          expect(
            generatedSeconds.where((s) => s == rolloverFloor),
            hasLength(1),
          );
          staleNext.complete();
        }
        for (var i = 0; i < 20; i++) {
          await t.pump(const Duration(milliseconds: 100));
          expect(
            abandoned,
            findsNothing,
            reason: 'pre-shade result is not admitted',
          );
          expect(digits, findsNothing, reason: 'expired digits are not reused');
        }
        expect(session.phase, NativeSessionPhase.signedIn);
        expect(find.byKey(const Key('offline-not-ready')), findsNothing);
        expect(
          confirmedNext,
          findsOneWidget,
          reason: 'reacquire the current period after resume',
        );
        expect(generatedSeconds.where((s) => s == rolloverFloor), hasLength(2));
        await t.pumpWidget(const SizedBox.shrink());
        return;
      }
      if (onlineRefocus) {
        final digits = find.text('123 456');
        expect(session.phase, NativeSessionPhase.signedIn);
        expect(digits, findsOneWidget);
        final controller = t
            .widget<ProductShell>(find.byType(ProductShell))
            .controller;
        final misses = <String>[];
        Future<void> sample(String stage, int n) async {
          for (var i = 0; i < n; i++) {
            await t.pump(const Duration(milliseconds: 100));
            if (digits.evaluate().isEmpty) misses.add('$stage:$i');
          }
        }

        final initial = controller.publishedRevision;
        // A repeat inside the refresh gate should neither reset this period
        // nor issue a new authoritative projection.
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await sample('first shade', 2);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await sample('first resume, no refresh', 7);
        expect(controller.publishedRevision, initial);
        steadyClock += 16000;
        final gate = refocusSessionCheck = Completer<void>();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await sample('second shade', 2);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await sample('second resume, read pending', 8);
        expect(refocusSessionChecks, greaterThan(0));
        refocusSessionCheck = null;
        gate.complete();
        await sample('authorized snapshot published', 70);
        expect(controller.publishedRevision, greaterThan(initial));
        if (digits.evaluate().isEmpty) misses.add('after publication');
        expect(session.phase, NativeSessionPhase.signedIn);
        await t.pumpWidget(const SizedBox.shrink());
        expect(
          misses,
          isEmpty,
          reason: 'an unexpired code survives ordinary shade visits',
        );
        return;
      }
      if (focus) {
        final surface = find.byType(ProductShell);
        ProductShell shell() => t.widget<ProductShell>(surface);
        final digits = find.text('123 456');
        final pin = find.text('Synthetic service');
        final other = find.text('Alphabetical other');
        bool pinned() =>
            shell().organization?.preferencesFor(entry).pinned == true;
        bool pinsFirst() {
          final a = t.getTopLeft(pin), b = t.getTopLeft(other);
          return a.dy < b.dy || (a.dy == b.dy && a.dx < b.dx);
        }

        Future<void> settleUi() async {
          for (var n = 0; n < 14; n++) {
            await t.pump(const Duration(milliseconds: 100));
          }
        }

        expect(session.phase, NativeSessionPhase.signedIn);
        expect(shell().controller.locallyHydrated, isFalse);
        expect(pinned(), isTrue);
        expect(pinsFirst(), isTrue);
        online = false;
        await session.forceRenew();
        await settleUi();
        expect(session.phase, NativeSessionPhase.offline);
        expect(shell().controller.locallyHydrated, isFalse);
        expect(digits, findsOneWidget);
        expect(pinned(), isTrue);
        expect(pinsFirst(), isTrue);
        if (action == 'focus-offline-tags-remount' || reconnectTags) {
          const original = 'Fictional project';
          const renamed = 'Fictional project renamed';
          const editedOnReconnect = 'Fictional project revised on reconnect';
          final requestsAtDisconnect = bearerCalls;
          Future<void> openTags() async {
            if (find.byTooltip('Tags').evaluate().isEmpty) {
              await t.longPress(find.text('Synthetic service'));
              await settleUi();
            }
            await t.tap(find.byTooltip('Tags'));
            await settleUi();
            expect(find.byTooltip('Create tag'), findsOneWidget);
          }

          String tagId(String label) => shell().organization!.tags
              .singleWhere((tag) => tag.label == label)
              .id;
          List<Map<String, Object?>> readQueue() {
            final reopened = EncryptedWorkspaceDatabase.open(
              path: path,
              key: key(),
              owner: owner,
              install: install,
              epoch: 0,
              allowCreate: false,
            );
            try {
              return DurableOrganizationOutbox(reopened)
                  .pending()
                  .map((intent) => intent.toJson())
                  .toList();
            } finally {
              reopened.close();
            }
          }

          await openTags();
          await t.enterText(find.byKey(const ValueKey('new-tag-0')), original);
          await t.pump();
          await t.tap(find.byTooltip('Create tag'));
          await settleUi();
          expect(
            find.textContaining('Saved on this device for sync'),
            findsOneWidget,
          );
          expect(find.byKey(const Key('tags-failure')), findsNothing);
          final id = tagId(original);
          expect(shell().organization!.preferencesFor(entry).tagIds, {id});
          await t.tap(find.text('Done'));
          await settleUi();
          await t.pumpWidget(const SizedBox.shrink());
          await settleUi();
          final before = readQueue();
          expect(before, hasLength(2));
          final create = before.singleWhere(
            (record) => record['action'] == 'createTag',
          );
          final membership = before.singleWhere(
            (record) => record['action'] == 'membership',
          );
          expect(create['tag'], id);
          expect(create['value'], original);
          expect(membership['entry'], entry);
          expect(membership['incarnation'], 'focus-pinned');
          expect(membership['tag'], id);
          expect(membership['value'], isTrue);

          await t.pumpWidget(root());
          await settleUi();
          expect(session.phase, NativeSessionPhase.offline);
          expect(digits, findsOneWidget);
          expect(pinned(), isTrue);
          expect(pinsFirst(), isTrue);
          expect(tagId(original), id);
          await openTags();
          final row = find.ancestor(
            of: find.text(original),
            matching: find.byType(CheckboxListTile),
          );
          expect(t.widget<CheckboxListTile>(row).value, isTrue);
          await t.tap(find.byTooltip('Rename $original'));
          await settleUi();
          await t.enterText(find.byType(TextFormField), renamed);
          await t.tap(find.widgetWithText(FilledButton, 'Save'));
          await settleUi();
          expect(
            find.textContaining('Saved on this device for sync'),
            findsOneWidget,
          );
          expect(tagId(renamed), id);
          expect(shell().organization!.preferencesFor(entry).tagIds, {id});
          expect(
            bearerCalls,
            requestsAtDisconnect,
            reason: 'no authenticated server request after disconnect',
          );
          await t.pumpWidget(const SizedBox.shrink());
          await settleUi();
          final after = readQueue();
          expect(after, hasLength(3));
          final rename = after.singleWhere(
            (record) => record['action'] == 'renameTag',
          );
          expect(rename['tag'], id);
          expect(rename['value'], renamed);
          expect(
            after.where((record) => record['action'] != 'renameTag'),
            before,
          );
          if (!reconnectTags) return;

          await t.pumpWidget(root());
          await settleUi();
          expect(session.phase, NativeSessionPhase.offline);
          expect(tagId(renamed), id);
          expect(deliveredTagEdits, isEmpty);
          online = true;
          await session.forceRenew();
          var stillExpected = after;
          if (loseTagReply) {
            await settleUi();
            expect(deliveredTagEdits, hasLength(1));
            expect(readQueue(), after, reason: 'a lost reply confirms nothing');
            expect(remoteTagLabel, original);
            expect(remoteMembership, isFalse);
            expect(
              tagId(renamed),
              id,
              reason: 'the queued rename stays visible',
            );
            expect(session.phase, NativeSessionPhase.signedIn);
            expect(find.byKey(const Key('tags-failure')), findsNothing);
            // Even though the session restored, drafts from this view have
            // not been confirmed by the server and must stay in the queue.
            await openTags();
            expect(
              t
                  .widget<IconButton>(
                    find.byWidgetPredicate(
                      (w) => w is IconButton && w.tooltip == 'Rename $renamed',
                    ),
                  )
                  .onPressed,
              isNotNull,
            );
            await t.tap(find.byTooltip('Rename $renamed'));
            await settleUi();
            await t.enterText(find.byType(TextFormField), editedOnReconnect);
            await t.tap(find.widgetWithText(FilledButton, 'Save'));
            await settleUi();
            expect(
              find.textContaining('Saved on this device for sync'),
              findsOneWidget,
            );
            expect(tagId(editedOnReconnect), id);
            await t.tap(find.text('Done'));
            await settleUi();
            if (find.byTooltip('Unpin').evaluate().isEmpty) {
              await t.longPress(find.text('Synthetic service'));
              await settleUi();
            }
            await t.tap(find.byTooltip('Unpin'));
            await settleUi();
            expect(pinned(), isFalse);
            stillExpected = readQueue();
            expect(stillExpected, hasLength(5));
            expect(stillExpected, containsAll(after));
            expect(
              stillExpected.singleWhere(
                (edit) =>
                    edit['action'] == 'renameTag' &&
                    edit['value'] == editedOnReconnect,
              )['tag'],
              id,
            );
            expect(
              stillExpected.singleWhere(
                (edit) => edit['action'] == 'pin',
              )['value'],
              isFalse,
            );
            expect(organizationPuts, 0);
            online = false;
            await session.forceRenew();
            await settleUi();
            holdTagReplay = false;
            online = true;
            await session.forceRenew();
          }
          final deliveryCount = loseTagReply ? 6 : 3;
          for (var i = 0; i < 4; i++) {
            await settleUi();
            if (deliveredTagEdits.length == deliveryCount &&
                readQueue().isEmpty) {
              break;
            }
          }
          expect(session.phase, NativeSessionPhase.signedIn);
          expect(deliveredTagEdits, hasLength(deliveryCount));
          expect(deliveredTagEdits.first['action'], 'createTag');
          if (loseTagReply) {
            expect(deliveredTagEdits[1], deliveredTagEdits.first);
          }
          final acknowledged = deliveredTagEdits.skip(loseTagReply ? 1 : 0);
          for (final operation in stillExpected) {
            final edit = acknowledged.singleWhere(
              (sent) => sent['operation'] == operation['operation'],
            );
            expect(edit['owner'], owner);
            expect(edit['device'], operation['device']);
            expect(edit['editedAt'], operation['editedAt']);
            expect(edit['value'], operation['value']);
            if (operation['action'] == 'membership') {
              expect(edit['entry'], entry);
              expect(edit['incarnation'], 'focus-pinned');
              expect(edit['field'], 'tag/$id');
            } else if (operation['action'] == 'pin') {
              expect(edit['entry'], entry);
              expect(edit['incarnation'], 'focus-pinned');
              expect(edit['field'], 'pinned');
            } else {
              expect(edit['tag'], id);
              expect(edit['action'], operation['action']);
            }
          }
          expect(remoteTagId, id);
          final finalLabel = loseTagReply ? editedOnReconnect : renamed;
          expect(remoteTagLabel, finalLabel);
          expect(remotePinned, !loseTagReply);
          expect(organizationPuts, 0);
          expect(remoteMembership, isTrue);
          expect(readQueue(), isEmpty);
          await session.forceRenew();
          await settleUi();
          expect(
            deliveredTagEdits,
            hasLength(deliveryCount),
            reason: 'confirmed edits do not replay',
          );
          expect(shell().organization!.preferencesFor(entry).tagIds, {id});
          expect(digits, findsOneWidget);
          expect(pinned(), !loseTagReply);
          expect(pinsFirst(), !loseTagReply);
          await openTags();
          final savedTag = find.ancestor(
            of: find.text(finalLabel),
            matching: find.byType(CheckboxListTile),
          );
          expect(t.widget<CheckboxListTile>(savedTag).value, isTrue);
          expect(find.byKey(const Key('tags-failure')), findsNothing);
          await t.pumpWidget(const SizedBox.shrink());
          await settleUi();
          return;
        }
        if (lockedRollover) {
          final app = t.state(find.byWidget(liveRoot));
          final before = nativeGenerations;
          final beforeGateChecks = lockPlatform.checks;
          final initial = generatedSeconds.last;
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
          const lockedFor = Duration(seconds: 95);
          steadyClock += lockedFor.inMilliseconds;
          lockTime += lockedFor;
          rolloverFloor = steadyClock ~/ 30000 * 30;
          await t.pump(lockedFor);
          expect(
            nativeGenerations,
            before,
            reason: 'no native reads while the phone is locked',
          );
          expect(lockPlatform.checks, beforeGateChecks);
          if (lockingFocus) expect(lock!.locked, isTrue);
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          await settleUi();
          if (lockingFocus) {
            expect(lockPlatform.checks, beforeGateChecks + 1);
            expect(
              lock!.locked,
              isFalse,
              reason: 'simulated successful OS app unlock',
            );
          }
          expect(session.phase, NativeSessionPhase.offline);
          expect(identical(t.state(find.byWidget(liveRoot)), app), isTrue);
          expect(
            find.text('654 321'),
            findsOneWidget,
            reason: 'fresh local digits without closing and reopening the app',
          );
          expect(digits, findsNothing);
          expect(generatedSeconds.last, greaterThanOrEqualTo(initial + 90));
          expect(
            generatedSeconds,
            contains(rolloverFloor),
            reason: 'native generation used the currently visible post-unlock period',
          );
          expect(pinned(), isTrue);
          await t.pumpWidget(const SizedBox.shrink());
          return;
        }
        final copied = <String>[];
        Completer<void>? copyGate, editGate, readGate;
        Future<Object?>? heldRead;
        Future<bool>? editOutcome;
        final bridge =
            t.widget<BrowserAccountPage>(find.byType(BrowserAccountPage)).bridge
                as NativeSessionBridge;
        if (action == 'focus-copy') {
          messenger.setMockMethodCallHandler(SystemChannels.platform, (
            call,
          ) async {
            if (call.method == 'Clipboard.setData') {
              copied.add((call.arguments as Map)['text'] as String);
            }
            return null;
          });
          addTearDown(
            () => messenger.setMockMethodCallHandler(
              SystemChannels.platform,
              null,
            ),
          );
          final before = nativeGenerations;
          copyGate = heldGeneration = Completer<void>();
          t
              .widget<InkWell>(
                find.ancestor(of: digits, matching: find.byType(InkWell)).first,
              )
              .onTap!();
          await t.pump();
          expect(
            nativeGenerations,
            before + 1,
            reason: 'a real fresh post-tap read is held',
          );
          expect(
            digits,
            findsNothing,
            reason: 'a pending copy masks the old period while focused',
          );
        } else if (action == 'focus-local-read') {
          readGate = heldCatalog = Completer<void>();
          final page = t.widget<BrowserAccountPage>(
            find.byType(BrowserAccountPage),
          );
          heldRead = page.localWorkspaceCodes!(owner);
          await t.pump();
          expect(
            heldCatalogReads,
            1,
            reason: 'old read is held after initial native admission',
          );
        } else if (action == 'focus-local-edit') {
          editGate = heldDiscovery = Completer<void>();
          editOutcome = bridge
              .renameEntry(entry, 'Do not enqueue')
              .then((_) => true, onError: (Object _) => false);
          await t.pump();
          expect(
            heldDiscoveries,
            greaterThan(0),
            reason: 'old edit is held in fresh native verification',
          );
          expect(bridge.unsyncedCount, 0);
        }
        final generated = nativeGenerations;
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        if (action == 'focus-background' ||
            lockingFocus ||
            action == 'focus-local-edit') {
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        }
        if (copyGate != null) {
          await t.pump();
          expect(
            digits,
            findsOneWidget,
            reason: 'blur releases only the pending copy mask',
          );
        }
        await settleUi();
        expect(copied, isEmpty);
        expect(digits, findsOneWidget);
        expect(pinned(), isTrue);
        expect(pinsFirst(), isTrue);
        final page = t.widget<BrowserAccountPage>(
          find.byType(BrowserAccountPage),
        );
        expect(
          page.cachedOrganizationAllowed!(owner),
          isFalse,
          reason: 'presentation grants no fresh read or write authority',
        );
        expect(page.cachedOrganizationPresentationAllowed!(owner), isTrue);
        expect(
          await page.localWorkspaceCodes!(owner),
          isNull,
          reason: 'no local generation or copy while unfocused',
        );
        expect(nativeGenerations, generated);
        if (lockingFocus) {
          // The same clock the app lock uses controls presentation. A timer
          // must not start a biometric prompt while the app is backgrounded.
          expect(lockPlatform.checks, 1);
          lockTime = const Duration(seconds: 60);
          expect(lock!.mayPresent, isTrue);
          lockTime += const Duration(milliseconds: 1);
          expect(lock.mayPresent, isFalse);
          lockPlatform.hold = true;
          await t.pump(const Duration(seconds: 61));
          expect(lock.locked, isTrue);
          expect(lockPlatform.checks, 1);
        }
        if (action == 'focus-background' ||
            lockingFocus ||
            action == 'focus-local-edit') {
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        }
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        if (readGate != null) {
          await t.pump();
          expect(digits, findsOneWidget);
          readGate.complete();
          expect(await heldRead, isNull);
          expect(
            nativeGenerations,
            generated,
            reason: 'old catalog cannot start generation after refocus',
          );
        }
        if (copyGate != null) {
          await t.pump();
          expect(
            digits,
            findsOneWidget,
            reason: 'old copy is still held after refocus',
          );
          copyGate.complete();
          await t.pump();
          expect(
            copied,
            isEmpty,
            reason: 'the crossing copy must never reach clipboard',
          );
          expect(digits, findsOneWidget);
        }
        if (editGate != null) {
          await t.pump();
          heldDiscovery = null;
          editGate.complete();
          expect(await editOutcome, isFalse);
          expect(
            bridge.unsyncedCount,
            0,
            reason: 'the pre-blur edit cannot enqueue after resume',
          );
          await settleUi();
          // A newly started edit still has foreground authority.
          await bridge.renameEntry(entry, 'Fresh after focus');
          expect(bridge.unsyncedCount, 1);
        }
        await settleUi();
        if (lockingFocus) {
          expect(find.text('OTPanda is locked'), findsOneWidget);
          expect(digits, findsNothing);
          expect(lockPlatform.checks, 2);
          await t.pumpWidget(const SizedBox.shrink());
          return;
        }
        expect(digits, findsOneWidget);
        expect(pinned(), isTrue);
        if (editGate == null) expect(pinsFirst(), isTrue);
        await t.pumpWidget(const SizedBox.shrink());
        return;
      }
      if (disconnect || onlineOff) {
        expect(session.phase, NativeSessionPhase.signedIn);
      } else {
        expect(session.phase, NativeSessionPhase.offline);
        expect(session.session, isNull);
        expect(find.text('Synthetic service'), findsOneWidget);
      }
      if (automatic) {
        final account = t.widget<BrowserAccountPage>(
          find.byType(BrowserAccountPage),
        );
        final read = account.localWorkspaceCodes!;
        expect(await read(owner), isNotNull);
        simulateLoss = true;
        expect(await read(owner), isNull);
        for (var i = 0; i < 8; ++i) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(cleared, isTrue);
      }
      if (warmReadiness) {
        final banner = find.byKey(const Key('offline-not-ready'));
        expect(banner, findsNothing);
        final gate = heldDiscovery = Completer<void>();
        verifiedCatalogMissing = true;
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        for (var i = 0; i < 15; i++) {
          await t.pump(const Duration(milliseconds: 100));
          expect(banner, findsNothing, reason: 'fresh admission still pending');
        }
        expect(heldDiscoveries, greaterThan(0));
        final matching = action == 'warm-readiness-match';
        otherWorkspace = !matching;
        heldDiscovery = null;
        gate.complete();
        for (var i = 0; i < 15; i++) {
          await t.pump(const Duration(milliseconds: 100));
          if (!matching) {
            expect(
              banner,
              findsNothing,
              reason: 'negative old catalog is not a mismatch proof',
            );
          }
        }
        if (matching) {
          expect(readNegativeCatalog, greaterThan(0));
          expect(
            banner,
            findsOneWidget,
            reason: 'same-scope settle explicitly retried readiness',
          );
        }
        await t.pumpWidget(const SizedBox.shrink());
        return;
      }
      if (cachedOrder) {
        expect(find.text('Frequent service'), findsOneWidget);
        expect(bearerCalls, 0);
        await t.pumpWidget(const SizedBox.shrink());
        return;
      }
      if (action != 'codes') {
        t.view.physicalSize = const Size(390, 1240);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        Future<void> settleUI() async {
          for (var i = 0; i < 12; i++) {
            await t.pump(const Duration(milliseconds: 100));
          }
        }

        await t.tap(find.byTooltip('Account & security'));
        await settleUI();
        await t.tap(find.text('Account & security'));
        await settleUI();
        final tile = find.byKey(const Key('offline-setting-toggle'));
        final setting = t.widget<SwitchListTile>(tile);
        if (onlineOff) {
          expect(setting.value, isTrue);
          expect(setting.onChanged, isNotNull);
          final dynamic boot = t.state(find.byWidget(liveRoot));
          if (overlappedOff) {
            holdOlderAdmission = true;
            boot.didChangeAppLifecycleState(AppLifecycleState.resumed);
            await settleUI();
            expect(
              heldAdmissions,
              1,
              reason: 'a pre-Off admission still owns its read',
            );
            expect(t.widget<SwitchListTile>(tile).onChanged, isNotNull);
          }
          await t.ensureVisible(tile);
          await t.tap(find.text('Offline authenticator codes'));
          await settleUI();
          await t.tap(find.text('Delete and turn off'));
          await settleUI();
          expect(erases, hasLength(1));
          expect(sent, hasLength(1));
          expect(reportAccepted, isFalse);
          // The tag is the server row, so a local erase cannot clear it: only
          // the acknowledged retirement changes what it shows.
          expect(
            find.text('Works offline'),
            findsOneWidget,
            reason: 'the server row keeps the tag until the ack lands',
          );
          final beforeAck = recoveryReads;
          expect(retiredReads, overlappedOff ? 0 : 1);
          expect(t.widget<SwitchListTile>(tile).value, isFalse);
          expect(
            t.widget<SwitchListTile>(tile).onChanged != null,
            retiredAvailable && !overlappedOff,
          );
          if (overlappedOff) {
            if (sessionRetiresAfterOff) {
              retiredBindingSession = true;
              await session.forceRenew();
              expect(session.phase, NativeSessionPhase.signInRequired);
              olderAdmission.complete();
              allowReport.complete();
              await settleUI();
              expect(
                retiredReads,
                0,
                reason: 'an old Off event cannot check a replacement login',
              );
              expect(acknowledged, isEmpty);
              await t.pumpWidget(const SizedBox.shrink());
              return;
            }
            if (backgroundedDuringOff) {
              boot.didChangeAppLifecycleState(AppLifecycleState.paused);
              olderAdmission.complete();
              allowReport.complete();
              await settleUI();
              expect(
                retiredReads,
                0,
                reason: 'expired foreground cannot retry',
              );
              expect(acknowledged, isEmpty);
              boot.didChangeAppLifecycleState(AppLifecycleState.resumed);
              await settleUI();
              expect(
                retiredReads,
                1,
                reason: 'a new foreground can read its own proof',
              );
              expect(t.widget<SwitchListTile>(tile).value, isFalse);
              expect(t.widget<SwitchListTile>(tile).onChanged, isNotNull);
              await t.pumpWidget(const SizedBox.shrink());
              return;
            }
            olderAdmission.complete();
            await settleUI();
            expect(
              retiredReads,
              1,
              reason: 'perform exactly one retired-workspace proof read',
            );
            expect(
              t.widget<SwitchListTile>(tile).onChanged != null,
              retiredAvailable,
              reason:
                  'fresh read may enable setup only with verified native proof',
            );
            expect(t.widget<SwitchListTile>(tile).value, isFalse);
          }
          allowReport.complete();
          await settleUI();
          expect(reportAccepted, isTrue);
          expect(acknowledged, hasLength(1));
          expect(recoveryReads, greaterThan(beforeAck));
          expect(
            find.text('Works offline'),
            findsNothing,
            reason: 'same page observes confirmed server retirement without navigation',
          );
          expect(
            t.widget<SwitchListTile>(tile).onChanged != null,
            retiredAvailable,
            reason: 'server report does not confer permission to re-enroll',
          );
          if (overlappedOff) {
            expect(retiredReads, 1, reason: 'no polling or second retry');
          }
          await t.pumpWidget(const SizedBox.shrink());
          return;
        } else if (disconnect) {
          expect(setting.value, isTrue, reason: 'confirmed while online');
          expect(setting.onChanged, isNotNull);
          final remount = action == 'disconnect-remount-unavailable';
          if (remount) {
            await t.tap(find.byTooltip('Back to settings'));
            await settleUI();
            await t.tap(find.byTooltip('Back to codes'));
            await settleUI();
            expect(tile, findsNothing, reason: 'real route unmount');
          }
          online = false;
          await session.forceRenew();
          await settleUI();
          expect(session.phase, NativeSessionPhase.offline);
          if (remount) {
            unreadableCatalog = true;
            await t.tap(find.byTooltip('Account & security'));
            await settleUI();
            await t.tap(find.text('Account & security'));
            await settleUI();
            expect(unreadableCatalogReads, greaterThan(0));
          }
          expect(t.widget<SwitchListTile>(tile).value, isTrue);
          expect(t.widget<SwitchListTile>(tile).onChanged, isNotNull);
          if (action == 'disconnect-catalog-unavailable') {
            unreadableCatalog = true;
            t.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
            t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
            await settleUI();
            expect(unreadableCatalogReads, greaterThan(0));
            expect(
              t.widget<SwitchListTile>(tile).value,
              isTrue,
              reason: 'a temporarily unreadable catalog must not assert Off',
            );
            expect(t.widget<SwitchListTile>(tile).onChanged, isNotNull);
          }
          await t.ensureVisible(tile);
          await t.tap(find.text('Offline authenticator codes'));
          await settleUI();
          expect(find.text('Turn off offline codes?'), findsOneWidget);
          expect(erases, isEmpty, reason: 'never erase absent confirmation');
          await t.tap(find.text('Cancel'));
          await settleUI();
          if (action.endsWith('unavailable')) {
            unreadableCatalog = false;
            verifiedCatalogMissing = true;
            t.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
            t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
            await settleUI();
            expect(readNegativeCatalog, greaterThan(0));
            expect(
              t.widget<SwitchListTile>(tile).value,
              isFalse,
              reason: 'an exact negative must still turn the switch Off',
            );
            expect(t.widget<SwitchListTile>(tile).onChanged, isNull);
            expect(erases, isEmpty);
          }
          await t.pumpWidget(const SizedBox.shrink());
          return;
        } else if (automatic) {
          expect(setting.value, isFalse);
          expect(setting.onChanged, isNull);
          expect(find.text('Turn off offline codes?'), findsNothing);
          expect(
            erases,
            isEmpty,
            reason: 'only the already-proven native loss erases',
          );
        } else if (bound) {
          expect(setting.value, isTrue);
          expect(setting.onChanged, isNotNull);
          await t.ensureVisible(tile);
          await t.tap(find.text('Offline authenticator codes'));
          await settleUI();
          expect(find.text('Turn off offline codes?'), findsOneWidget);
          expect(
            find.text('Sync when online'),
            hasPending ? findsOneWidget : findsNothing,
          );
          if (hasPending) {
            expect(
              find.textContaining('encrypted for upload only'),
              findsOneWidget,
            );
          }
          if (action == 'stale') stale = true;
          await t.tap(
            find.text(switch (action) {
              'keep' ||
              'keep-restart' ||
              'reenable' ||
              'reenable-ready-catalog' ||
              'reenable-ready-catalog-revoked' ||
              'reenable-ready-catalog-foreground-lost' => 'Sync when online',
              'discard' || 'discard-restart' || 'discard-live' => 'Discard',
              _ => 'Delete and turn off',
            }),
          );
          await settleUI();
          expect(
            erases,
            action == 'stale'
                ? isEmpty
                : [
                    {
                      'owner': owner,
                      'install': install,
                      'epoch': 0,
                      'keyId': 'a' * 32,
                      'queue': action.startsWith('discard')
                          ? 'discard'
                          : 'keep',
                    },
                  ],
          );
          final after = t.widget<SwitchListTile>(tile);
          expect(after.value, action == 'stale');
          expect(
            t.widget<SwitchListTile>(tile).onChanged == null,
            action != 'stale',
          );
        } else {
          expect(setting.onChanged, isNull);
          expect(erases, isEmpty);
        }
        expect(bearerCalls, 0);
        if (action == 'report') {
          expect(queuedReport, isTrue);
          expect(sent, isEmpty);
          expect(acknowledged, isEmpty);
          online = true;
          await session.forceRenew();
          await settleUI();
          expect(session.phase, NativeSessionPhase.signedIn);
          expect(sent, [notice]);
          expect(acknowledged, [
            {
              'owner': owner,
              'keyId': notice['keyId'],
              'installId': install,
              'generation': 1,
            },
          ]);
          expect(queuedReport, isFalse);
        }
        if (restart) {
          expect(uploaded, isEmpty);
          final generationsAtOff = nativeGenerations;
          if (!liveRecovery) await t.pumpWidget(const SizedBox.shrink());
          final beforeRestart = EncryptedWorkspaceDatabase.open(
            path: path,
            key: key(),
            owner: owner,
            install: install,
            epoch: 0,
            allowCreate: false,
          );
          expect(PendingAddStore(beforeRestart).list(), hasLength(1));
          if (fullQueue) {
            expect(
              DurableWorkspaceEdits(beforeRestart).read().pending,
              hasLength(1),
            );
            expect(
              DurableOrganizationOutbox(beforeRestart).pending(),
              hasLength(1),
            );
          }
          beforeRestart.close();
          online = true;
          if (liveRecovery) {
            await session.forceRenew();
          } else {
            await t.pumpWidget(root());
          }
          await settleUI();
          expect(
            uploaded,
            keepOnReconnect ? ['AAAAAAAAAAAAAAAAAAAAAA'] : isEmpty,
          );
          if (fullQueue) {
            expect(
              deliveredMetadata,
              keepOnReconnect ? {textOp, tagOp} : isEmpty,
            );
          }
          expect(nativeGenerations, generationsAtOff);
          if (keepOnReconnect) {
            final account = t.widget<BrowserAccountPage>(
              find.byType(BrowserAccountPage),
            );
            final bridge = account.bridge! as NativeSessionBridge;
            expect(session.phase, NativeSessionPhase.signedIn);
            expect(await account.cachedOrganizationRead!(owner), isNull);
            expect((await bridge.organize('GET', '')).status, 503);
            expect(
              (await bridge.organize(
                'PUT',
                jsonEncode({
                  'document': {
                    'tags': [
                      {'id': 'blocked-tag', 'label': 'Blocked tag'},
                    ],
                    'entries': [],
                  },
                }),
              )).status,
              503,
            );
            await expectLater(
              bridge.renameEntry(entry, 'Blocked rename'),
              throwsStateError,
            );
            expect(bridge.unsyncedCount, 0);
            liveOrganization = true;
            expect(
              (await bridge.organize('GET', '')).status,
              200,
              reason: 'retired storage restrictions do not block a fresh online response',
            );
          }
          if (reenabling) {
            await t.tap(find.byTooltip('Account & security'));
            await settleUI();
            await t.tap(find.text('Account & security'));
            await settleUI();
            expect(t.widget<SwitchListTile>(tile).value, isFalse);
            expect(t.widget<SwitchListTile>(tile).onChanged, isNotNull);
            await t.ensureVisible(tile);
            tapDone = true;
            await t.tap(find.text('Offline authenticator codes'));
            routinePullGate.complete();
            for (var i = 0; i < 30; i++) {
              await t.pump(const Duration(milliseconds: 100));
              if (find
                  .byKey(const Key('offline-setup-dialog'))
                  .evaluate()
                  .isNotEmpty) {
                sawSetupDialog = true;
              }
            }
            if (automatic) {
              expect(
                sent,
                isEmpty,
                reason:
                    'automatic loss never signs or queues a manual OFF notice',
              );
            } else {
              expect(sent, [notice]);
              expect(
                steps,
                ['enable'],
                reason: 'no server enrollment begin while the OFF report is unresolved',
              );
              overlapReport.complete(const SessionResponse(404, '{}'));
              await settleUI();
              expect(acknowledged, isEmpty);
              expect(
                queuedReport,
                isTrue,
                reason: 'old server did not acknowledge the notice',
              );
            }
            expect(steps, [
              'enable',
              'context',
              'context',
              'stepup-begin',
              'passkey',
              'enroll-begin',
              'enroll-finish',
              'confirm',
              'publish',
            ]);
            expect(
              sawSetupDialog,
              isTrue,
              reason:
                  'a manual enable shows the setup dialog even when a routine '
                  'pull was in flight at the tap',
            );
            if (reenableReadyCatalog) {
              expect(
                freshEntries,
                1,
                reason: 'one fresh authenticated successor snapshot while still in Settings',
              );
              if (backgroundSuccessorRead) {
                t.binding.handleAppLifecycleStateChanged(
                  AppLifecycleState.inactive,
                );
                await t.pump();
                heldSuccessorEntries.complete();
                await settleUI();
                expect(freshEntries, 1, reason: 'no hidden retry');
              }
              final mustRemainOff =
                  backgroundSuccessorRead || revokeSuccessorBinding;
              expect(rejectedSuccessorProofs, revokeSuccessorBinding ? 1 : 0);
              expect(freshCatalogReads, mustRemainOff ? 0 : greaterThan(0));
              if (mustRemainOff) {
                // A held successor read leaves the pull in flight, so the row
                // stays loading: it must never claim On, and an off switch is
                // equally fine. What it may not do is read On.
                final shown = find.byKey(const Key('offline-setting-toggle'));
                expect(
                  shown.evaluate().isEmpty ||
                      t.widget<SwitchListTile>(shown).value == false,
                  isTrue,
                  reason: 'a background successor read never turns the row On',
                );
              } else {
                expect(t.widget<SwitchListTile>(tile).value, isTrue);
                expect(t.widget<SwitchListTile>(tile).onChanged, isNotNull);
              }
              expect(find.byTooltip('Back to settings'), findsOneWidget);
              final reopened = EncryptedWorkspaceDatabase.open(
                path: path,
                key: key(),
                owner: owner,
                install: install,
                epoch: 1,
                allowCreate: false,
              );
              try {
                final fresh = NativeWorkspaceCache(reopened).read();
                if (mustRemainOff) {
                  expect(
                    fresh,
                    isNull,
                    reason: 'the late snapshot grants no successor cache',
                  );
                } else {
                  expect(fresh?.epoch, 1);
                  expect(fresh?.entries.map((row) => row.id), [entry]);
                }
              } finally {
                reopened.close();
              }
              await t.pumpWidget(const SizedBox.shrink());
              return;
            }
            expect(
              t.widget<SwitchListTile>(tile).value,
              isFalse,
              reason:
                  'confirmed enrollment without downloaded codes is still Off',
            );
            expect(
              nativeGenerations,
              generationsAtOff,
              reason: 'no old pending or snapshot code may be regenerated',
            );
          }
        }
        await t.pumpWidget(const SizedBox.shrink());
        if (hasPending) {
          final reopened = EncryptedWorkspaceDatabase.open(
            path: path,
            key: key(),
            owner: owner,
            install: install,
            epoch: reenabling ? 1 : 0,
            allowCreate: false,
          );
          expect(
            PendingAddStore(reopened).list(),
            action == 'keep' || reenabling || wrongRegistration || noWrappingKey
                ? hasLength(1)
                : isEmpty,
          );
          if (fullQueue) {
            expect(DurableWorkspaceEdits(reopened).read().pending, isEmpty);
            expect(DurableOrganizationOutbox(reopened).pending(), isEmpty);
          }
          if (action == 'auto-reenable') {
            expect(
              reopened.rolloverUploadOnly(
                previous: 0,
                discard: false,
                automaticReason: 'key_lost',
              ),
              {'local-fixturefixturefixture'},
            );
            expect(
              () => reopened.rolloverUploadOnly(previous: 0, discard: false),
              throwsFormatException,
            );
          }
          reopened.close();
        }
        return;
      }
      final read = t
          .widget<BrowserAccountPage>(find.byType(BrowserAccountPage))
          .localWorkspaceCodes!;
      final result = await read(owner);
      expect(result?.codes.map((item) => item.entryId), [entry]);
      expect(result?.current(), isTrue);
      final before = nativeGenerations;
      expect(await read('different-owner'), isNull);
      expect(nativeGenerations, before);
      otherWorkspace = true;
      expect(await read(owner), isNull);
      expect(nativeGenerations, before);
      expect(result?.current(), isFalse);
      otherWorkspace = false;
      final restored = await read(owner);
      expect(restored?.current(), isTrue);
      expect(
        result?.current(),
        isFalse,
        reason: 'a fresh proof cannot revive a revoked one',
      );
      final beforeBackground = nativeGenerations;
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        t.binding.handleAppLifecycleStateChanged(state);
      }
      await t.pump();
      expect(await read(owner), isNull);
      expect(nativeGenerations, beforeBackground);
      expect(restored?.current(), isFalse);
      expect(bearerCalls, 0);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}
