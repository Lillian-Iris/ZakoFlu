# Third-Party Notices

ZakoFlu is licensed under **GPL-3.0** (see [LICENSE](LICENSE)) and is
based on [pa-jesusf/KikoFlu](https://github.com/pa-jesusf/KikoFlu) 3.8.2 by
Meteor-Sage / pa-jesusf and contributors. ZakoFlu is an independent fork and
is not affiliated with or endorsed by the upstream authors.

The release packages bundle or depend on the following third-party components.
The full license texts for native components are included under
`assets/licenses/` and shown in **Settings → About → Third-party licenses**.
Flutter package license texts are generated into the application's `NOTICES`
asset and shown in the same screen.

## Native / bundled components

| Component | Version / source | License | Notes |
|-----------|------------------|---------|-------|
| FFmpeg Kit Minimal (`ffmpeg_kit_flutter_new_min`) | 3.7.2 / `com.antonkarpenko:ffmpeg-kit-min:2.2.3` — https://github.com/sk3llo/ffmpeg_kit_flutter | LGPL-3.0-or-later | Android transcoding; binaries dynamically link FFmpeg shared libraries. Source available from the upstream projects. Full text: `assets/licenses/ffmpeg-kit-NOTICE.txt`. |
| FFmpeg (libavcodec, libavformat, libavfilter, libavutil, libswresample, libswscale, libavdevice) | 6.0 LTS — https://ffmpeg.org/download.html | LGPL-3.0-or-later | Shipped as shared libraries inside the Android package; can be replaced in the APK. |
| libusb | 1.0.30 — https://github.com/libusb/libusb | LGPL-2.1-or-later | Vendored under `android/app/src/main/jni/libusb` and linked into `libusb_dac_driver.so`. Corresponding source is in this repository. Full text: `assets/licenses/libusb-LGPL-2.1.txt`. |
| libFLAC | 1.5.0 — https://xiph.org/flac/ | BSD-3-Clause | Vendored under `android/app/src/main/cpp/third_party/flac` and linked into `libflac_encoder.so` for multithreaded FLAC encoding on Android. Corresponding source is in this repository. Full text: `assets/licenses/libFLAC-COPYING.Xiph.txt`. |
| mpv / libmpv (Linux build only) | via `media_kit_libs_linux` — https://github.com/mpv-player/mpv | GPL-2.0-or-later (some parts LGPL-2.1+) | Bundled with the Linux desktop package. Full text: `assets/licenses/mpv-GPL-2.0.txt`. |

## Bundled third-party source mirrors

| Component | Version | License | Modifications |
|-----------|---------|---------|---------------|
| `just_audio` | 0.9.44 | MIT | Forked in `third_party/just_audio`; adds `AudioSinkHook` to inject a custom Media3 `AudioSink` (USB DAC output). Original `LICENSE` retained. |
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

The complete corresponding source for ZakoFlu is this repository. When
distributing binaries, publish the matching source tag/commit and keep the
`LICENSE`, `THIRD_PARTY_NOTICES.md`, `third_party/*/LICENSE` and
`assets/licenses/` files available.
