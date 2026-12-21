# Third-Party Notices

ZakoFlu is licensed under **GPL-3.0** (see [LICENSE](LICENSE)) and is
based on [pa-jesusf/KikoFlu](https://github.com/pa-jesusf/KikoFlu) 3.8.2 by
Meteor-Sage / pa-jesusf and contributors. ZakoFlu is an independent fork and
is not affiliated with or endorsed by the upstream authors. Modifications
began on 2026-12-19; see [NOTICE](NOTICE).

ZakoFlu is maintained by Lillian-Iris and contributors.

The release packages bundle or depend on the following third-party components.
The full license texts for native components are included under
`assets/licenses/` and shown in **Settings → About → Third-party licenses**.
Flutter package license texts are generated into the application's `NOTICES`
asset and shown in the same screen. Flutter engine native libraries (including
Skia, Dart and LLVM libc++) and Dart/Flutter package licenses are covered by
that generated `NOTICES` asset.

## Native / bundled components

| Component | Version / source | License | Notes |
|-----------|------------------|---------|-------|
| FFmpeg Kit Minimal (`ffmpeg_kit_flutter_new_min`) | 3.7.2; Android `com.antonkarpenko:ffmpeg-kit-min:2.2.3`; Linux `ffmpeg-kit-linux-x86_64-min-8.1.2` — https://github.com/sk3llo/ffmpeg_kit_flutter | LGPL-3.0-or-later | Android transcoding and Linux media tooling; binaries dynamically link FFmpeg shared libraries. Full text: `assets/licenses/ffmpeg-kit-NOTICE.txt`. |
| FFmpeg (libavcodec, libavformat, libavfilter, libavutil, libswresample, libswscale, libavdevice) | 8.1.2 — https://ffmpeg.org/releases/ffmpeg-8.1.2.tar.xz | LGPL-3.0-or-later | Shipped as shared libraries inside the Android package and Linux archive; can be replaced. Source is available from the FFmpeg release archive and the FFmpeg Kit build scripts. |
| libFLAC | 1.5.0 — https://xiph.org/flac/ | BSD-3-Clause | Vendored under `android/app/src/main/cpp/third_party/flac` and linked into `libflac_encoder.so` for multithreaded FLAC encoding on Android. Corresponding source is in this repository. Full text: `assets/licenses/libFLAC-COPYING.Xiph.txt`. |
| PDFium / PdfiumAndroid / AndroidPdfViewer / FreeType / libpng | via `flutter_pdfview` 1.4.3 and `io.github.oothp:android-pdf-viewer:3.2.0-beta05` — https://pdfium.googlesource.com/pdfium/ · https://github.com/barteksc/PdfiumAndroid · https://github.com/DImuthuUpe/AndroidPdfViewer | PDFium BSD-3-Clause; PdfiumAndroid and AndroidPdfViewer Apache-2.0; FreeType FTL or GPL-2.0-or-later; libpng License | Android PDF viewer native libraries (`libjniPdfium.so`, `libmodpdfium.so`, `libmodft2.so`, `libmodpng.so`). Full texts: `assets/licenses/pdfium-NOTICE.txt`. |
| AndroidX DataStore (`libdatastore_shared_counter.so`) | AndroidX — https://android.googlesource.com/platform/frameworks/support/+/androidx-main/datastore/ | Apache-2.0 | Android only; used by the shared_preferences plugin. Full text: `assets/licenses/androidx-datastore-NOTICE.txt`. |
| mimalloc | 2.1.2 — https://github.com/microsoft/mimalloc/tree/v2.1.2 | MIT | Statically linked into the Linux executable via `media_kit_libs_linux`. Full text: `assets/licenses/mimalloc-NOTICE.txt`. |
| mpv / libmpv (Linux desktop runtime dependency) | via `media_kit` — https://github.com/mpv-player/mpv | GPL-2.0-or-later (some parts LGPL-2.1+) | **Not bundled** in the ZakoFlu Linux archive; `media_kit` loads the system `libmpv.so` at runtime. Install the distribution's libmpv package. Full text: `assets/licenses/mpv-GPL-2.0.txt`. Distributors that bundle libmpv must provide the corresponding mpv source. |

## Bundled third-party source mirrors

| Component | Version | License | Modifications |
|-----------|---------|---------|---------------|
| `just_audio_media_kit` | 2.1.0 | Unlicense | Forked in `third_party/just_audio_media_kit`; propagates libmpv open errors to pending `load()`. Original `LICENSE` retained. |
| `real_liquid_glass` | 0.3.0 | MIT | Forked in `third_party/real_liquid_glass`; clip/compositing adjustments for the Flutter fallback. Original `LICENSE` retained. |
| `audio_service` | pinned git commit `e0ce7e02a0759cf8aea997655351804517f2442d` | MIT | Unmodified upstream dependency. |

## Other Dart / Flutter dependencies

All other direct and transitive dependencies listed in `pubspec.lock` are
distributed under permissive licenses (MIT, BSD-2/3-Clause, Apache-2.0,
Unlicense) unless noted above. Their copyright notices and full license texts
are collected automatically by Flutter into the generated `NOTICES` bundle and
displayed in the app under **Third-party licenses**. For an authoritative list
see `pubspec.lock` and each package's `LICENSE` file.

## Source availability

The complete corresponding source for ZakoFlu is available at
https://github.com/Lillian-Iris/ZakoFlu. Release source archives are published
from the matching release tag/commit.

Additional corresponding source and build information:

- libFLAC: vendored in this repository under
  `android/app/src/main/cpp/third_party/flac`.
- FFmpeg Kit 3.7.2: https://github.com/sk3llo/ffmpeg_kit_flutter
  (Android `com.antonkarpenko:ffmpeg-kit-min:2.2.3`; Linux 8.1.2-min).
- FFmpeg Kit Android source: https://github.com/sk3llo/ffmpeg_kit_flutter_android/tree/min
- FFmpeg Kit Linux release: https://github.com/sk3llo/ffmpeg_kit_flutter/releases/tag/8.1.2-min
- FFmpeg 8.1.2: https://ffmpeg.org/releases/ffmpeg-8.1.2.tar.xz
- PDFium: https://pdfium.googlesource.com/pdfium/
- PdfiumAndroid: https://github.com/barteksc/PdfiumAndroid
- AndroidPdfViewer: https://github.com/DImuthuUpe/AndroidPdfViewer
- FreeType: https://freetype.org/ · libpng: http://www.libpng.org/
- AndroidX DataStore: https://android.googlesource.com/platform/frameworks/support/+/androidx-main/datastore/
- mimalloc 2.1.2: https://github.com/microsoft/mimalloc/tree/v2.1.2
- mpv: https://github.com/mpv-player/mpv (system dependency on Linux)

When distributing binaries, publish the matching source tag/commit and keep
`LICENSE`, `NOTICE`, `THIRD_PARTY_NOTICES.md`, `third_party/*/LICENSE` and
`assets/licenses/` available. The Linux archive includes `LICENSE`, `NOTICE`
and `THIRD_PARTY_NOTICES.md` at its root.
