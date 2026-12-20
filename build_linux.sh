#!/bin/bash
set -e
cd "$(dirname "$0")"

echo "Building ZakoFlu for Linux..."

flutter clean
flutter pub get
flutter build linux --release

BUILD_DIR="build/linux/x64/release/bundle"
echo "Build output: $BUILD_DIR"

# Make the GPL notice and third-party license files part of the archive too.
cp LICENSE NOTICE THIRD_PARTY_NOTICES.md "$BUILD_DIR/"
tools/verify_license_bundle.sh "$BUILD_DIR"

# Create tar.gz package
VERSION=$(grep 'version:' pubspec.yaml | head -1 | awk '{print $2}')
tar -czf "ZakoFlu-${VERSION}-linux-x64.tar.gz" -C "$BUILD_DIR" .
echo "Package created: ZakoFlu-${VERSION}-linux-x64.tar.gz"
