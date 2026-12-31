# UI/UX standard

How OTPanda UI work is designed, reviewed and proven before it reaches a phone.
Written after the Dec 30, 2026 report of a dead offline-codes switch: a control
that looked tappable, answered with a second of nothing, and stayed off. That is
the class of defect this document exists to stop.

It is deliberately short. It is a review standard, not a design system: tokens,
components and wording already live in the app.

## The rules

1. **Every control answers on the tap.** A control that looks interactive must
   produce visible feedback within a frame: a loading state, a disabled state
   with a reason, or the result. Silence is a defect, not a slow path.
2. **Show the real state, never a placeholder.** Loading until the truth is
   known, then the truth. Never render "off" for a state the app has not read
   yet, and never show a "not ready" message the user cannot act on.
3. **One state machine per control.** Enumerate every state of every control you
   touch: default, pressed, focused, disabled, loading, success, error, offline.
   Each one exists in code and is covered by a test. A missing state is the bug.
4. **Feedback belongs where the user is looking.** Background work reports at the
   top of the screen it affects; a modal is only for work the user started.
   Progress that can be dismissed keeps going after dismissal.
5. **The same thing looks and behaves the same everywhere.** Reuse the existing
   component, wording and rule. A new feature must not retype a rule that already
   exists elsewhere (the 6-8 digit offline regression came from exactly that).
6. **Plain words.** Labels are verbs ("Turn on", "Check again"). Messages say what
   happened and what to do next, never a bare code or an internal term.
7. **Nothing jumps.** Reserve space for values that arrive later. A row keeps its
   footprint while it loads, so the control never flickers between states.
8. **Never narrate the machinery.** Routine background work is silent. A
   message appears only for something the user asked for or something they can
   act on, and it says what they are getting, never what our system is doing:
   no servers, no syncs, no stages, no counts of internal work. "The server
   listed 15 codes" is a debug line that escaped, not a status.
9. **Accessible by default.** Body contrast at least 4.5:1 (3:1 for large text);
   touch targets at least 48dp; every icon-only control has a semantic label;
   layout survives 200% text scaling; motion honours the platform reduce-motion
   setting; color is never the only signal.

## The review pass

Run this on any diff that changes what a user sees or taps. Findings are reported
as **must fix / should fix / could improve**, each with the exact screen and the
smallest correction.

- **State matrix.** Every control touched, every state, and where it is proven
  (widget test name or screenshot). States with no row are unverified, not fine.
- **Screenshots.** A phone-width capture and one wide capture for each state that
  matters, including loading, empty, error and offline. A single happy-path
  screenshot is not evidence.
- **Tap-through.** Every interactive element gives visible feedback within one
  frame, including the ones that fail.
- **Read it aloud.** Every string, including errors and dialogs. Then read it
  again as someone who does not know what a server, a sync, a stage or a fetch
  is: if a word describes our machinery rather than what they get, rewrite it or
  delete the message.
- **Accessibility.** Contrast, target size, labels, text scaling, focus order.
- **Consistency.** Existing component and rule reused? Any one-off widget that
  should have been the shared one?

## The process

- A UI pull request carries its state matrix and its screenshot list in the
  description. Without them it is not reviewable, and it does not merge.
- Every interactive control gets a widget test that drives it through its states,
  including the failure paths. This is the mechanical guard: the dead switch had
  no test that tapped it and checked that anything happened.
- The offline setup flow is the reference implementation of this document. Any
  change to it updates the state matrix in `docs/offline-setup-states.md`.

## Sources

Distilled from, and adapted to a Flutter app reviewed by agents:

- Jakob Nielsen, [10 Usability Heuristics for User Interface Design](https://www.nngroup.com/articles/ten-usability-heuristics/) (NN/g, 1994, rev. 2024): visibility of system status, match with the real world, user control, consistency, error prevention, recognition over recall, error recovery.
- [design-review skill](https://github.com/julianoczkowski/designer-skills/blob/main/design-review/SKILL.md): mandatory rendered screenshots, responsive breakpoints, state checklist, prioritized must/should/could findings.
- [ui-ux-review skill](https://github.com/thiientv/godmode/blob/main/skills/ui-ux-review/SKILL.md): review the rendered interface rather than the source, separate verified from unverified visual claims.
- [design-checklist skill](https://github.com/Aboudjem/ui-ux-suite/blob/main/skills/design-checklist/SKILL.md): pre-launch checklist framing, accessibility basics (WCAG AA contrast, 44px targets, reduced motion).
- WCAG 2.2 AA success criteria for contrast, target size (24px minimum, 44px recommended) and text resizing.
