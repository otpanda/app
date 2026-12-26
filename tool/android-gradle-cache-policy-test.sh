#!/usr/bin/env bash
set -euo pipefail
policy=$(realpath "$(dirname "$0")/android-gradle-cache-policy.sh")
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir "$root/bin"
cat > "$root/bin/sleep" <<'MOCK'
#!/usr/bin/env bash
[[ "$1" == 30 ]]
printf 'sleep%s\n' "$1" >> "$RUNNER_TEMP/calls"
MOCK
chmod +x "$root/bin/sleep"
cat > "$root/bin/fixture" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if compgen -G "$GRADLE_USER_HOME/init.d/otpanda-ordinary-*.gradle" >/dev/null; then
  echo offline >> "$RUNNER_TEMP/calls"
  case "$CASE" in
    warm) exit 0;;
    partial) echo 'No cached version of kotlin-plugin available for offline mode.'; exit 8;;
    missing_jar) echo '   > Could not download flutter_embedding_release-1.0.0-engine.jar (io.flutter:flutter_embedding_release:1.0.0-engine): No cached version available for offline mode'; exit 8;;
    source_near_miss) echo 'lib/code.dart: Compilation error: No cached version available for offline mode'; exit 19;;
    source) echo 'Compilation error'; exit 19;;
  esac
  exit 99
fi
printf 'online\n' >> "$RUNNER_TEMP/calls"
count=$(grep -cx online "$RUNNER_TEMP/calls")
case "$CASE" in
 cold|partial|missing_jar|no_wrapper) exit 0;;
 throttled|always_429)
   if [[ "$CASE" == throttled && $count == 2 ]]; then exit 0; fi
   echo 'Could not GET https://repo.maven.apache.org/maven2/test.pom. Received status code 429 from server.'; exit 22;;
 other_429) echo 'Could not GET https://example.invalid/dist.zip. Received status code 429 from server.'; exit 23;;
 non429) echo 'Could not GET https://repo.maven.apache.org/maven2/test.pom. Received status code 500 from server.'; exit 34;;
 *) exit 99;;
esac
MOCK
chmod +x "$root/bin/fixture"
export PATH="$root/bin:$PATH"
run_case() {
  local name=$1 hit=$2 want=$3 calls=$4 rc=0
  local spot=$root/$name
  mkdir -p "$spot/android/gradle/wrapper" "$spot/runner" "$spot/gradle/wrapper/dists/gradle-9.3-bin/hash"
  printf '%s\n' 'distributionUrl=https\://services.gradle.org/distributions/gradle-9.3-bin.zip' > "$spot/android/gradle/wrapper/gradle-wrapper.properties"
  [[ $name == no_wrapper ]] || touch "$spot/gradle/wrapper/dists/gradle-9.3-bin/hash/gradle-9.3-bin.zip.ok"
  (cd "$spot"; CASE=$name OTPANDA_GRADLE_CACHE_HIT=$hit RUNNER_TEMP="$spot/runner" GRADLE_USER_HOME="$spot/gradle" bash "$policy" fixture) || rc=$?
  [[ $rc == "$want" && $(paste -sd, "$spot/runner/calls") == "$calls" ]]
  ! compgen -G "$spot/gradle/init.d/otpanda-ordinary-*.gradle" >/dev/null
  echo "PASS $name"
}
run_case warm true 0 offline
run_case partial true 0 offline,online
run_case missing_jar true 0 offline,online
run_case source_near_miss true 19 offline
run_case source true 19 offline
run_case cold false 0 online
run_case no_wrapper true 0 online
run_case throttled false 0 online,sleep30,online
run_case always_429 false 22 online,sleep30,online
run_case other_429 false 23 online
run_case non429 false 34 online
