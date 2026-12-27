#!/usr/bin/env python3
"""Check MainActivity wiring. This does not prove Android OS behavior."""
from pathlib import Path

root = Path(__file__).resolve().parents[1]
main = (root / 'android-native/main/MainActivity.kt').read_text()
for method, boundary in {
    'phonePendingWrite': 'mutate', 'phonePendingClear': 'mutate',
    'phoneRequestBegin': 'mutate', 'phoneRequestAdopt': 'completeDevicePublication',
    'ensureKey': 'mutate', 'beginNewKey': 'mutate',
    'commitNewKey': 'completeDevicePublication', 'discardNewKey': 'mutate',
    'deleteKey': 'mutate', 'writeDeviceId': 'beginDevicePublication',
    'clearDeviceId': 'completeDevicePublication',
}.items():
    line = next(line for line in main.splitlines() if f'"{method}" ->' in line)
    assert f'registration.{boundary} {{' in line, method
for method in ('sign', 'phoneRequestSign'):
    line = next(line for line in main.splitlines() if f'"{method}" ->' in line)
    assert 'registration.readRegistration' in line and 'registration.mutate' not in line, method
callback = main.split('SeedCustodyHost.verifiedLogoutTerminal(this, token, ticket, step, done = { result.success(it) }) { terminal ->', 1)[1]
assert callback.index('logoutRecords.confirmed()') < callback.index('logoutCredentials.terminal(current)') < callback.index('registration.retire(ticket') < callback.index('AndroidLogoutCredentialRetirement(logoutCredentials).finish(exact)')
assert 'else if (ticket == null || !terminal.originalTicket)' in callback
assert 'store().containsAlias(pendingAlias())' in main.split('private fun readRegistrationIdentity()', 1)[1].split('private fun retireRegistrationAfterReceipt', 1)[0]
writers = (root / 'android-native/main/AndroidRegistrationWriters.kt').read_text()
adapter = writers.split('fun removeMatchedRegistration', 1)[1].split('fun identity', 1)[0]
assert adapter.count('deleteEntry(') == 1 and 'deleteEntry(old.alias)' in adapter
assert adapter.index('.remove("device_id").remove("active").commit()') < adapter.index('deleteEntry(old.alias)') < adapter.index('containsAlias(old.alias)')
worker = (root / 'android-native/main/SeedCustodyHost.kt').read_text()
ordinary = worker.split('internal fun retireOrdinaryRegistration', 1)[1].split('fun register', 1)[0]
assert ordinary.index('AndroidRegistrationWriters.guard.retire') < ordinary.index('releaseColdSignOutSelection') < ordinary.index('released && AndroidRegistrationWriters.removeMatchedRegistration') < ordinary.index('main.post')
assert 'invalidate(' not in ordinary
assert ordinary.index('withLogoutStep(step') < ordinary.index('AndroidRegistrationWriters.guard.retire')
assert 'onPreEngineRestart()' in main and 'override fun onEngineWillDestroy() = detachEngineLease()' in main
assert 'logoutLease.begin(engine, ticket)' in main and 'logoutLease.enqueue(engine, ticket)' in main
assert worker.index('logoutLease.claim(step)') < worker.index('WrappingKeyHost.fenceAndDrainForLogout(ns, token, ::done)')
status_methods = worker.split('private val seedStatusMethods = ', 1)[1].split('internal fun register(', 1)[0]
for method in ('syncRetryPending', 'syncDiscoverOwners', 'syncStatusKeyId', 'syncStatusSign', 'syncStatusApply'):
    assert f'"{method}"' in status_methods
status_entry = worker.split('MethodChannel(messenger, "app.otpanda/seed-custody")', 1)[1].split('MethodChannel(messenger, "app.otpanda/workspace-admission")', 1)[0]
assert status_entry.index('logoutLease.policy(current)') < status_entry.index('seedStatusEngine = engine')
dispatch = worker.split('private fun dispatch(', 1)[1]
assert dispatch.index('worker.execute') < dispatch.index('logoutLease::claimSeedStatusWork') < dispatch.index('State(app)') < dispatch.index('logoutLease.completeSeedStatusWork(statusWork)')
deny = worker.split('"logoutDeny" -> {', 1)[1].split('"logoutRemoveAfterWriterClose"', 1)[0]
assert 'liveLogoutReservation.stillOwns(record, ticket)' in deny
assert 'liveLogoutReservation.stillOwns(it, ticket)' in worker.split('fun terminalLogout', 1)[1].split('private var explicitSuccessorAttempt', 1)[0]
gate = main.split('if (logoutQualification && call.method in credentialMutations)', 1)[1].split('when (call.method)', 1)[0]
assert 'deniesExactLiveRegistration()' in gate and 'logoutRecords' not in gate
credentials = (root / 'android-native/main/AndroidDurableLogoutCredentials.kt').read_text()
exact_gate = credentials.split('fun deniesExactLiveRegistration()', 1)[1].split('fun activeDevice()', 1)[0]
assert 'cell.read()' in exact_gate and 'AndroidNativeCredentialDenial' in exact_gate
assert 'denial.denies(currentDevice(), currentAlias(), ::fingerprint)' in exact_gate and 'logoutRecords' not in exact_gate
print('PASS Android shared registration writer and bound exact-retirement source checks')
