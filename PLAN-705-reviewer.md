# #705 reviewer points (head 1bb7f58) - implementation plan

Repo: otpanda/app, branch 623-activation, clone /workspace/app705.
No local Flutter/Dart toolchain in the workspace box: verification is via the repo's CI checks on the pushed head (as before, 14 checks green at 1bb7f58).

## (A) Android sign-out breaks with no mounted offline workspace (default)
lib/native/native_root_io.dart: `retireExact()` routes every Android sign-out to
`_protectedSettingsSignOut`, whose first guard is
`if (_protectedLogoutRunning || scope == null || scope.owner != _onlineOwner) return unconfirmed;`
With no offline workspace mounted `workspace.scope == null`, so sign-out returns
unconfirmed and no server call happens at all.
Fix: keep the protected journal path only when there is a mounted scope; otherwise
fall through to `_ordinarySettingsSignOut` (which does the server logout and
handles a null scope). Concretely, the ternary becomes
`_protectedLogoutActive && scope != null ? protected : ordinary`,
and the same "scope == null" condition is honoured by the other protected gates
that already test `_protectedLogoutActive` (lines ~342, ~990, ~1347, ~1782, ~2256):
those gates only need the protected path when a scope can exist, so add
`&& workspace.scope != null` where the gate would otherwise strand a
workspace-less boot (verify each site; do not blanket-change).
Also `_configureProtectedLogout()` should not be installed when there is no
offline workspace at all.

## (B) SeedCustodyHost.registerLogoutDraft processOwner never resets
tool/android-native/main/SeedCustodyHost.kt:360-370:
`val processOwner = !qualificationEngineClaimed; qualificationEngineClaimed = true`
is set once per process and never cleared, so a second engine (after hot restart
or a new Flutter engine) is treated as a non-owner for the life of the process.
Fix: tie ownership to the engine lease - clear `qualificationEngineClaimed` when
the owning engine's lease is retired (the `currentEngine()` callback already
reports the live engine), so the next engine becomes process owner. Add a Kotlin
test (or the existing host test harness) for the second-engine case.

## (C) Stale captureOrdinarySignOutSelection token
SeedCustodyHost.kt:267 `private var ordinarySelection: OrdinarySelection? = null`
is set at :298 and cleared only on the matching retire (:314-315). A captured
selection that is never retired survives a process-sign-out attempt and can be
matched by a later ticket. Fix: clear `ordinarySelection` when its binding is no
longer live (scope invalidated, owner changed, or the ordinary path abandoned),
and on registration replacement, so a stale token cannot authorise anything.

## (D) Unsettled journal needs a user-visible explanation
A confirmed-but-unsettled journal currently leaves the UI blocked
(`protectedLogoutBlocking`) with no explanation. Fix: surface a short, plain
sentence in the sign-out/blocked surface that says the sign-out is still being
finished on the device and what the user can do (wait / retry), reusing the
existing blocked-state presentation in lib/native/native_app.dart:355-365.

## Tests to add
- no-workspace: Android sign-out with `workspace.scope == null` reaches the server
  (ordinary path) instead of returning unconfirmed.
- second-engine: registerLogoutDraft after the first engine's lease ends makes the
  new engine the process owner.
- stale ordinary selection: a captured selection that is never retired cannot be
  matched by a later ticket.
- unsettled journal: the blocked surface carries the explanation string.

## Then
Push to 623-activation, confirm CI green, send the parent the new head + summary
for review. PR #705 stays draft until the parent says otherwise.

## Progress log
- (A) DONE in working tree: `retireExact` now takes the protected journal path only
  when `_protectedLogoutActive && scope != null`; a workspace-less Android install
  falls through to `_ordinarySettingsSignOut`, which handles a null scope and does
  the server logout. Still needed: the no-workspace test.
- (B)(C)(D): not started.
