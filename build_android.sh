#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

# ZakoFlu Android 构建：仅 arm64-v8a，目标 Android 17（API 37.0，包名 com.zakoflu.app）
VERSION_RAW=$(grep '^version:' pubspec.yaml | head -1 | awk '{print $2}')
VERSION="${VERSION_RAW%%+*}"
BUILD="${VERSION_RAW#*+}"
if [ "$BUILD" = "$VERSION_RAW" ]; then
  BUILD=1
fi

# 直接调用 gradlew 时 Flutter 不会刷新 local.properties，这里按 pubspec 同步
# versionName / versionCode，避免 versionCode 一直停留在 1。
if [ -f android/local.properties ]; then
  tmp_props="$(mktemp)"
  grep -v -E '^flutter\.(versionName|versionCode)=' android/local.properties > "$tmp_props" || true
  printf 'flutter.versionName=%s\nflutter.versionCode=%s\n' "$VERSION" "$BUILD" >> "$tmp_props"
  mv "$tmp_props" android/local.properties
fi

cd android
./gradlew assembleRelease -Ptarget-platform=android-arm64 -Ptree-shake-icons=true
cd ..

OUT="build/app/outputs/flutter-apk/app-release.apk"
DEST="ZakoFlu-${VERSION}-android-arm64-release.apk"
cp "$OUT" "$DEST"
tools/verify_license_bundle.sh "$DEST"
echo "APK: $DEST"
