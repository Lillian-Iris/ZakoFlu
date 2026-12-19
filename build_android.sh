#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

# ZakoFlu Android 构建：仅 arm64-v8a，目标 Android 17（API 37.0，包名 com.zakoflu.app）
VERSION=$(grep '^version:' pubspec.yaml | head -1 | awk '{print $2}' | cut -d+ -f1)

cd android
./gradlew assembleRelease -Ptarget-platform=android-arm64
cd ..

OUT="build/app/outputs/flutter-apk/app-release.apk"
DEST="ZakoFlu-${VERSION}-android-arm64-release.apk"
cp "$OUT" "$DEST"
echo "APK: $DEST"
