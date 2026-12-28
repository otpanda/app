# Release scheme

Versions look like `v1.0.0aM.K`. `1.0.0` is the first official release; until then every release is an alpha of it.

- **Milestones** carry the full version they lead to: `v1.0.0a1`, `v1.0.0a2`, ... Never the short form (`a1`), because a later version such as `v1.1.0a1` would clash with it. Each milestone holds the issues to resolve for that step.
- **Incremental releases** toward milestone `v1.0.0aN` are `v1.0.0a(N-1).k`: `v1.0.0a0.1`, `v1.0.0a0.2`, ... toward `v1.0.0a1`. Each resolves one or a few issues from the next milestone.
- When every issue in milestone `v1.0.0aN` has been verified by the project owner, release `v1.0.0aN.0` and mark the milestone complete. The next milestone is `v1.0.0a(N+1)`.
- Issues are never closed by the person who fixed them. A merged fix gets a comment and the `awaiting user verification` label. Only the owner closes an issue after verifying it himself.
- Old tags and releases (`v0.1.0-alpha.*`) are kept. The new scheme starts at `v1.0.0a0.1`.

## How versions map to builds

The release workflow runs when a release is published for a tag that is `vX.Y.Z` optionally followed by a suffix that does not start with a digit or dot (`v1.0.0a0.1`, `v0.1.0-alpha.35`). A four-part tag such as `v1.0.0.1` is rejected.

- Android: `versionName` is the full tag without `v` (`1.0.0a0.1`). Both normal APK flavors use `tool/android-release-version-code.sh`: release runs through 84 keep `2026112600 + run number`; from run 85, the code is `2026112700 + 100 × (run number - 85)`. This leaves room between normal codes for separately verified diagnostic APKs. Tag text does not set Android upgrade order. A normal build can update an older build in place when the package and signer match and the version code increases. The gaps reserve capacity only; this release workflow does not issue diagnostics.
- Web, Windows, macOS, Linux: the build name is the leading numeric `X.Y.Z` of the tag (`1.0.0`), the build number is the run number, and the full version is passed as `APP_VERSION` and shown in About.
- Browser extension: its manifest version is the fixed `0.0.1` in `tool/extension/package.mjs`, not derived from the tag.

## Pre-release checklist: client releases that depend on new API behavior

A client that sends what the deployed API rejects breaks sign-in in the field; this is what broke a1.4. Before publishing any client release whose changes need new API behavior:

1. **Record the minimum compatible API version.** The client PR that introduces the dependency names the lowest API version that accepts it (for example "needs API v0.1.47 or later"), and the release notes of the first client release carrying it repeat that version.
2. **Confirm that API version is actually deployed to production, by probing production.** A merge to `main`, a tag, or a published API release is not proof: the API deploys only when its release workflow finishes. Probe a production endpoint for the new behavior. If production is behind, deploy the API first or hold the client release.
3. **Verify both the candidate client and the previous supported client work against production.** Exercise the changed path on the candidate build against production, and check the previous supported client version still works against the same production. Both must pass before publishing.

## Signing key changes

A release signed with a different key than the previous one cannot be installed over it, so the installed acceptance cannot prove an in-place upgrade. `tool/release-android-identities.sh` accepts the retired signer only on the previous release, requires the pinned release signer on the candidate, and records `repair-out/signer-transition.txt` with `transition=yes|no`. When it says `yes`, `tool/verify-release-immediate-upgrade.sh` proves the cutover instead: the previous build is removed deliberately, the candidate installs fresh, its version name and code are checked, and it must start without the previous build's data.

The acceptance refuses to run when `repair-out/signer-transition.txt` is missing, so the release gate's own self-tests cover both answers and the refusal: `tool/test-release-immediate-sequence.sh` proves an in-place upgrade when the record says `no`, the cutover when it says `yes`, and a refusal when the record is absent. Those self-tests also run in `Shared app checks and preview`, so a broken gate fails a pull request instead of a published tag.

Two association files name this app's signing certificates. A key change must update both before a passkey sign-in works on the new build, and both keep the retired fingerprint beside the new one until the owner confirms he is signed in on the new key:

- `https://otpanda.github.io/.well-known/assetlinks.json` — served from the repo `otpanda/otpanda.github.io`, and the one passkeys depend on: the passkey RP ID is `otpanda.github.io` (`lib/native/native_passkey.dart`). That repo deploys Pages only when a release is published there.
- `https://otpanda-api.abrahammurciano.workers.dev/.well-known/assetlinks.json` — served by the API from `NATIVE_ASSET_FINGERPRINTS` in `wrangler.jsonc`, for app links.

Remove the retired fingerprint from both only after the owner confirms he is signed in on a build signed with the new key.

## Diagnostic builds

A build for the owner to try on his phone comes from **Diagnostic APK from an approved commit** (`.github/workflows/diagnostic-apk.yml`), a manual dispatch that takes a full 40-character commit SHA, builds that exact commit with the release key, checks the keystore certificate against `tool/diagnostic-apk/release-signer.sha256`, and uploads one APK plus its `.sha256` as an Actions artifact. It publishes nothing: no release, no tag, no upload anywhere else. Because it is signed with the release key and takes its version code from the same formula the release uses, it installs over the release that preceded it and the next release still gets a higher code.

The a1.16 diagnostic harness is retired. It signed with the same secrets as the release and proved its build by upgrading an a1.16 baseline in place, but that baseline is signed with the retired key, so after the signing-key change it could only sign a build it could never install over its own baseline.

## Temporary Mac runner policy

Use **Desktop verification verdict** for PR readiness and **Desktop release verdict** for the desktop release outcome. The verdict can warn and pass only when Linux and Windows succeeded and the exact workflow attempt shows the Mac job was canceled without an assigned runner or any steps. This includes manual cancellation before assignment. Failure, post-assignment cancellation, and missing or ambiguous evidence do not pass. A warning does not supply a Mac package. No gate or publish job for the other platforms depends on Mac.

GitHub may still show the raw Mac job and the overall workflow as cancelled or failed. The verdict is a separate check and cannot run when GitHub cancels the entire workflow before scheduling it. There is no change to repository settings. When native desktop validation begins, remove this exception and require Mac success again (Ref #595).
