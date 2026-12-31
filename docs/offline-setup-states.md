# Offline setup: states and proof

The reference implementation of [docs/ui-ux.md](ui-ux.md). Every state the user
can see in the offline-codes flow, what they see, and what proves it. Update this
table in the same change as any edit to the flow.

The flow: a native client sets itself up at sign-in with no prompt, showing
progress at the top of the Codes screen. The Settings row is a readout with an
off/on switch; turning it on by hand runs a setup with a dialog that can be
cancelled; turning it off deletes this device's offline keys and reports it
quietly.

## The row

| State | What the user sees | Proven by |
| --- | --- | --- |
| Off, actionable | Switch off, tappable | `native_root_offline_cold_codes_test.dart` (cold root, admitted workspace), `native_offline_setting_test.dart` |
| Off, not actionable | Switch off, disabled: offline, or the account state has not been read | same, plus the offline arms of the qualification |
| Tap, before the setup starts | Spinner in the switch's place, switch not tappable | `native_offline_setting_test.dart` (setup progress), `native_root_offline_cold_codes_test.dart` (reenable) |
| Setting up | Spinner in the switch's place for the whole enrollment and download | `native_offline_setting_test.dart`, `native_root_offline_cold_codes_test.dart` |
| On, ready | Switch on, and the "Works offline" tag on the session row | `native_root_offline_cold_codes_test.dart`, fresh-install qualification arm (screenshots) |
| Confirmed but no codes on this device | Switch off; the enrollment is not proof the codes are readable | `native_root_offline_cold_codes_test.dart` (late catalog, binding after enrollment) |
| Turned off | Switch off immediately, keys deleted locally, the server notice queued and sent quietly | `native_root_offline_cold_codes_test.dart` (off report unresolved, automatic loss) |

## The setup dialog

Opens only for a setup the user started, on its first real stage, and never for
an automatic one. Dismissing it leaves the setup running; only Cancel stops it.

| Phase | Title and body | Proven by |
| --- | --- | --- |
| Verifying / listing | "Setting up offline codes", then "The server listed N codes." | `native_offline_setting_test.dart` |
| Downloading | "Downloaded N of M codes." | same |
| Saving / waiting | "Saving the whole set to this device in one go." / "The server asked us to slow down." | same |
| Ready | "Offline codes are ready", "This device can now generate its codes without a connection." | same |
| Failed | "Offline setup did not finish", with the reason and "Try again when connected." | same |
| Cancelled | "Setup cancelled", "Nothing was saved on this device." | same |

## Gaps found by applying the standard

- **Must fix, in flight.** The row showed off between the tap and the first stage,
  and greyed out after a completed setup until the screen was reopened. Fixed by
  #771 (the row stays loading from the tap until the setup settles).
- **Should fix.** An automatic setup that fails tells the user nothing. No dialog
  is correct, but the row returns to off and the only trace is the Codes-screen
  "not ready" message, which gives no reason and no action. It should end the
  top-of-Codes progress with a one-line reason and a way to retry.
- **Should fix.** The row renders "off" until the first readiness read resolves,
  so a cold or slow mount can flash the wrong state before the truth arrives.
  The read has no value yet, which is a loading state, not "off".
- **Should fix.** The "Offline codes aren't ready on this device" message still
  appears in states the user cannot act on. Tracked by #758, which stays open
  until the message only fires for a real, actionable problem.
- **Could improve.** "The server asked us to slow down" describes our
  infrastructure. The user only needs to know the setup is still going.
