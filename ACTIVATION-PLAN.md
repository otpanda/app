# #623 activation plan (local work notes)

Goal: after an exactly confirmed Android sign-out, discard the offline copy (encrypted
workspace, pending queue, wrapping key, custody) in regular builds, deny-first, with no
replay of old pending edits on a cold reopen. No backend, Cloudflare, GitHub settings or
device asks. Reviewer first; no merge from this task.

Decision of record (parent, Dec 27 08:21): do NOT merge the dormant 74-commit chain. It
implements the same native sign-out layer as shipped #704 with disjoint symbols
(AndroidRegistrationWriterFence / AdoptedRegistrationWriterLease / LogoutTerminalScope /
ProtectedLogoutTerminalReceipt vs AndroidLogoutProcessLease / AndroidRegistrationRetirement /
AndroidRegistrationWriters / AndroidNativeCredentialDenial / VerifiedLogoutTerminal). Merging
would leave two live writer fences, lease models and terminal records. Port only what main
genuinely lacks (candidates: successor/READY reservation lineage, retirement verifier), each
on its own merits.

Main already contains the whole erase chain; it is gated off in regular builds:
- `lib/native/native_logout_recovery.dart` - deny-first state machine: prepareIfAbsent ->
  dispatch live signed logout (must be 204) -> replaceExact(prepared->confirmed) -> deny+erase
  -> finish credentials -> clearExact. PREPARED is left intact on restart (no side effects).
- `lib/native/android_logout_journal.dart` - channels `app.otpanda/logout-recovery` and
  `app.otpanda/native`.
- `tool/android-native/main/SeedCustodyHost.kt` - logoutDeny, logoutRemoveAfterWriterClose
  (wrapping-key fence `WrappingKeyHost.isFencedForLogout`), logoutFinishCredentialAfterStorage,
  successor preflight/stage.
- `tool/android-native/main/AndroidLogoutWorkspaceStorage.kt` - denyFromConfirmedJournal,
  removeFromConfirmedJournalAfterClose (deleteAndVerify + noOpenWorkspaceDescriptors +
  removeConfirmedLogoutSeeds).
- `tool/android-native/main/MainActivity.kt` - captureRegistrationForSignOut,
  isSignOutRegistrationCurrent, beginExactNativeSignOut, finishExactNativeSignOut,
  retireRegistrationAfterReceipt, logoutFinishCredentialAfterStorage.
- Server: `/auth/native/logout` with a signed server nonce already exists
  (/tmp/api-src/src/native-http.js, src/native-sessions.js verified/renew/logout).

Gates to change (Dart, lib/native/native_root_io.dart). Introduce
`bool get _protectedLogoutActive => Platform.isAndroid;` and keep
`_usesProtectedLogoutFixture => _logoutQualificationEnabled()` only for fixture substitution.
Per-site decisions (line numbers as of 401f01da):
- 345 `_offScopeReady`: use `_protectedLogoutActive` (boot-settled + not blocking).
- 538 `_resumeConfirmedGrantLogoutSuccessor`: `_protectedLogoutActive`.
- 993 `_admitWorkspace`: `_protectedLogoutActive`.
- 1108 eligible successor readback: `_protectedLogoutActive`.
- 1267 `_resumeProtectedLogout`: `_protectedLogoutActive` (run journal settlement on Android).
- 1346/1351 boot readiness: `_protectedLogoutActive`.
- 1397 ordinary selection capture: currently runs when NOT fixture. Must keep running in
  regular builds -> remove the gate (always capture), NOT switch to _protectedLogoutActive.
  Verify `captureOrdinarySignOutSelection` is safe with no mounted workspace first.
- 1474 sign-out flow selection: protected path when `_protectedLogoutActive`.
- 1498 post-erase scope==null handling: `_protectedLogoutActive`.
- 1781 `_lockChanged`, 2255 `_resumeSeedStatus`, 2289 lifecycle: `_protectedLogoutActive`.
- 1835 fixture HTTP, 1945 fixture status transport: keep `_logoutQualificationEnabled()`.
- 1989/1993 successor preparation callbacks: `_protectedLogoutActive`.
- 2195 `_configureProtectedLogout()`: `_protectedLogoutActive`.

Gates to change (Kotlin):
- MainActivity: `logoutQualification` currently = debuggable && (ranchu|goldfish). The real
  path must run on every device: readCurrentDeviceForHost -> activeDevice(), the
  credential-mutation pending check, retireRegistrationAfterReceipt,
  logoutFinishCredentialAfterStorage, and registering the logout-recovery draft route.
  Keep the emulator check only where it exists to protect the synthetic fixture.
- SeedCustodyHost: `qualification` = debuggable && emulator gates ordinaryMutationAllowed,
  the confirmed-record readback (line ~51), successor staging (line ~202) and the engine/
  workspace claim guards. The deny-first paths become the real paths; the engine-claim
  lifetime guards stay.

Evidence owed in the candidate:
- Refused, ambiguous, unrelated-session and same-count pending-change outcomes never delete.
- Proved sign-out cannot replay old pending edits on cold reopen.
- Fixture qualification lane still passes unchanged.
- Exact-tree CI (all workflows) green; no merge.

State: /tmp/otp623-main = branch local/623-activation at 401f01da. /tmp/otp623-on-a131 merge
attempt deleted at the parent's instruction; the dormant chain branches are untouched.

## Progress log

### Run 1 (Dec 27 08:24)
- Dart half applied in lib/native/native_root_io.dart: added
  `bool get _protectedLogoutActive => Platform.isAndroid;` next to the existing fixture
  getter, and switched the 15 flow/boot/admission sites (345, 538, 993, 1108, 1267, 1346,
  1351, 1474, 1498, 1781, 1989, 1993, 2195, 2255, 2289) from `_usesProtectedLogoutFixture`
  to `_protectedLogoutActive`. Fixture substitution sites (1839 fixture HTTP, 1949 fixture
  status transport) still use `_logoutQualificationEnabled()`. Site 1401
  (captureOrdinarySignOutSelection) deliberately left as `!_usesProtectedLogoutFixture`
  because it already runs in regular builds and stopping it would regress shipped #704.
- `flutter analyze`: clean, before and after the edit.
- NOT DONE: the native half. MainActivity `logoutQualification` and SeedCustodyHost
  `qualification` still gate the real path to emulators, so this tree is INTERMEDIATE: on a
  real device Dart would drive the protected flow while the native steps still answer
  notImplemented/UNAVAILABLE. Do not build, push or open a PR from this state. Commit is
  marked WIP for that reason.

### Run 1 continued (08:25)
Native half applied on top of the Dart half:
- MainActivity.kt: deleted the `logoutQualification` property (debuggable && ranchu/goldfish) and made
  its five uses unconditional: readCurrentDeviceForHost -> logoutCredentials.activeDevice(), the
  credential-mutation pending check, retireRegistrationAfterReceipt, logoutFinishCredentialAfterStorage,
  and registering the `app.otpanda/logout-recovery` draft route.
- SeedCustodyHost.kt: deleted the State `qualification` property and made its four behavioural uses
  unconditional (ordinaryMutationAllowed deny-first check, localUseAllowed confirmed-record readback,
  authorizedLogoutGrant, successor preflight/stage). The engine/workspace claim lifetime guards
  (qualificationEngineClaimed, qualificationWorkspaceStarted) are untouched - they are process-lifetime
  guards, not emulator gates.
- tool/android-registration-retirement/check.py: the source-structure gate at line 46 split on
  `if (logoutQualification && call.method in credentialMutations)`; it now splits on
  `if (call.method in credentialMutations)`. Check still PASSES.

Verification status:
- flutter analyze: clean (before and after both halves).
- tool/android-registration-retirement/check.py: PASS.
- NOT RUN: Kotlin JVM compile (needs KOTLIN_LIB/KOTLIN_STDLIB), flutter tests (native-asset build
  fails in this sandbox: clang present at /tmp/otp493-clang but the flutter_zxing hook build fails),
  Android build, emulator qualification lane. All of those are CI's job on the exact tree.
- The tree is now coherent (both halves) but UNVERIFIED beyond analyze + the structural check. Do not
  push until the CI suite has run on it.

### Open questions to settle before this goes to the reviewer
1. Accounts with no native device registration (e.g. a session created on web and used on
   Android): does `_protectedSettingsSignOut` still settle them? It captures through
   `captureSignOutRegistration` and the protected journal, which need a native registration.
   If it refuses, ungating would regress sign-out for those users. Check the capture/replay
   paths and the `scope == null` branch at the post-erase site.
2. `captureOrdinarySignOutSelection` (site 1401) still runs in regular builds and is skipped
   only in the fixture. Confirm it is still wanted now that the protected path also captures,
   or whether it should be removed from the regular path instead of left as-is.
3. The fixture lane (`OTPANDA_LOGOUT_QUALIFICATION`) must keep passing unchanged - it is the
   only installed-device evidence the erase path has.
