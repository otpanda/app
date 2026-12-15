#!/usr/bin/env bash
set -euo pipefail
previous_tag=$(cat immediate-base/tag.txt)
current_tag=${GITHUB_REF_NAME:?}
[[ $previous_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+._-]?[A-Za-z][A-Za-z0-9+._-]*)?$ && $current_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+._-]?[A-Za-z][A-Za-z0-9+._-]*)?$ ]]
[[ ${GITHUB_RUN_NUMBER:-} =~ ^[1-9][0-9]{0,8}$ ]]
expected=$((2026112600 + GITHUB_RUN_NUMBER))
sdk="${ANDROID_HOME:?}/build-tools/36.0.0"
cert='Signer #1 certificate SHA-256 digest: 05c62f2d61fbdc150fddda58e7fbc836650a65743ab53f1393ae08d55ca85999'
prior_code=''
for suffix in '' -nogoogle; do
  old="immediate-base/otpanda-android${suffix}-$previous_tag.apk"
  new="candidate/otpanda-android${suffix}-$current_tag.apk"
  for apk in "$old" "$new"; do
    signatures=$("$sdk/apksigner" verify --print-certs "$apk")
    [[ $(grep -c 'certificate SHA-256 digest:' <<<"$signatures") == 1 ]]
    grep -Fx "$cert" <<<"$signatures"
    badging=$("$sdk/aapt" dump badging "$apk")
    manifest=$(sed -n '/^package: /p' <<<"$badging")
    pattern="^package: name='app[.]otpanda' versionCode='([1-9][0-9]{0,9})' versionName='([^']+)'([[:space:]].*)?$"
    [[ $manifest =~ $pattern ]]
    code=${BASH_REMATCH[1]}; name=${BASH_REMATCH[2]}
    if [[ $apk == "$old" ]]; then
      [[ $name == "${previous_tag#v}" && $code -lt $expected ]]
      [[ -z $prior_code || $code == "$prior_code" ]]
      prior_code=$code
    else
      [[ $name == "${current_tag#v}" && $code == "$expected" ]]
    fi
    printf '%s: %s\n' "$apk" "$manifest"
  done
done
for tag in "$previous_tag" "$current_tag"; do
  root=candidate
  [[ $tag != "$previous_tag" ]] || root=immediate-base
  python3 tool/verify-release-apk-flavors.py "$root/otpanda-android-$tag.apk" "$root/otpanda-android-nogoogle-$tag.apk"
done
