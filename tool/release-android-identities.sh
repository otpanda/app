#!/usr/bin/env bash
set -euo pipefail
previous_tag=$(cat immediate-base/tag.txt)
current_tag=${GITHUB_REF_NAME:?}
[[ $previous_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+._-]?[A-Za-z][A-Za-z0-9+._-]*)?$ && $current_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+._-]?[A-Za-z][A-Za-z0-9+._-]*)?$ ]]
expected=$(bash tool/android-release-version-code.sh "${GITHUB_RUN_NUMBER:-}")
sdk="${ANDROID_HOME:?}/build-tools/36.0.0"
# The previous release may still carry the retired signer for the one release
# that performs the key change; every candidate must carry the pinned release
# key, and the transition is recorded rather than inferred by the acceptance.
prior_signer='Signer #1 certificate SHA-256 digest: 05c62f2d61fbdc150fddda58e7fbc836650a65743ab53f1393ae08d55ca85999'
pinned_signer='Signer #1 certificate SHA-256 digest: 0e9fae5941141346c28cebff7acecbb5b28f05703b093a6bd81ed456664918d6'
prior_code=''
prior_digest=''
transition=no
for suffix in '' -nogoogle; do
  old="immediate-base/otpanda-android${suffix}-$previous_tag.apk"
  new="candidate/otpanda-android${suffix}-$current_tag.apk"
  for apk in "$old" "$new"; do
    signatures=$("$sdk/apksigner" verify --print-certs "$apk")
    [[ $(grep -c 'certificate SHA-256 digest:' <<<"$signatures") == 1 ]]
    if [[ $apk == "$old" ]]; then
      # Record the digest the previous release actually carries: the constant
      # below only says which key that is allowed to be, and reporting the
      # constant as if it were the observed one has already misled a reader.
      prior_digest=$(sed -n 's/^Signer #1 certificate SHA-256 digest: //p' <<<"$signatures")
      if grep -Fxq "$prior_signer" <<<"$signatures"; then
        transition=yes
      else
        grep -Fx "$pinned_signer" <<<"$signatures"
      fi
    else
      grep -Fx "$pinned_signer" <<<"$signatures"
    fi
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
mkdir -p repair-out
printf 'transition=%s\nprior=%s\ncandidate=%s\n' \
  "$transition" "$prior_digest" "${pinned_signer##*: }" \
  > repair-out/signer-transition.txt
for tag in "$previous_tag" "$current_tag"; do
  root=candidate
  [[ $tag != "$previous_tag" ]] || root=immediate-base
  python3 tool/verify-release-apk-flavors.py "$root/otpanda-android-$tag.apk" "$root/otpanda-android-nogoogle-$tag.apk"
done
