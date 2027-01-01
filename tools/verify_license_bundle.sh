#!/usr/bin/env bash
# Verifies that release artifacts contain the required GPL/third-party notices.
# Usage: tools/verify_license_bundle.sh <apk-file | linux-bundle-directory>
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 <apk-file | linux-bundle-directory>" >&2
  exit 2
fi

TARGET="$1"
LICENSE_ASSETS=(
  LICENSE
  assets/licenses/zakoflu-NOTICE.txt
  assets/licenses/ffmpeg-kit-NOTICE.txt
  assets/licenses/ffmpeg-kit-audio-NOTICE.txt
  assets/licenses/libFLAC-COPYING.Xiph.txt
  assets/licenses/pdfium-NOTICE.txt
  assets/licenses/androidx-datastore-NOTICE.txt
  assets/licenses/mimalloc-NOTICE.txt
  assets/licenses/mpv-GPL-2.0.txt
  assets/licenses/libusb-LGPL-2.1.txt
)

if [ -f "$TARGET" ] && [[ "$TARGET" == *.apk ]]; then
  for asset in "${LICENSE_ASSETS[@]}"; do
    if ! unzip -Z1 "$TARGET" | grep -Fxq "assets/flutter_assets/$asset"; then
      echo "Missing license asset in APK: assets/flutter_assets/$asset" >&2
      exit 1
    fi
  done
elif [ -d "$TARGET" ]; then
  for file in LICENSE NOTICE THIRD_PARTY_NOTICES.md; do
    if [ ! -s "$TARGET/$file" ]; then
      echo "Missing license file in Linux bundle: $file" >&2
      exit 1
    fi
  done
  for asset in "${LICENSE_ASSETS[@]}"; do
    if [ ! -s "$TARGET/data/flutter_assets/$asset" ]; then
      echo "Missing license asset in Linux bundle: data/flutter_assets/$asset" >&2
      exit 1
    fi
  done
else
  echo "Target is neither an APK file nor a Linux bundle directory: $TARGET" >&2
  exit 2
fi

echo "License bundle OK: $TARGET"
