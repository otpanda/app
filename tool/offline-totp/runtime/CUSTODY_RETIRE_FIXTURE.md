# Custody retirement fixture (UNRUN until a CI emulator executes it)

New file: runtime/RuntimeFixtureCustodyRetire.kt (class FixtureCustodyRetire). It does not replace or edit any shared fixture, runner or verifier file. Integration is manual, by the owner of the shared files:

1. Compile: add `"$root/runtime/RuntimeFixtureCustodyRetire.kt"` to the K2JVMCompiler source list in run-fixture.sh (and the fixture compile line in check.sh). It needs only the sources the V4 fixture already needs (AndroidSeedVault, OwnerStateFileStore, StrictStateDir, AndroidStateIo, NativeCustody with the retirement candidate, RuntimeFixture for FixtureFailure).
2. Dispatch: in FixtureRunner.onStart, before the other prefixes, add `if (phase.startsWith("cr-")) FixtureCustodyRetire(targetContext, ::emit).run(phase) else ...` and `import org.otpanda.totp.FixtureCustodyRetire`.
3. Phases, in this order, one instrumentation process each: cr-provision cr-capture cr-restart cr-replay cr-orphan cr-cleanup. Append them to the phase loop in run-fixture.sh and to PHASES in verify-log.py.
4. MIN_OKS for verify-log.py: cr-provision 2, cr-capture 5, cr-restart 5, cr-replay 4, cr-orphan 4, cr-cleanup 1 (each END line also carries its exact count).
5. The fixture uses fixture-only owners and its own directory (noBackupFilesDir/fx-custody-retire); it never touches the production custody directory. cr-cleanup removes everything it created.

What it proves on the emulator image only: real Keystore containsAlias readback after delete with a fresh KeyStore instance, a capture that deletes nothing physical, a post-capture newer-epoch key left alone, a receipt that survives process restarts and replays.
Explicit limits it shows rather than hides: an interrupted-provision orphan key is NOT covered by the retirement proof (cr-orphan), and an owner never seen completes at once with nothing captured, which proves nothing about earlier history (cr-replay). It grants no purge authority and does not claim hardware level or power-loss behavior.
