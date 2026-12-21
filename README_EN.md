<div align="center">
  <img src="assets/icons/app_icon_opaque.png" alt="ZakoFlu" width="120" height="120">

  # ZakoFlu

  English | [日本語](README_JA.md) | [简体中文](README.md)
  
  A cross-platform doujin voice client. Supports self-hosted Kikoeru servers and online services.

> **ZakoFlu** is an independent fork based on [pa-jesusf/KikoFlu](https://github.com/pa-jesusf/KikoFlu) 3.8.2, continuing under GPL-3.0 with original attribution. Maintained by [Lillian-Iris](https://github.com/Lillian-Iris). Modified since 2026-12-19; see [NOTICE](NOTICE).
> Changes since upstream: in-place WAV transcoding (auto/manual), Range-resumable downloads and Android/Linux-only maintenance.

  [![Flutter](https://img.shields.io/badge/Flutter-3.0+-02569B?logo=flutter)](https://flutter.dev)
  [![Platform](https://img.shields.io/badge/Platform-Android%20%7C%20Linux-lightgrey)](#)
  [![License](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)


</div>

<div align="center">
  <img src="screenshots/8.png" width="900" alt="ZakoFlu Screenshot">
</div>

## Features

### 🎵 Media Playback
- Background playback with automatic caching
- Persistent Mini Player item and playback position
- Playback speed control
- Loop (single / list) and shuffle modes
- Global audio gain with attenuation and amplification
- Audio haptics (Beta): mobile devices vibrate based on audio characteristics
- Multi-format support: audio, video, text, images, PDF, etc.
- Full or selective download with concurrent download management
- Offline download search and sorting
- Local imported work metadata recognition

### 📝 Subtitle System
- Automatic subtitle loading
- Subtitle import, editing, and timing adjustment
- Supports `.vtt`, `.srt`, `.lrc`, `.txt`, `.ass`, `.ssa`, `.sub`, `.idx`, `.sbv`, `.dfxp`, and `.ttml`
- Real-time subtitle / lyric translation during playback
- Translate subtitles for the current playback directly in the player, with immediate display and saving when complete
- Fullscreen lyrics / subtitle display
- Subtitle library (SQLite indexed, fast search)
- Custom save directory with cross-drive copy support

### 🎨 Interface
- Supports Android and Linux
- Material Design 3
- Liquid Glass navigation and Mini Player with a compatible fallback
- Landscape mode support
- Light and dark theme
- Title, file directory, and text file translation
- Automatic tag translation (Chinese / English / Japanese)
- Privacy mode
- Rating system
- Recommendations

### 🔍 Search
- Advanced search with multi-tag / exclude-tag support
- Multi-dimensional filtering (tags, rating, release date, etc.)
- Detailed work information display

### 🌐 Internationalization
- 简体中文 / 繁體中文 / English / 日本語 / Русский
- Multi-format, multilingual translation support

### ⚙️ Settings
- Multi-account support
- Custom server address ([Guide](https://github.com/pa-jesusf/KikoFlu/wiki/%E4%BD%BF%E7%94%A8%E8%87%AA%E5%BB%BA%E5%90%8E%E7%AB%AF%E6%9C%8D%E5%8A%A1%E5%99%A8)) with connection latency testing
- Separate size limits and cleanup strategies for work cache and translation cache (translations up to 1GB)
- Theme and color scheme customization
- Separate translation target language setting, with custom target languages in LLM mode
- Playback settings for subtitle-library priority, preferred audio format, preloading, and audio gain
- Extensive UI customization options
- In-app log system (with export)
- Update checker

### 📝 Floating Lyrics
- Available on Android and Linux
- Android supports lock / unlock and touch passthrough; Linux desktop supports click-through mode

---

## Download

Go to [Releases](../../releases/latest) for the latest version.

Platforms: Android (arm64-v8a) and Linux (x64)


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
| Android (arm64-v8a / API 37) | `./build_android.sh` |
| Linux | `flutter build linux --release` |

Linux builds require `clang cmake ninja-build patchelf pkg-config libgtk-3-dev libjson-glib-dev libmpv-dev libsqlite3-dev`; at runtime the system must provide libmpv (usually `libmpv1` or `libmpv2` on Ubuntu/Debian) and the SQLite runtime library. The ZakoFlu Linux archive **does not bundle libmpv**.

On Linux, ZakoFlu uses its own locations: config `~/.local/share/com.zakoflu.app`, cache `~/.cache/com.zakoflu.app`, data `$XDG_DOCUMENTS_DIR/ZakoFlu` (usually `~/Documents/ZakoFlu`), and floating lyrics log `~/.local/share/ZakoFlu/logs`. It does not read or migrate the upstream `com.meteor.kikoflu` / `KikoFlu` directories.

---

## Related Projects

- [Kikoeru](https://github.com/Number178/kikoeru-express) — Self-hosted backend server
- [asmr.one](https://www.asmr.one) — Online service

## License

[GPL-3.0 License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Modification notice](NOTICE)

## Contact

- **Bug Reports**: [Issues](../../issues)
