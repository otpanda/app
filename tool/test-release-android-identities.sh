#!/usr/bin/env bash
set -euo pipefail
# Fixture test for the signer check: a candidate must carry the pinned release
# key, the previous release may still carry the retired one, and the script
# records which of the two happened so the installed acceptance can choose
# between an in-place upgrade and the one-time cutover.
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
retired='05c62f2d61fbdc150fddda58e7fbc836650a65743ab53f1393ae08d55ca85999'
pinned='0e9fae5941141346c28cebff7acecbb5b28f05703b093a6bd81ed456664918d6'
setup() {
  rm -rf "$scratch/root"
  mkdir -p "$scratch/root/immediate-base" "$scratch/root/candidate" \
    "$scratch/root/tool" "$scratch/root/sdk/build-tools/36.0.0" "$scratch/root/repair-out"
  printf 'v1.0.0a1.39\n' > "$scratch/root/immediate-base/tag.txt"
  : > "$scratch/root/immediate-base/otpanda-android-v1.0.0a1.39.apk"
  : > "$scratch/root/immediate-base/otpanda-android-nogoogle-v1.0.0a1.39.apk"
  : > "$scratch/root/candidate/otpanda-android-v1.0.0a1.40.apk"
  : > "$scratch/root/candidate/otpanda-android-nogoogle-v1.0.0a1.40.apk"
  cat > "$scratch/root/sdk/build-tools/36.0.0/apksigner" <<SIGNER
#!/usr/bin/env bash
apk=\${@: -1}
case "\$apk" in
  *v1.0.0a1.39.apk) digest=$retired ;;
  *v1.0.0a1.40.apk) digest=$pinned ;;
  *) exit 1 ;;
esac
printf 'Signer #1 certificate SHA-256 digest: %s\\n' "\$digest"
SIGNER
  cat > "$scratch/root/sdk/build-tools/36.0.0/aapt" <<'BADGING'
#!/usr/bin/env bash
apk=${@: -1}
case "$apk" in
  *v1.0.0a1.39.apk) code=2026123910; name=1.0.0a1.39 ;;
  *v1.0.0a1.40.apk) code=2026124000; name=1.0.0a1.40 ;;
  *) exit 1 ;;
esac
printf "package: name='app.otpanda' versionCode='%s' versionName='%s' platformBuildVersionName='16'\n" "$code" "$name"
BADGING
  printf '#!/usr/bin/env bash\necho 2026124000\n' > "$scratch/root/tool/android-release-version-code.sh"
  printf 'import sys\nsys.exit(0)\n' > "$scratch/root/tool/verify-release-apk-flavors.py"
  chmod +x "$scratch/root/sdk/build-tools/36.0.0/"* "$scratch/root/tool/"*
  cp tool/release-android-identities.sh "$scratch/root/tool/"
}
run() {
  ( cd "$scratch/root" && ANDROID_HOME="$scratch/root/sdk" GITHUB_REF_NAME=v1.0.0a1.40 \
    GITHUB_RUN_NUMBER=240 bash tool/release-android-identities.sh > "$scratch/out.txt" 2>&1 ) || {
    cat "$scratch/out.txt" >&2
    return 1
  }
}
setup
run
grep -qx 'transition=yes' "$scratch/root/repair-out/signer-transition.txt"
grep -qx "prior=$retired" "$scratch/root/repair-out/signer-transition.txt"
grep -qx "candidate=$pinned" "$scratch/root/repair-out/signer-transition.txt"

# After the cutover both releases carry the pinned key: no transition again.
setup
sed -i "s/\*v1.0.0a1.39.apk) digest=$retired/*v1.0.0a1.39.apk) digest=$pinned/" "$scratch/root/sdk/build-tools/36.0.0/apksigner"
run
grep -qx 'transition=no' "$scratch/root/repair-out/signer-transition.txt"

# A candidate signed with the retired key is never accepted.
setup
sed -i "s/\*v1.0.0a1.40.apk) digest=$pinned/*v1.0.0a1.40.apk) digest=$retired/" "$scratch/root/sdk/build-tools/36.0.0/apksigner"
if run; then
  printf 'candidate signed with the retired key was accepted\n' >&2
  exit 1
fi
printf 'release-android-identities fixtures pass\n'
