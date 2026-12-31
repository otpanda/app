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
| Not read yet | Spinner in the switch's place: the app has no answer yet, so it does not claim Off | `native_offline_setting_test.dart` (the row loads instead of claiming Off) |
| Off, actionable | Switch off, tappable | `native_root_offline_cold_codes_test.dart` (cold root, admitted workspace), `native_offline_setting_test.dart` |
| Off, not actionable | Switch off, disabled: offline, or the account state has not been read | same, plus the offline arms of the qualification |
| Tap, before the setup starts | Spinner in the switch's place, switch not tappable | `native_offline_setting_test.dart` (setup progress), `native_root_offline_cold_codes_test.dart` (reenable) |
| Setting up | Spinner in the switch's place for the whole enrollment and download | `native_offline_setting_test.dart`, `native_root_offline_cold_codes_test.dart` |
| On, ready | Switch on, and the "Works offline" tag on the session row | `native_root_offline_cold_codes_test.dart`, fresh-install qualification arm (screenshots) |
| Confirmed but no codes on this device | Switch off; the enrollment is not proof the codes are readable | `native_root_offline_cold_codes_test.dart` (late catalog, binding after enrollment) |
| Turned off | Switch off immediately, keys deleted locally, the server notice queued and sent quietly | `native_root_offline_cold_codes_test.dart` (off report unresolved, automatic loss) |

## The setup dialog

Opens only for a setup the user started, and never for an automatic one. It
opens on the toggle itself, before any stage, because a tap whose pull is
refused or finds nothing to fetch reaches no stage at all: waiting for the first
one left those taps with no dialog, which is the report that the popup sometimes
does not appear (fixed in a1.50). Dismissing it leaves the setup running; only
Cancel stops it.

| Phase | Title and body | Proven by |
| --- | --- | --- |
| Opened, before any stage, and verifying | "Setting up offline codes", "Verifying this device and its offline key." | `native_offline_setting_test.dart` (the dialog opens on the tap itself) |
| Declined before it starts | Nothing: the dialog closes itself, because no setup will run | `native_offline_setting_test.dart` (a setup that never announced leaves no dialog behind) |
| Listing | "Setting up offline codes", "Getting your N codes ready." | same |
| Downloading | "Setting up offline codes", "Downloaded N of M codes." | same |
| Saving | "Setting up offline codes", "Saving your codes on this device." | same |
| Waiting | "Setting up offline codes", "Still working. This can take a moment." | same |
| Ready | "Offline codes are ready", "This device can now generate its codes without a connection." | same |
| Failed | "Offline setup did not finish", with the reason and "Try again when connected." | same |
| Cancelled | "Setup cancelled", "Nothing was saved on this device." | same |

## The Codes card

The top of the Codes screen carries the same state as the row: live progress
while a setup runs, the reason and a retry when one failed, and the readiness
notice otherwise. An automatic setup reports here and never in a dialog.

| State | What the user sees | Proven by |
| --- | --- | --- |
| Setting up for the first time | One plain line, "Setting up offline codes on this device.", plus a bar. No stages, no counts | `browser_account_test.dart`, `native_root_offline_cold_codes_test.dart` |
| Routine sync on open, reconnect or top-up | Nothing at all: the device already has its codes | `browser_account_test.dart` |
| Failed | The reason in one line, with "Try again" | `offline_readiness_notice_test.dart` (a failed setup says why where the progress was) |
| Not ready, nothing to act on | Nothing: the page asks for a repair and stays quiet | `offline_readiness_notice_test.dart` (no setup has run yet) |
| Not ready after a completed setup | "Offline codes aren't ready on this device.": the app tried and the set is still unreadable | `offline_readiness_notice_test.dart` (a completed setup that still left codes unreadable) |

## The audit

The whole flow was walked against the standard, state by state, in both the row
and the Codes card. What it found:

**Fixed here.**

- *The tap showed nothing.* Between the tap and the first stage the row rendered
  the off switch, and after a completed setup it stayed greyed out until the
  screen was reopened. The row now keeps its loading state from the tap until the
  setup settles (#771).
- *A failed automatic setup said nothing.* No dialog is right for an automatic
  setup, but on failure the row returned to off and the only trace was the
  "aren't ready" notice, with no reason and nothing to do. The Codes card now
  shows the failure where the progress was, in one line with the reason and a
  "Try again" action (#774).
- *The row claimed Off before it knew.* Until the first readiness read returned,
  the row showed an off switch, so a slow mount flashed off then on, the same
  wrong-state flash as the reported flicker, at mount instead of at the tap. It
  now loads until the read has an answer (#775).

**Passes, checked rather than assumed.**

- Turning off is immediate and local: keys go, the server notice is queued and
  sent quietly, and a failed report never blocks the deletion.
- The setup dialog opens for every setup the user starts, on the toggle itself,
  so a quick setup with nothing to fetch still shows it and settles on its
  outcome instead of never appearing. It keeps one width across its states.
- Dismissing the dialog leaves the setup running; only Cancel stops it.
- The row is not tappable while a setup is in flight, and the spinner carries a
  semantics label.
- The switch reads On only for a confirmed, enabled enrollment whose codes are
  actually readable on this device, so "Works offline" never over-claims.

**Fixed after he opened a1.46.** The Codes card narrated every pull, including
the routine one the app runs on each open once the workspace is admitted, and it
did it in debug words: "The server listed 15 codes", "Downloaded 3 of 15",
"Saving the whole set to this device in one go", "The server asked us to slow
down". The card came in with #735 and was already in a1.44 and a1.45; a1.46 did
not add it, it just ran a pull on that open. Now the card is one plain line and
only appears while the device is being set up for the first time; routine syncs
show nothing. The setup dialog, which he asked for and which he starts himself,
keeps its counts in plain words ("Getting your 15 codes ready", "Downloaded 3 of
15 codes").

**Still open.**

- The "Offline codes aren't ready on this device" notice appeared in states the
  user could not act on: after a fresh sign-in, while a setup was still to come,
  and when offline codes were deliberately off. It now waits for a setup that
  ran to the end and still left the set unreadable (#776).
- "The server asked us to slow down" describes our infrastructure. The user only
  needs to know the setup is still going. Cosmetic, not filed.
