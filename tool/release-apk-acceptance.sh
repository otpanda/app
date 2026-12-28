#!/usr/bin/env bash
set -euo pipefail
# A system "isn't responding" dialog (seen on the CI emulator, Pixel Launcher)
# covers the app and has nothing to do with it. Tap "Wait" and report that it
# happened; an OTPanda dialog fails the run; every other state is left for the checks below to judge.
dismiss_anr(){
 local xml="$1" t
 grep -q "isn't responding" "$xml" || return 0
 t=$(sed 's/></>\n</g' "$xml" | grep "isn't responding" | head -1 | sed -n 's/.* text="\([^"]*\)".*/\1/p')
 printf 'dialog text: %s\n' "$t" | tee -a repair-out/anr-dialogs.txt
 # An ANR of OTPanda itself is a real failure and must fail the run.
 if printf '%s' "$t" | grep -qiE 'otpanda|app\.otpanda' || ! printf '%s' "$t" | grep -qi 'launcher\|system ui'; then
  echo "ERROR not-responding dialog is not the system launcher or system UI: failing" | tee -a repair-out/anr-dialogs.txt
  exit 1
 fi
 local b
 b=$(sed 's/></>\n</g' "$xml" | grep 'text="Wait"' | head -1 | sed -n 's/.*bounds="\[\([0-9]*\),\([0-9]*\)\]\[\([0-9]*\),\([0-9]*\)\]".*/\1 \2 \3 \4/p')
 if [ -n "$b" ];then
  set -- $b
  adb shell input tap "$(( ($1+$3)/2 ))" "$(( ($2+$4)/2 ))" || true
  echo "tapped Wait on the dialog above" | tee -a repair-out/anr-dialogs.txt
  sleep 2
 fi
}
capture_dump(){
 # One UI capture; the whole chain must pass for the dump to be judged.
 rm -f repair-out/current.xml
 adb shell rm -f /sdcard/release.xml
 adb shell uiautomator dump /sdcard/release.xml && adb pull /sdcard/release.xml repair-out/current.xml && test -f repair-out/current.xml
}
capture_frame(){
 # Bounded meaningful-frame capture. Sets frame_file to the accepted capture;
 # returns nonzero after 11 attempts or 20 seconds, keeping every retry.
 local name="$1" start="$2" tag="$3" attempt frame_start=$SECONDS
 frame_file=""
 for attempt in $(seq 0 10);do
  adb exec-out screencap -p > "repair-out/$name-frame-$tag-$attempt.png"
  if java tool/CheckStartupFrame.java "repair-out/$name-frame-$tag-$attempt.png";then
   frame_file="repair-out/$name-frame-$tag-$attempt.png"
   printf 'first usable captured frame: %ss since launch; %ss after the ANR-free dump; attempt %s\n' "$((SECONDS-start))" "$((SECONDS-frame_start))" "$attempt" > "repair-out/$name-frame-timing.txt"
   return 0
  fi
  test "$((SECONDS-frame_start))" -lt 20 || break
  sleep 1
 done
 echo "No meaningful app frame within bounded capture window"
 return 1
}
sign_in(){
 local name="$1"
 adb shell am force-stop app.otpanda
 adb shell am start -n app.otpanda/.MainActivity
 local start=$SECONDS frame_file
 # Bounded wait. A system "isn't responding" dialog (Pixel Launcher on the CI
 # emulator) covering the app is dismissed and that capture is never judged,
 # so a launcher ANR storm cannot consume the readiness window; only fresh
 # ANR-free dumps with the app's own semantics count, and they end the wait.
 # signin.xml always holds the last captured dump, so an exhausted wait still
 # leaves the offending UI on record as evidence. Both capture paths (the wait
 # and the post-frame confirmation) share the same counters - at most 270
 # captures and at most 90 judged ANR-free dumps in total - and the caps are
 # checked before any further capture, so confirmation retries cannot double
 # the bounds.
 local judged=0 dumps=0 confirmed=false
 while [ "$dumps" -lt 270 ];do
  sleep 2
  dumps=$((dumps+1))
  if capture_dump;then
   dismiss_anr repair-out/current.xml
   cp repair-out/current.xml "repair-out/$name-signin.xml"
   if grep -q "isn't responding" repair-out/current.xml;then continue;fi
   judged=$((judged+1))
   if grep -Eq 'Sign-in on this device is not ready|Open OTPanda in your browser|This development build cannot sign in' repair-out/current.xml;then
    capture_frame "$name" "$start" "$dumps" || return 1
    break
   fi
   if grep -q 'Sign in with a passkey' repair-out/current.xml && grep -q 'Create account with a passkey' repair-out/current.xml;then
    # Ready candidate. Reserve one judged slot for its confirmation dump:
    # starting confirmation at the cap would judge a 91st clean dump.
    test "$judged" -lt 90 || break
    # The frame must be a meaningful app frame captured within this ANR-free
    # window...
    capture_frame "$name" "$start" "$dumps" || return 1
    # ...and a fresh dump AFTER the frame must still show the same ANR-free
    # semantics: the frame check judges generic pixels, so a dialog that
    # returned over the captured frame must send us back to the bounded wait
    # instead of being accepted against the earlier dump.
    sleep 1
    if [ "$dumps" -lt 270 ];then
     dumps=$((dumps+1))
     if capture_dump;then
      dismiss_anr repair-out/current.xml
      cp repair-out/current.xml "repair-out/$name-signin.xml"
      if grep -q "isn't responding" repair-out/current.xml;then
       echo "not-responding dialog returned after a meaningful frame; resuming the bounded wait" | tee -a repair-out/anr-dialogs.txt
      else
       judged=$((judged+1))
       if grep -Eq 'Sign-in on this device is not ready|Open OTPanda in your browser|This development build cannot sign in' repair-out/current.xml;then break;fi
       if grep -q 'Sign in with a passkey' repair-out/current.xml && grep -q 'Create account with a passkey' repair-out/current.xml;then
        cp "$frame_file" "repair-out/$name-signin.png"
        confirmed=true
       fi
      fi
     fi
    fi
    if [ "$confirmed" = true ];then break;fi
    test "$judged" -lt 90 || break
    continue
   fi
   test "$judged" -lt 90 || break
  fi
 done
 # Success is latched only by a fresh confirmation capture whose full command
 # chain passed and both markers matched, with the accepted frame saved; a
 # stale or partial dump left behind by a failed capture is never enough.
 if [ "$confirmed" != true ];then
  if ! test -f repair-out/current.xml || grep -q "isn't responding" repair-out/current.xml;then
   echo "No ANR-free app dump within the bounded wait window" | tee -a repair-out/anr-dialogs.txt
  fi
  return 1
 fi
 # The original exclusion and both labels are judged jointly on the confirmed
 # dump, and the predicate is the function's return value: a caller using
 # sign_in in an if-condition disables errexit for the whole body, so
 # intermediate command failures cannot be relied on to stop here.
 if grep -Eq 'Sign-in on this device is not ready|Open OTPanda in your browser|This development build cannot sign in' repair-out/current.xml;then return 1;fi
 grep -q 'Sign in with a passkey' repair-out/current.xml && grep -q 'Create account with a passkey' repair-out/current.xml
}
# The release that changes the Android signing key cannot be installed over a
# build signed with the old one: Android refuses it. Every historical fixture in
# the matrix below carries the retired signer, so the acceptance proves what is
# true for each fixture instead of assuming one signer everywhere - an in-place
# upgrade when the fixture matches the candidate's signer, and the refusal plus
# a clean cutover install when it does not.
signer_of(){
 local sdk="${ANDROID_HOME:?}/build-tools/36.0.0"
 "$sdk/apksigner" verify --print-certs "$1" | sed -n 's/^Signer #1 certificate SHA-256 digest: //p' | head -1
}
version_code_of(){ sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' "$1" | head -1; }
install_fixture_then_candidate(){
 local name="$1" source="$2" apk="$3"
 local fixture_signer candidate_signer before after old_code new_code
 fixture_signer=$(signer_of "$source")
 candidate_signer=$(signer_of "$apk")
 if [ -z "$fixture_signer" ] || [ -z "$candidate_signer" ];then
  echo "ERROR $name: no single signer for $source or $apk" >&2; return 1
 fi
 adb uninstall app.otpanda > "repair-out/$name-uninstall.txt" 2>&1 || true
 adb install "$source" 2>&1 | tee "repair-out/$name-initial.txt"
 grep -q '^Success' "repair-out/$name-initial.txt"
 adb shell dumpsys package app.otpanda > "repair-out/$name-before.txt"
 adb shell 'mkdir -p /data/user/0/app.otpanda/files; echo otpanda-synthetic-upgrade-sentinel > /data/user/0/app.otpanda/files/upgrade-proof'
 before=$(adb shell dumpsys package app.otpanda | grep 'firstInstallTime=' | head -1)
 if [ "$fixture_signer" = "$candidate_signer" ];then
  adb install -r "$apk" 2>&1 | tee "repair-out/$name-upgrade.txt"
  grep -q '^Success' "repair-out/$name-upgrade.txt"
  adb shell dumpsys package app.otpanda > "repair-out/$name-after.txt"
  old_code=$(version_code_of "repair-out/$name-before.txt")
  new_code=$(version_code_of "repair-out/$name-after.txt")
  test "$new_code" -gt "$old_code"
  test "$new_code" -gt 2026112615
  grep -Eq "^[[:space:]]*versionName=${GITHUB_REF_NAME#v}$" "repair-out/$name-after.txt"
  after=$(adb shell dumpsys package app.otpanda | grep 'firstInstallTime=' | head -1)
  test "$before" = "$after"
  adb shell cat /data/user/0/app.otpanda/files/upgrade-proof | tee "repair-out/$name-preserved-data.txt"
  grep -q 'otpanda-synthetic-upgrade-sentinel' "repair-out/$name-preserved-data.txt"
  printf 'PASS %s in-place upgrade %s -> %s, data preserved\n' "$name" "$old_code" "$new_code" > "repair-out/$name-proof.txt"
 else
  if adb install -r "$apk" > "repair-out/$name-upgrade.txt" 2>&1;then
   echo "ERROR $name: upgraded across a signer change" >&2; return 1
  fi
  grep -q 'INSTALL_FAILED_UPDATE_INCOMPATIBLE' "repair-out/$name-upgrade.txt"
  adb uninstall app.otpanda > "repair-out/$name-cutover-uninstall.txt" 2>&1
  grep -q '^Success' "repair-out/$name-cutover-uninstall.txt"
  adb install "$apk" > "repair-out/$name-cutover-install.txt" 2>&1
  grep -q '^Success' "repair-out/$name-cutover-install.txt"
  adb shell dumpsys package app.otpanda > "repair-out/$name-after.txt"
  old_code=$(version_code_of "repair-out/$name-before.txt")
  new_code=$(version_code_of "repair-out/$name-after.txt")
  test "$new_code" -gt "$old_code"
  test "$new_code" -gt 2026112615
  grep -Eq "^[[:space:]]*versionName=${GITHUB_REF_NAME#v}$" "repair-out/$name-after.txt"
  # The old build's data must be gone because the previous build was removed,
  # not because the device could not answer. A failed read is only a pass when
  # it is the missing-file failure the cutover is supposed to cause.
  if adb shell cat /data/user/0/app.otpanda/files/upgrade-proof > "repair-out/$name-cutover-data.txt" 2> "repair-out/$name-cutover-data.err";then
   if grep -q 'otpanda-synthetic-upgrade-sentinel' "repair-out/$name-cutover-data.txt";then
    echo "ERROR $name: kept the previous build's data across the signer cutover" >&2; return 1
   fi
  else
   if ! grep -qi 'No such file or directory' "repair-out/$name-cutover-data.err";then
    echo "ERROR $name: could not read the previous build's data after the cutover, so its absence is unproven" >&2
    tail -2 "repair-out/$name-cutover-data.err" >&2
    return 1
   fi
  fi
  printf 'PASS %s cutover: signer change, fresh install, no carried data\n' "$name" > "repair-out/$name-proof.txt"
 fi
}
main(){
 adb root
 adb wait-for-device
 # The CI emulator's Pixel Launcher ANR-loops in the background and its
 # "isn't responding" dialog covers the app every few seconds, faster than
 # tapping Wait can keep up with. Suppress background ANR dialogs once.
 adb shell settings put global anr_show_background 0
 mkdir -p repair-out
 printf '%s\n' '8f150b01fcf3e17acb98584fbe36df1eafa85c1d1cdb375b551e3a602006d228  original-alpha6/otpanda-android-google-native-candidate.apk' 'cacc2ec1339e9727f11fa7d2c2bce3134de8c0cda33a4208e11d46a6a61939c4  original-alpha6/otpanda-android-fdroid-native-candidate.apk' '2b13c054117ecbe54d87e08d759ebb8f01534c3a8ecde50444034e5bc8aad771  broken-alpha7.apk' 'cc2733a90897c92a8f58fa6bdaee4a2a9831e3e4a7517f5e9c7e876ed52100ea  previous-alpha12/google.apk' 'f5908a40b357334e5b3c7f0f0680e09298e9a692d5cc1e558be1ff17ab5042ac  previous-alpha12/fdroid.apk' 'f436cc8fe764ff48ec649c93432410f80974b07afe87f3146fbd823e01e22ddf  previous-alpha13/google.apk' '0f8c3c83e9cfce923083898c85874ee2f2223cb6213f113cd9bad2a30b1246e3  previous-alpha13/fdroid.apk' '99672f27dc93767adc28310bef08c3af824d5fa53fbc6d467486b53b2ac97d88  previous-alpha14/google.apk' 'e4eca550f6c25a5f305438bba15c6fbb17678e8f635be548d4034c88e1950562  previous-alpha14/fdroid.apk' 'b55a880d64107a6af329850a9fac4df04ef2a7d14fd92d0ce7b5d65da72193d4  previous-alpha15/google.apk' '06da86fb167ded575a579293ab2b4e967fde9170275a91918be5197a489dda2f  previous-alpha15/fdroid.apk' | sha256sum -c - | tee repair-out/pinned-fixtures.txt
 # Negative control must reject the exact disabled alpha7, not stale UI.
 adb uninstall app.otpanda || true
 adb install broken-alpha7.apk | tee repair-out/negative-install.txt
 grep -q '^Success' repair-out/negative-install.txt
 if sign_in negative-alpha7;then echo 'ERROR negative control passed';exit 1;fi
 grep -q 'Sign-in on this device is not ready' repair-out/negative-alpha7-signin.xml
 printf '%s\n' 'PASS negative control rejected disabled alpha7' > repair-out/negative-control.txt
 for flavor in google fdroid;do
  # Candidate APKs use the published naming: google is the default (no
  # suffix), fdroid publishes as "nogoogle".
  if [ "$flavor" = google ];then apk="candidate/otpanda-android-${GITHUB_REF_NAME}.apk";else apk="candidate/otpanda-android-nogoogle-${GITHUB_REF_NAME}.apk";fi
  for source in "original-alpha6/otpanda-android-$flavor-native-candidate.apk" broken-alpha7.apk "previous-alpha12/$flavor.apk" "previous-alpha13/$flavor.apk" "previous-alpha14/$flavor.apk" "previous-alpha15/$flavor.apk";do
   name="$flavor-$(dirname "$source" | tr / _)-$(basename "$source" .apk)"
   install_fixture_then_candidate "$name" "$source" "$apk"
   sign_in "$name"
  done
  if [ "$flavor" = google ];then
   grep -q 'Continue with Google' "repair-out/$name-signin.xml"
  fi
  sha256sum "$apk" >> repair-out/exact-installed-apk-sha256.txt
 done
}
# tool/test-release-apk-acceptance.sh sources this file for synthetic sign_in
# tests. The gate runs only on direct execution, never when sourced.
if [ "${BASH_SOURCE[0]}" = "$0" ];then
 main
fi
