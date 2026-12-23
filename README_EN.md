<div align="center">
  <img src="assets/icons/app_icon_opaque.png" alt="ZakoFlu" width="120" height="120">

  # ZakoFlu

  English | [日本語](README_JA.md) | [简体中文](README.md)
  
  A doujin voice client for Android and Linux. Supports connecting to self-hosted Kikoeru servers or online services.

  [![Flutter](https://img.shields.io/badge/Flutter-3.0+-02569B?logo=flutter)](https://flutter.dev)
  [![Platform](https://img.shields.io/badge/Platform-Android%20%7C%20Linux-lightgrey)](#)
  [![License](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)


</div>

> **ZakoFlu** is a fork based on [pa-jesusf/KikoFlu](https://github.com/pa-jesusf/KikoFlu).
>
> This branch adds some features for personal use. It has not been widely tested, and stability and compatibility are not guaranteed; please assess the risks yourself and back up important data.
>
> Main changes relative to upstream:
>
> - Automatic in-place transcoding after download (WAV → FLAC / Opus 192 kbps / AAC 256 kbps; keeps the `.wav` filename and extension unchanged, and records the actual encoding in a marker file inside the work directory); Android FLAC encoding uses multithreaded libFLAC acceleration and Opus uses libopus; FLAC processes one file at a time while Opus/AAC process up to four files in parallel; playability checks are performed after download and transcoding.
> - Downloads support Range-based resumption, retry with backoff, and automatic link refresh on 403/404/410.

<div align="center">
  <img src="screenshots/8.png" width="900" alt="ZakoFlu Screenshot">
</div>

## Features

### 🎵 Media Playback
- Background playback with automatic caching
- Mini Player, playback items, and playback position persistence
- Playback speed control
- Loop (single / list) and shuffle modes
- Global audio gain (attenuation and amplification)
- Audio haptics (Beta): mobile devices vibrate based on audio characteristics
- Multi-format support: audio, video, text, images, PDF, etc.
- Full-work or selective downloads with concurrent download management
- Offline download search and sorting
- Metadata recognition for locally imported works

### 📝 Subtitle System
- Automatic subtitle loading
- Subtitle import, editing, and timing adjustment
- Supports `.vtt`, `.srt`, `.lrc`, `.txt`, `.ass`, `.ssa`, `.sub`, `.idx`, `.sbv`, `.dfxp`, and `.ttml`
- Subtitle translation (real-time lyric/dialogue translation during playback)
- Translate the currently playing subtitle in the player; display and save it immediately when complete
- Fullscreen lyrics / subtitle display
- Subtitle library (SQLite indexed, fast search)
- Custom save directory and cross-drive copy support

### 🎨 Interface
- Supports Android and Linux
- Material Design 3
- Liquid Glass navigation bar and Mini Player (compatibility mode)
- Landscape mode support
- Adaptive light and dark themes
- Title, file directory, and text file translation
- Automatic tag translation (Chinese / English / Japanese)
- Privacy mode
- Rating system
- Recommendations

### 🔍 Search
- Advanced search with multi-tag / exclude-tag support
- Multi-dimensional filtering (tags, ratings, release date, etc.)
- Complete work information display

### 🌐 Internationalization
- 简体中文 / 繁體中文 / English / 日本語 / Русский
- Multi-format, multilingual translation support

### ⚙️ Settings
- Multi-account support
- Custom server address ([Guide](https://github.com/pa-jesusf/KikoFlu/wiki/%E4%BD%BF%E7%94%A8%E8%87%AA%E5%BB%BA%E5%90%8E%E7%AB%AF%E6%9C%8D%E5%8A%A1%E5%99%A8)) with connection latency testing
- Separate size limits and cleanup strategies for work cache and translation cache (translation cache up to 1GB)
- Free choice of theme mode and color scheme
- Separate translation target language setting; LLM mode supports custom target languages
- Playback settings for subtitle library priority, preferred audio format, preloading, audio gain, etc.
- Extensive UI customization options
- In-app log system (with export)
- Update checker

### 📝 Floating Lyrics
- Floating lyrics supported on Android and Linux
- Android supports lock / unlock and touch passthrough; Linux desktop supports click-through mode

---

## Download

Go to [Releases](../../releases/latest) to download the latest version.

Supported platforms: Android 7.0+ (arm64-v8a only, targetSdk 37 / Android 17; package `com.zakoflu.app`, can coexist with the original app), Linux (x64).


## Build from Source

### Requirements
- Flutter SDK 3.44.7 (see `.fvmrc`)
- Dart SDK 3.12.1+

```bash
git clone https://github.com/Lillian-Iris/ZakoFlu.git
cd ZakoFlu
flutter pub get
```

### Build Commands

| Platform | Command |
|----------|---------|
| Android (arm64-v8a only / Android 17) | `./build_android.sh` (internally runs `android/gradlew assembleRelease -Ptarget-platform=android-arm64`, package `com.zakoflu.app`) |
| Linux | `flutter build linux --release` (standard build); `./build_linux.sh` (optional, copies license files and creates the tar.gz after the build) |

Linux builds require `clang cmake ninja-build pkg-config libgtk-3-dev libjson-glib-dev libmpv-dev libsqlite3-dev`; at runtime the system must provide libmpv (usually `libmpv1` or `libmpv2` on Ubuntu/Debian) and the SQLite runtime library. The ZakoFlu Linux archive **does not bundle libmpv**. Transcoding on Linux also requires the system `ffmpeg` (Opus needs a build with libopus; FLAC prefers the `flac` command and falls back to `ffmpeg`). The standard build output is in `build/linux/x64/release/bundle/`.

On Linux, ZakoFlu uses its own locations: config `~/.local/share/com.zakoflu.app`, cache `~/.cache/com.zakoflu.app`, data `$XDG_DOCUMENTS_DIR/ZakoFlu` (usually `~/Documents/ZakoFlu`), and floating lyrics log `~/.local/share/com.zakoflu.app/floating_lyric_linux.log`. It does not read or migrate the upstream `com.meteor.kikoflu` / `KikoFlu` directories.

---

## Related Projects

- [Kikoeru](https://github.com/Number178/kikoeru-express) — Self-hosted backend server
- [asmr.one](https://www.asmr.one) — Online service

## License

[GPL-3.0 License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Modification notice](NOTICE)

## Contact

- **Bug Reports**: [Issues](../../issues)

---

<div align="center">

  **If this project helps you, please give it a ⭐ Star!**

</div>
