#!/usr/bin/env bash
set -euo pipefail
package=app.otpanda.witness623
fixture=tool/623-witness-fixture/existing-workspace.db
out=witness623-out
adb wait-for-device
adb shell getprop ro.product.cpu.abi | tr -d '\r' | grep -x x86_64
adb push "$fixture" /data/local/tmp/otp623-synthetic-only.db
for lane in candidate stock; do
  artifact="$out/$lane.apk"
  offset=$(cat "$out/$lane.offset")
  [[ "$offset" =~ ^[0-9]+$ ]]
  if adb shell pm path "$package" | grep -q '^package:'; then adb uninstall "$package"; fi
  adb install --no-streaming "$artifact"
  installed=$(adb shell pm path "$package" | tr -d '\r' | sed -n 's/^package:\(\/data\/app\/.*\/base\.apk\)$/\1/p')
  [[ -n "$installed" && "$installed" =~ ^/data/app/[-_.A-Za-z0-9~=/]+/base\.apk$ ]]
  local_sha=$(sha256sum "$artifact" | awk '{print $1}')
  installed_sha=$(adb shell sha256sum "$installed" | awk '{print $1}')
  test "$local_sha" = "$installed_sha"
  printf '%s APK sha256 %s, SQLCipher entry data offset %s\n' "$lane" "$local_sha" "$offset" | tee "$out/$lane-installed-proof.log"
  adb shell "run-as $package sh -c 'mkdir -p files; cat /data/local/tmp/otp623-synthetic-only.db > files/existing-workspace.db; cat /data/local/tmp/otp623-synthetic-only.db > files/different-inode.db'"
  adb logcat -c
  adb shell am start -W -n "$package/app.otpanda.MainActivity" --el zip_offset "$offset"
  expected='PASS:stock unsupported, read-only'
  if [ "$lane" = candidate ]; then expected='PASS:candidate exact, mismatch refusal, read-only'; fi
  for _ in $(seq 1 45); do
    adb logcat -d -s OTP623Witness:I | tee "$out/$lane-runtime.log"
    if grep -Fq "$expected" "$out/$lane-runtime.log"; then break; fi
    if grep -Fq 'FAIL:' "$out/$lane-runtime.log"; then exit 1; fi
    sleep 2
  done
  grep -F "$expected" "$out/$lane-runtime.log"
  adb uninstall "$package"
done
adb shell rm /data/local/tmp/otp623-synthetic-only.db
