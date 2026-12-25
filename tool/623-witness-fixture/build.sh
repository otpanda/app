#!/usr/bin/env bash
# Test builds only. Does not install, tag, touch release signing or deploy.
set -euo pipefail
fixture="$PWD/tool/623-witness-fixture"
out="$PWD/witness623-out"
ndk="${ANDROID_SDK_ROOT:?}/ndk/28.2.13676358"
llvm="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin"
mkdir -p "$out" "$out/hook" android/app/src/main/jniLibs/x86_64
stock_up=5e40692267b5f632d4a29dbb317535823afff538bfc251233ce84790a6b01da9
stock=360cf864369eee141f696b5680233774d51b79df5a4b4ddecc6bd2b5167df01f
candidate=978bdd0e2748dc86c596d89bd3cf2ffaf53a3b19431d8c1e9cc8218242f3540e
curl --fail --silent --show-error --location --max-time 35 https://github.com/simolus3/sqlite3.dart/releases/download/sqlite3-3.9.2/libsqlcipher.x64.android.so -o "$out/stock-raw.so"
printf '%s  %s\n' "$stock_up" "$out/stock-raw.so" | sha256sum -c -
"$llvm/llvm-strip" --strip-unneeded -o "$out/stock.so" "$out/stock-raw.so"
printf '%s  %s\n' "$stock" "$out/stock.so" | sha256sum -c -
printf '%s  %s\n' "$candidate" "$fixture/candidate-x86_64.so" | sha256sum -c -
cp "$fixture/candidate-x86_64.so" "$out/hook/libsqlcipher.so"
python3 "$fixture/stage_overlay.py" "$out/hook/libsqlcipher.so"
"$llvm/x86_64-linux-android24-clang" -std=c17 -O2 -Wall -Wextra -Werror -fPIC -shared -fvisibility=hidden \
  -Wl,--no-undefined,-z,max-page-size=16384,-z,common-page-size=16384 \
  "$fixture/witness-jni.c" -L"$out/hook" -lsqlcipher -ldl -o android/app/src/main/jniLibs/x86_64/libotp623_witness.so
"$llvm/llvm-readelf" -d android/app/src/main/jniLibs/x86_64/libotp623_witness.so | grep -F '[libsqlcipher.so]'
flutter pub get --offline
for lane in candidate stock; do
  if [ "$lane" = candidate ]; then
    digest=$candidate
    capable=true
    cp "$fixture/candidate-x86_64.so" "$out/hook/libsqlcipher.so"
  else
    digest=$stock
    capable=false
    cp "$out/stock.so" "$out/hook/libsqlcipher.so"
  fi
  # Clean generated code-assets and merged JNI output between the two APKs.
  rm -rf build .dart_tool/flutter_build .dart_tool/hooks_runner
  bash tool/android-gradle-cache-policy.sh flutter build apk --debug --no-pub --flavor google --target-platform android-x64 \
    --target lib/witness623_fixture.dart --dart-define="OTP623_EXPECTED_ELF=$digest" --dart-define="OTP623_WITNESS_CAPABLE=$capable"
  cp build/app/outputs/flutter-apk/app-google-debug.apk "$out/$lane.apk"
  "$ANDROID_SDK_ROOT/build-tools/36.0.0/zipalign" -c -P 16 4 "$out/$lane.apk"
  python3 "$fixture/apk_offsets.py" "$out/$lane.apk" "$digest" | tee "$out/$lane.offset"
done
