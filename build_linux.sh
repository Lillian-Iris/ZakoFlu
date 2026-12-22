#!/bin/bash
set -e
cd "$(dirname "$0")"

echo "Building ZakoFlu for Linux..."

flutter clean
flutter pub get
flutter build linux --release

BUILD_DIR="build/linux/x64/release/bundle"
echo "Build output: $BUILD_DIR"

# FFmpeg Kit's prebuilt libraries are loaded with dlopen() and ship without an
# RPATH. Point them at the sibling lib/ directory so libavdevice/libavcodec can
# be resolved at runtime.
if ! command -v patchelf >/dev/null 2>&1; then
  echo "patchelf is required to make the bundled FFmpeg libraries loadable." >&2
  exit 1
fi
find "$BUILD_DIR/lib" -maxdepth 1 -type f \
  \( -name 'libffmpegkit.so.*' -o -name 'libav*.so.*' -o -name 'libsw*.so.*' \) \
  -print0 | while IFS= read -r -d '' lib; do
    patchelf --set-rpath '$ORIGIN' "$lib"
  done

# Make the GPL notice and third-party license files part of the archive too.
cp LICENSE NOTICE THIRD_PARTY_NOTICES.md "$BUILD_DIR/"
tools/verify_license_bundle.sh "$BUILD_DIR"

# Create tar.gz package
VERSION_RAW=$(grep '^version:' pubspec.yaml | head -1 | awk '{print $2}')
VERSION="${VERSION_RAW%%+*}"
tar -czf "ZakoFlu-${VERSION}-linux-x64.tar.gz" -C "$BUILD_DIR" .
echo "Package created: ZakoFlu-${VERSION}-linux-x64.tar.gz"
