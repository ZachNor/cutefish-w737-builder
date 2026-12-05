#!/usr/bin/env bash
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${APP_DIR}/build"
OUT_APK="${BUILD_DIR}/W737Control.apk"

SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}}"
if [[ ! -d "${SDK_ROOT}" ]]; then
  echo "ERROR: Android SDK not found at ${SDK_ROOT}" >&2
  exit 1
fi

PLATFORM_DIR="$(ls -1d "${SDK_ROOT}/platforms"/android-* | sort -V | tail -n 1)"
BUILD_TOOLS_DIR="$(ls -1d "${SDK_ROOT}/build-tools"/* | sort -V | tail -n 1)"
ANDROID_JAR="${PLATFORM_DIR}/android.jar"

if [[ ! -f "${ANDROID_JAR}" ]]; then
  echo "ERROR: android.jar not found at ${ANDROID_JAR}" >&2
  exit 1
fi

echo "Using platform:    ${PLATFORM_DIR}"
echo "Using build-tools: ${BUILD_TOOLS_DIR}"

rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}/gen" "${BUILD_DIR}/classes" "${BUILD_DIR}/dex"

"${BUILD_TOOLS_DIR}/aapt2" compile \
  --dir "${APP_DIR}/res" \
  -o "${BUILD_DIR}/res.zip"

"${BUILD_TOOLS_DIR}/aapt2" link \
  -I "${ANDROID_JAR}" \
  --manifest "${APP_DIR}/AndroidManifest.xml" \
  -o "${BUILD_DIR}/unsigned.apk" \
  "${BUILD_DIR}/res.zip" \
  --java "${BUILD_DIR}/gen" \
  --min-sdk-version 31 \
  --target-sdk-version 33 \
  --auto-add-overlay

mapfile -t JAVA_FILES < <(find "${APP_DIR}/src" "${BUILD_DIR}/gen" -name "*.java" | sort)
javac \
  --release 11 \
  -encoding UTF-8 \
  -Xlint:-deprecation \
  -classpath "${ANDROID_JAR}" \
  -d "${BUILD_DIR}/classes" \
  "${JAVA_FILES[@]}"

mapfile -t CLASS_FILES < <(find "${BUILD_DIR}/classes" -name "*.class" | sort)
"${BUILD_TOOLS_DIR}/d8" \
  --min-api 31 \
  --lib "${ANDROID_JAR}" \
  --output "${BUILD_DIR}/dex" \
  "${CLASS_FILES[@]}"

zip -j "${BUILD_DIR}/unsigned.apk" "${BUILD_DIR}/dex/classes.dex"
"${BUILD_TOOLS_DIR}/zipalign" -f -p 4 "${BUILD_DIR}/unsigned.apk" "${BUILD_DIR}/aligned.apk"

KEYSTORE="${BUILD_DIR}/w737-control.jks"
keytool -genkeypair \
  -keystore "${KEYSTORE}" \
  -storepass android \
  -keypass android \
  -alias w737 \
  -keyalg RSA \
  -keysize 2048 \
  -validity 10000 \
  -dname "CN=W737 Control, O=W737, C=VN" \
  -noprompt

"${BUILD_TOOLS_DIR}/apksigner" sign \
  --ks "${KEYSTORE}" \
  --ks-pass pass:android \
  --key-pass pass:android \
  --ks-key-alias w737 \
  --out "${OUT_APK}" \
  "${BUILD_DIR}/aligned.apk"

"${BUILD_TOOLS_DIR}/apksigner" verify --print-certs "${OUT_APK}"
ls -lh "${OUT_APK}"

OVERLAY_SRC="${APP_DIR}/aperture-overlay"
OUT_OVERLAY_APK="${BUILD_DIR}/W737ApertureOverlay.apk"
mkdir -p "${BUILD_DIR}/overlay"
"${BUILD_TOOLS_DIR}/aapt2" compile \
  --dir "${OVERLAY_SRC}/res" \
  -o "${BUILD_DIR}/overlay/res.zip"
"${BUILD_TOOLS_DIR}/aapt2" link \
  -I "${ANDROID_JAR}" \
  --manifest "${OVERLAY_SRC}/AndroidManifest.xml" \
  -o "${BUILD_DIR}/overlay/unsigned.apk" \
  "${BUILD_DIR}/overlay/res.zip" \
  --min-sdk-version 31 \
  --target-sdk-version 35
"${BUILD_TOOLS_DIR}/zipalign" -f -p 4 "${BUILD_DIR}/overlay/unsigned.apk" "${BUILD_DIR}/overlay/aligned.apk"
"${BUILD_TOOLS_DIR}/apksigner" sign \
  --ks "${KEYSTORE}" \
  --ks-pass pass:android \
  --key-pass pass:android \
  --ks-key-alias w737 \
  --out "${OUT_OVERLAY_APK}" \
  "${BUILD_DIR}/overlay/aligned.apk"
"${BUILD_TOOLS_DIR}/apksigner" verify --print-certs "${OUT_OVERLAY_APK}"
ls -lh "${OUT_OVERLAY_APK}"
