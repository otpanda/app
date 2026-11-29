# Desktop key custody (stage 1)

Not enabled: `DesktopPlatform.authReady` stays false until the root composes the
phone requester. This directory holds only the custody layer.

Tiers are fixed when a key is created and recorded with it. They come from OS
attributes of the created key (Windows `Impl Type` property plus a failed
private-key export, macOS token attribute plus a failed private-key export).
There is no implicit upgrade or downgrade: a key keeps its recorded tier, the
manifest pins its backend, and a different facility is never tried for an
existing key.

| OS | Key | Tier |
| --- | --- | --- |
| Linux | scalar in Secret Service, signed with pointycastle | osEncrypted |
| Windows | CNG key, TPM provider if it makes one, else software KSP | hardware only if the key reports it, else osProtected |
| macOS | SecKey, Secure Enclave tried first | hardware only if the key reports it, else osProtected; keychain scalar fallback is osEncrypted |

Limits, stated plainly:
- Dart cannot wipe memory. Signing on Linux (and the macOS scalar fallback)
  loads the scalar into managed memory. No zeroing is claimed.
- Pointycastle signing is not constant time. The software tier has no timing
  guarantee.
- A same-user process can read an osEncrypted key while the keyring is unlocked.
- Durability: after each manifest write the file and directory are fsynced
  (F_FULLFSYNC on macOS, write-through rename on Windows). Keys are deleted
  only after a confirmed barrier. Only the OS call result is observed, not a
  real power cut.
- Files are 0600 in a 0700 directory on POSIX. Windows uses the inherited
  per-user AppData ACL; none is set here.
- Import journal: plaintext JSON of seed-free recovery metadata (owner id,
  device id, nonce, admission id, count, outcome). It is not secret by its own
  contract; whether the nonce and admission id are server capabilities is for
  the owner of that contract to confirm.
- Windows and macOS code is compile-checked only until CI runs it.
- State format v1 (manifest `v:1`, `phoneBase`) is private and unreleased, so
  no migration exists or is needed; any released format change needs one.
- Files are created empty, chmod 0600, then written. A chmod the OS refuses
  throws `custody_permissions` and nothing is written. The state directory is a
  dedicated `otpanda-desktop-custody` child of the app support directory.
- macOS: file barrier needs fsync AND F_FULLFSYNC to succeed. Directory
  F_FULLFSYNC is attempted but not required (support on a directory descriptor
  is unproven); directory fsync is required. If the macOS CI shows the file
  barrier never succeeds, key garbage collection simply never runs (keys are
  retained, not lost).
- Windows: no observable directory sync. Durability depends on the write-through
  rename succeeding.
