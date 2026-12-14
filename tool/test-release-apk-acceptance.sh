#!/usr/bin/env bash
# Focused synthetic tests for the ANR-hardened sign_in readiness logic in
# tool/release-apk-acceptance.sh. No emulator, device, network or release
# assets: adb, java and sleep are shimmed with fakes that serve canned UI
# dumps, so the readiness decision is exercised exactly as the script makes
# it. Run from anywhere: bash tool/test-release-apk-acceptance.sh
set -uo pipefail
cd "$(dirname "$0")/.."
REPO=$(pwd)

fail(){ echo "FAIL: $*" >&2; [ -n "${LASTLOG:-}" ] && { echo "--- sign_in log ---" >&2; tail -20 "$LASTLOG" >&2; }; exit 1; }
pass(){ echo "PASS: $*"; }

write_anr_xml(){
 # The CI emulator's recurring state: a Pixel Launcher "isn't responding"
 # dialog covering the app, with a Wait button to tap.
 cat > "$1" <<'XML'
<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.android.launcher3" bounds="[0,0][1080,2400]"><node text="Pixel Launcher isn't responding" resource-id="android:id/message" class="android.widget.TextView" package="com.android.launcher3" bounds="[64,1000][1016,1100]"/><node text="Wait" resource-id="android:id/button1" class="android.widget.Button" package="com.android.launcher3" bounds="[540,1200][1016,1300]"/></hierarchy>
XML
}

write_mixed_xml(){
 # A dump that catches the launcher ANR dialog while the app behind it already
 # renders its welcome labels. It must never be judged ready: only a fresh
 # ANR-free capture counts.
 cat > "$1" <<'XML'
<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="app.otpanda" bounds="[0,0][1080,2400]"><node text="" content-desc="Sign in with a passkey" class="android.widget.Button" package="app.otpanda" bounds="[100,900][980,1000]"/><node text="" content-desc="Create account with a passkey" class="android.widget.Button" package="app.otpanda" bounds="[100,1050][980,1150]"/><node text="Pixel Launcher isn't responding" resource-id="android:id/message" class="android.widget.TextView" package="com.android.launcher3" bounds="[64,1000][1016,1100]"/><node text="Wait" resource-id="android:id/button1" class="android.widget.Button" package="com.android.launcher3" bounds="[540,1200][1016,1300]"/></hierarchy>
XML
}

write_valid_xml(){
 # The app's real welcome UI, as uiautomator dumps it (labels in content-desc).
 cat > "$1" <<'XML'
<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="app.otpanda" bounds="[0,0][1080,2400]"><node text="" content-desc="Welcome to OTPanda." class="android.view.View" package="app.otpanda" bounds="[100,400][980,500]"/><node text="" content-desc="Sign in with a passkey" class="android.widget.Button" package="app.otpanda" bounds="[100,900][980,1000]"/><node text="" content-desc="Create account with a passkey" class="android.widget.Button" package="app.otpanda" bounds="[100,1050][980,1150]"/><node text="" content-desc="Continue with Google&#10;Continue with Google" class="android.widget.Button" package="app.otpanda" bounds="[100,1200][980,1300]"/></hierarchy>
XML
}

write_splash_xml(){
 # The app's own UI but without the sign-in labels and without any dialog:
 # a clean dump that is never ready and never not-ready.
 cat > "$1" <<'XML'
<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="app.otpanda" bounds="[0,0][1080,2400]"><node text="" content-desc="OTPanda mascot" class="android.view.View" package="app.otpanda" bounds="[400,800][680,1080]"/></hierarchy>
XML
}

write_disqualified_xml(){
 # Both welcome labels AND an original disqualifying marker in one ANR-free
 # dump: the exclusion must win over the labels.
 cat > "$1" <<'XML'
<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="app.otpanda" bounds="[0,0][1080,2400]"><node text="" content-desc="Sign in with a passkey" class="android.widget.Button" package="app.otpanda" bounds="[100,900][980,1000]"/><node text="" content-desc="Create account with a passkey" class="android.widget.Button" package="app.otpanda" bounds="[100,1050][980,1150]"/><node text="" content-desc="Open OTPanda in your browser" class="android.view.View" package="app.otpanda" bounds="[100,1300][980,1400]"/></hierarchy>
XML
}

write_notready_xml(){
 # The disabled-build screen the negative control must reject sign-in from.
 cat > "$1" <<'XML'
<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="app.otpanda" bounds="[0,0][1080,2400]"><node text="" content-desc="Sign-in on this device is not ready yet" class="android.view.View" package="app.otpanda" bounds="[100,400][980,500]"/><node text="" content-desc="This development build cannot sign in, use passkeys or show verification codes yet. Your account works in the browser, so open OTPanda there for now." class="android.view.View" package="app.otpanda" bounds="[100,600][980,800]"/></hierarchy>
XML
}

make_shims(){
 local dir="$1"
 mkdir -p "$dir"
 # Fake adb: serves canned UI dumps from $FAKE_ADB_DIR/dump.NNN.xml in order;
 # once the sequence is exhausted it keeps serving the highest existing dump
 # (a state that persists). Every other subcommand is a no-op.
 cat > "$dir/adb" <<'SH'
#!/usr/bin/env bash
set -eu
dir=$FAKE_ADB_DIR
case "${1:-} ${2:-}" in
 "root "*|"root"|"wait-for-device "*|"wait-for-device") : ;;
 "exec-out screencap") cat "$dir/frame.png" ;;
 "pull /sdcard/release.xml")
  # A fixture can force one capture's pull to write its bytes yet exit
  # nonzero: pullfail.at holds the capture number, pullfail.xml the bytes.
  if [ -f "$dir/pullfail.at" ] && [ "$(cat "$dir/pullfail.at")" = "$(cat "$dir/counter" 2>/dev/null)" ];then
   cp "$dir/pullfail.xml" "$3"
   exit 1
  fi
  cp "$dir/device-release.xml" "$3" ;;
 "shell uiautomator")
  n=$(( $(cat "$dir/counter" 2>/dev/null || echo 0) + 1 ))
  printf '%s' "$n" > "$dir/counter"
  m=$n
  f=$(printf '%s/dump.%03d.xml' "$dir" "$m")
  while [ ! -f "$f" ] && [ "$m" -gt 1 ];do
   m=$((m-1))
   f=$(printf '%s/dump.%03d.xml' "$dir" "$m")
  done
  cp "$f" "$dir/device-release.xml"
  echo "UI hierchary dumped to: /sdcard/release.xml" ;;
 "shell "*) : ;;
esac
SH
 # Fake java: CheckStartupFrame verdict comes from FAKE_JAVA_RC.
 cat > "$dir/java" <<'SH'
#!/usr/bin/env bash
exit "${FAKE_JAVA_RC:-0}"
SH
 # Fake sleep: readiness waits are wall-clock padding the tests don't need.
 cat > "$dir/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
 chmod +x "$dir/adb" "$dir/java" "$dir/sleep"
}

new_case(){
 local d
 d=$(mktemp -d)
 mkdir -p "$d/repair-out"
 make_shims "$d/shims"
 printf 'fake-png-bytes' > "$d/frame.png"
 printf '%s' "$d"
}

dump_count(){ cat "$1/counter" 2>/dev/null || echo 0; }

# Runs sign_in for one case in its own dir, in a fresh bash with the real CI
# semantics (set -euo pipefail, sign_in as a plain command, exactly as main()
# calls it); echoes the sign_in exit code.
run_sign_in(){
 local d="$1" name="$2" rc=0
 LASTLOG="$d/sign_in.log"
 PATH="$d/shims:$PATH" FAKE_ADB_DIR="$d" \
  bash --noprofile --norc -c '
   set -euo pipefail
   cd "$1"
   source "$2"
   sign_in "$3"
  ' _ "$d" "$REPO/tool/release-apk-acceptance.sh" "$name" >"$d/sign_in.log" 2>&1 || rc=$?
 printf '%s' "$rc"
}

# 0. Sourcing the script gives tests the functions without running the gate.
out=$(bash --noprofile --norc -c 'source "$1"; type sign_in dismiss_anr capture_dump capture_frame' _ "$REPO/tool/release-apk-acceptance.sh" 2>&1) || fail "sourcing: exited nonzero ($out)"
printf '%s' "$out" | grep -q 'sign_in is a function' || fail "sourcing: sign_in not defined"
pass "sourcing defines the functions and does not run the gate"

# 1. The exact a1.12 attempt-1/attempt-2 failure: the launcher ANR covers the
#    app for more than the whole original 90-dump window; the app's valid UI
#    only shows through, ANR-free, on the next capture. ANR-covered captures
#    must not consume the readiness window: sign_in passes on that dump.
d=$(new_case)
write_anr_xml "$d/dump.001.xml"
for i in $(seq 2 90);do cp "$d/dump.001.xml" "$(printf '%s/dump.%03d.xml' "$d" "$i")";done
write_valid_xml "$d/dump.091.xml"
rc=$(run_sign_in "$d" case1)
[ "$rc" = 0 ] || fail "ANR-then-valid: sign_in exited $rc, want 0"
[ "$(dump_count "$d")" = 92 ] || fail "ANR-then-valid: $(dump_count "$d") dumps, want 92 (90 ANR + ready + post-frame confirmation)"
grep -q 'Sign in with a passkey' "$d/repair-out/case1-signin.xml" || fail "ANR-then-valid: signin.xml missing passkey sign-in"
grep -q 'Create account with a passkey' "$d/repair-out/case1-signin.xml" || fail "ANR-then-valid: signin.xml missing passkey create"
grep -q "Pixel Launcher isn't responding" "$d/repair-out/anr-dialogs.txt" || fail "ANR-then-valid: ANR dismissal not recorded"
[ -f "$d/repair-out/case1-frame-timing.txt" ] || fail "ANR-then-valid: frame timing proof missing"
pass "ANR-covered window then valid ANR-free dump: sign_in passes on the final app UI"

# 2. Persistent ANR: the app never becomes visible. sign_in must fail, the
#    captures must stay bounded (exactly the 270-capture absolute bound), and
#    the last dialog dump must be kept as evidence.
d=$(new_case)
write_anr_xml "$d/dump.001.xml"
rc=$(run_sign_in "$d" case2)
[ "$rc" != 0 ] || fail "persistent ANR: sign_in exited 0, want failure"
[ "$(dump_count "$d")" = 270 ] || fail "persistent ANR: $(dump_count "$d") dumps, want exactly 270"
grep -q "isn't responding" "$d/repair-out/case2-signin.xml" || fail "persistent ANR: final evidence dump missing the dialog"
grep -q "No ANR-free app dump" "$d/repair-out/anr-dialogs.txt" || fail "persistent ANR: exhaustion not recorded"
pass "persistent ANR: sign_in fails within the bounded window and keeps the evidence"

# 3. Normal first-try success: one dump, no ANR noise, sign_in passes.
d=$(new_case)
write_valid_xml "$d/dump.001.xml"
rc=$(run_sign_in "$d" case3)
[ "$rc" = 0 ] || fail "first-try: sign_in exited $rc, want 0"
[ "$(dump_count "$d")" = 2 ] || fail "first-try: $(dump_count "$d") dumps, want exactly 2 (ready + post-frame confirmation)"
grep -q 'Create account with a passkey' "$d/repair-out/case3-signin.xml" || fail "first-try: signin.xml missing create"
pass "first-try success: sign_in passes with no wasted dumps"

# 4. Not-ready screen: the disabled build's own UI still fails sign_in, keeping
#    the negative control's semantics (main() asserts on this marker).
d=$(new_case)
write_notready_xml "$d/dump.001.xml"
rc=$(run_sign_in "$d" case4)
[ "$rc" != 0 ] || fail "not-ready: sign_in exited 0, want failure"
grep -q 'Sign-in on this device is not ready' "$d/repair-out/case4-signin.xml" || fail "not-ready: marker missing from signin.xml"
pass "not-ready screen: sign_in fails and preserves the marker the negative control needs"

# 5. Mixed dump: the launcher dialog AND the app's welcome labels in one
#    capture. A dialog-covered dump must never be judged ready, however much
#    app semantics shows through; with no ANR-free capture, sign_in fails.
d=$(new_case)
write_mixed_xml "$d/dump.001.xml"
rc=$(run_sign_in "$d" case5)
[ "$rc" != 0 ] || fail "mixed dialog/app: sign_in exited 0, want failure"
[ "$(dump_count "$d")" = 270 ] || fail "mixed dialog/app: $(dump_count "$d") dumps, want exactly 270"
grep -q "isn't responding" "$d/repair-out/case5-signin.xml" || fail "mixed dialog/app: evidence dump missing the dialog"
pass "mixed dialog/app dump: never judged ready, sign_in fails with evidence"

# 6. The dialog returns AFTER a ready dump, over the captured frame, while the
#    Java check still reports success: the post-frame confirmation dump must
#    catch it and resume the wait, not accept the earlier dump.
d=$(new_case)
write_valid_xml "$d/dump.001.xml"
write_anr_xml "$d/dump.002.xml"
write_valid_xml "$d/dump.003.xml"
rc=$(run_sign_in "$d" case6)
[ "$rc" = 0 ] || fail "returning ANR: sign_in exited $rc, want 0"
[ "$(dump_count "$d")" = 4 ] || fail "returning ANR: $(dump_count "$d") dumps, want 4 (ready, covered confirm, ready, confirm)"
grep -q "returned after a meaningful frame" "$d/repair-out/anr-dialogs.txt" || fail "returning ANR: post-frame coverage not recorded"
[ "$(ls "$d"/repair-out/case6-frame-*-*.png | wc -l)" = 2 ] || fail "returning ANR: both candidate frames must be kept"
[ -f "$d/repair-out/case6-signin.png" ] || fail "returning ANR: accepted frame missing"
pass "dialog returning after a meaningful frame: caught by the confirmation dump, wait resumed"

# 7. The judged-clean-dump cap: 90 ANR-free dumps that never show the sign-in
#    semantics must fail boundedly, not wait forever.
d=$(new_case)
write_splash_xml "$d/dump.001.xml"
rc=$(run_sign_in "$d" case7)
[ "$rc" != 0 ] || fail "judged cap: sign_in exited 0, want failure"
[ "$(dump_count "$d")" = 90 ] || fail "judged cap: $(dump_count "$d") dumps, want exactly 90"
pass "90 judged clean dumps without semantics: sign_in fails at the cap"

# 8. Ready/covered pairs at the boundary: every ready dump is covered again at
#    its confirmation. Both capture paths share the counters, so the run must
#    stop at the 90 judged-dump cap after 180 captures - never 540 captures or
#    270 judged dumps.
d=$(new_case)
for i in $(seq 1 180);do
 if [ $((i % 2)) = 1 ];then write_valid_xml "$(printf '%s/dump.%03d.xml' "$d" "$i")";else write_anr_xml "$(printf '%s/dump.%03d.xml' "$d" "$i")";fi
done
rc=$(run_sign_in "$d" case8)
[ "$rc" != 0 ] || fail "pair boundary: sign_in exited 0, want failure"
[ "$(dump_count "$d")" = 179 ] || fail "pair boundary: $(dump_count "$d") captures, want exactly 179 (89 covered pairs, then the 90th ready is refused a confirmation slot)"
grep -q "returned after a meaningful frame" "$d/repair-out/anr-dialogs.txt" || fail "pair boundary: covered confirmations not recorded"
[ ! -f "$d/repair-out/case8-signin.png" ] || fail "pair boundary: no frame may be adopted"
pass "ready/covered pairs: both caps shared, stops at 90 judged dumps / 179 captures"

# 10. Slot reservation at the judged cap: 89 clean non-ready dumps, then a
#     ready dump becomes the 90th judged dump. Confirmation would judge a 91st,
#     so the run must refuse it and fail boundedly instead.
d=$(new_case)
write_splash_xml "$d/dump.001.xml"
for i in $(seq 2 89);do cp "$d/dump.001.xml" "$(printf '%s/dump.%03d.xml' "$d" "$i")";done
write_valid_xml "$d/dump.090.xml"
rc=$(run_sign_in "$d" case10)
[ "$rc" != 0 ] || fail "slot reservation: sign_in exited 0, want failure"
[ "$(dump_count "$d")" = 90 ] || fail "slot reservation: $(dump_count "$d") captures, want exactly 90 (no confirmation at the cap)"
[ ! -f "$d/repair-out/case10-signin.png" ] || fail "slot reservation: no frame may be adopted"
pass "ready at the judged cap: confirmation slot reserved, sign_in fails boundedly"

# 11. Both welcome labels plus an original disqualifying marker in one clean
#     dump: the original exclusion must win over the labels.
d=$(new_case)
write_disqualified_xml "$d/dump.001.xml"
rc=$(run_sign_in "$d" case11)
[ "$rc" != 0 ] || fail "disqualified: sign_in exited 0, want failure"
grep -q 'Open OTPanda in your browser' "$d/repair-out/case11-signin.xml" || fail "disqualified: marker missing from evidence dump"
[ ! -f "$d/repair-out/case11-signin.png" ] || fail "disqualified: no frame may be adopted"
pass "labels plus disqualifying marker: the original exclusion wins, sign_in fails"

# 9. A failed confirmation pull that leaves a ready-looking file behind must
#    not be accepted on outer-loop exhaustion: success requires the latched
#    fresh confirmation, not stale bytes in current.xml.
d=$(new_case)
write_anr_xml "$d/dump.001.xml"
write_valid_xml "$d/pullfail.xml"
printf '270' > "$d/pullfail.at"
rc=$(run_sign_in "$d" case9)
[ "$rc" != 0 ] || fail "stale ready pull: sign_in exited 0, want failure"
[ "$(dump_count "$d")" = 270 ] || fail "stale ready pull: $(dump_count "$d") captures, want exactly 270"
grep -q "isn't responding" "$d/repair-out/case9-signin.xml" || fail "stale ready pull: stale ready bytes must not replace the evidence dump"
[ ! -f "$d/repair-out/case9-signin.png" ] || fail "stale ready pull: no frame may be adopted"
pass "failed pull leaving ready bytes: stale dump never accepted, sign_in fails"

echo "All synthetic acceptance-script tests passed."
