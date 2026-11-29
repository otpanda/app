# Export lifecycle qualification (debug only, emulator only) - UNRUN until an API 34 emulator executes it

Question: when the real Credential Manager sheet is shown by the real PasskeyHost during an export, which lifecycle states does the app receive, and does ExportCodesPage (with the
inactive/resume-wait fix) complete (save once or show QR), cancel on a real leave (HOME), and cancel on BACK, without saving or rendering anything unless the app is resumed?

Real: engine, MainActivity lifecycle hooks, PasskeyHost + Credential Manager, ExportCodesPage and its lifecycle guard. Fixture (never production): `SyntheticProviderService` (throwaway key, no
biometric), the entry source (`_FixtureSource`: two synthetic entries after the real passkey call returns, no server, no seal, assertion is not verified) and the saver (logs name and length only,
no SAF chooser, so the post-save message and ExportFileHost are NOT covered). Dart taps the tile through the real gesture pipeline; adb drives the system sheet.

Run: `tool/android-export-lifecycle-qualification.sh OUT` (boot an API 34 google_apis emulator first, `tool/bootstrap.sh` done). Evidence: fixture.log, shots/*.png, ui-*.xml, window-*.txt,
logcat-*.txt. Pass/fail only from `verify-export-log.py`. `selftest.py` tests the verifier on synthetic text. `check.py` is a source guard.

Scenarios: export_file_select (Aegis, pick the fixture passkey: exactly one save after the passkey returns, only when Dart lifecycle is resumed), export_qr_select (QR appears only when resumed),
export_file_home (HOME during the sheet: no save, no QR, Dart sees paused/hidden then resumed), export_file_back (BACK on the sheet: cancelled, nothing saved).
The log prints a FACT line per scenario with the Dart lifecycle states seen during the passkey step and the native onPause/onStop/onResume order. If the sheet takes the app to hidden/paused,
the page correctly discards the result, and with EXPECT_COMPLETION=1 (default) the run FAILS: that is the case where the user-visible bug would remain. EXPECT_COMPLETION=0 gates safety only.

Scope of a pass: emulator + THIS fixture provider. NOT Google Password Manager, Samsung, a physical phone, biometrics, the sealed export route, or the SAF chooser.
Edits outside this folder: LockPromptHostActivity.kt gains `mode=export` (driver channel only, debug source set). Nothing under lib/ or tool/android-native/.
