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
| FFmpeg Kit Audio (`ffmpeg_kit_flutter_new_audio`) | 4.0.1; Android `com.antonkarpenko:ffmpeg-kit-audio:3.0.1`; Linux `ffmpeg-kit-linux-x86_64-audio-9.1.1` — https://github.com/sk3llo/ffmpeg_kit_flutter | LGPL-3.0-or-later | Android/Linux media probing and audio transcoding (including Opus via libopus); binaries dynamically link FFmpeg shared libraries. Full text: `assets/licenses/ffmpeg-kit-NOTICE.txt`. |
| FFmpeg (libavcodec, libavformat, libavfilter, libavutil, libswresample, libswscale, libavdevice) | 9.1 — https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz | LGPL-3.0-or-later | Shipped as shared libraries inside the Android package and Linux archive; can be replaced. Source is available from the FFmpeg release archive and the FFmpeg Kit build scripts. |
| FFmpeg Kit audio bundled codec libraries | Android: libopus 1.6.1, libogg 1.3.6, libvorbis 1.3.7, LAME 3.100, libilbc 3.0.4, OpenCORE-AMR 0.1.6, shine 3.1.1, SoX Resampler 0.1.3, Speex 1.2.1, TwoLAME 0.4.0, VisualOn AMR-WB 0.1.3, GNU libiconv 1.19.1, cpu_features 0.11.0, LLVM libc++. Linux: the distribution equivalents (libopus0 1.3.1, libogg0 1.3.5, libvorbis0a 1.3.7, libmp3lame0 3.100, libshine3 3.1.1, libsoxr0 0.1.3, libspeex1 1.2~rc1, libtwolame0 0.4.0, libvo-amrwbenc0 0.1.3, libopencore-amrnb0 0.1.5, libilbc 3.0.4, libgomp1 12.3.0) — https://github.com/sk3llo/ffmpeg_kit_flutter | BSD-3-Clause; LGPL-2.0/2.1/3.0-or-later; Apache-2.0; Apache-2.0 WITH LLVM-exception | Compiled into the Android/Linux FFmpeg Kit audio binaries. Full notice and license texts: `assets/licenses/ffmpeg-kit-audio-NOTICE.txt`. Exact source revisions are listed in that file's upstream NOTICE sections. |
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
- FFmpeg Kit 4.0.1: https://github.com/sk3llo/ffmpeg_kit_flutter
  (Android `com.antonkarpenko:ffmpeg-kit-audio:3.0.1`; Linux 9.1.1-audio).
- FFmpeg Kit / FFmpegKitNext source: https://github.com/sk3llo/ffmpeg-kit/tree/android-apple-9.1.1
  (commit `76f7d049c62f`).
- FFmpeg Kit Linux release: https://github.com/sk3llo/ffmpeg_kit_flutter/releases/tag/9.1.1-audio
- FFmpeg 9.1: https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz
- FFmpeg Kit audio bundled libraries: the exact upstream versions, source
  repositories and commits for libopus, libogg, libvorbis, LAME, libilbc,
  libiconv, OpenCORE-AMR, shine, SoX Resampler, Speex, TwoLAME, VisualOn
  AMR-WB, cpu_features and LLVM libc++ are reproduced in
  `assets/licenses/ffmpeg-kit-audio-NOTICE.txt`, together with their license
  files.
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

## LGPL correspondence

FFmpeg, FFmpeg Kit and the LGPL-licensed libraries compiled into the FFmpeg Kit
audio binaries are shipped as replaceable shared libraries. The corresponding
source revisions, license files and upstream build scripts are identified in
`assets/licenses/ffmpeg-kit-audio-NOTICE.txt` and the source links above.
Distributors must keep those source locations available with the binaries so
recipients can rebuild or relink the LGPL components.
