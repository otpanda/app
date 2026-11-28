# Alias feasibility fixture (UNRUN; measurement only, product alias format unchanged)

New file: runtime/RuntimeFixtureAliasFeasibility.kt (class FixtureAliasFeasibility). No shared file is edited. Manual integration, by the owner of the shared files:
1. Add the source to the compile lists (needs AndroidSeedVault, TotpCalculator, RuntimeFixture for FixtureFailure).
2. FixtureRunner: add `if (phase.startsWith("fa-")) FixtureAliasFeasibility(targetContext, ::emit).run(phase) else ...` and the import.
3. Phases in order, one process each: fa-length fa-enum fa-restart fa-floor fa-cleanup. Append to the run-fixture.sh loop and verify-log PHASES.
4. MIN_OKS: fa-length 4, fa-enum 2, fa-restart 4, fa-floor 2, fa-cleanup 1. The fa-length phase also prints RESULT alias-len N=accepted|rejected lines and RESULT attributable-form-162=accepted|rejected. They are measurements, not pass or fail: read them from the log. A verifier regex for them is optional.
5. It uses only the fixture prefix otpanda.fx.attr. and removes its own aliases.
It measures: accepted alias lengths, enumeration and owner/epoch filtering across a process restart, filtered delete read back by a fresh KeyStore, and that the listing carries no epoch floor once all aliases are gone (explicit limit).
