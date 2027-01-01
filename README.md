<div align="center">
  <img src="assets/icons/app_icon_opaque.png" alt="ZakoFlu" width="120" height="120">

  # ZakoFlu

  [English](README_EN.md) | [日本語](README_JA.md) | 简体中文
  
  一个面向 Android 与 Linux 的同人音声客户端，支持连接 Kikoeru 自建服务器或在线服务

  [![Flutter](https://img.shields.io/badge/Flutter-3.0+-02569B?logo=flutter)](https://flutter.dev)
  [![Platform](https://img.shields.io/badge/Platform-Android%20%7C%20Linux-lightgrey)](#)
  [![License](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)


</div>

> **ZakoFlu** 是基于 [pa-jesusf/KikoFlu](https://github.com/pa-jesusf/KikoFlu) 的分支。
>
> 本分支在自用需求基础上增加了一些功能，尚未经过广泛测试，不保证稳定性与兼容性；请自行评估风险，重要数据请提前备份。
>
> 相对上游的主要改动：
>
> - 下载后自动原地转码（WAV → FLAC / Opus 192kbps / AAC 256kbps，保持 `.wav` 文件名与后缀不变，通过作品目录内的文件标记实际编码）；Android 的 FLAC 编码使用 libFLAC 多线程加速，Opus 使用 libopus；FLAC 每次只处理一个文件，Opus/AAC 最多 4 个文件并行；下载和转码完成后会进行可播放性校验。
> - 下载支持 Range 断点续传、失败退避重试与 403/404/410 链接自动刷新。
> - Android 支持 USB DAC 独占输出（实验性；内置 libusb 1.0.30，经 USB 音频类直出 PCM，绕过系统混音；在设置中开关，失败自动回退系统输出，声道交换与倍速保持可用，音量跟随系统媒体音量）。

<div align="center">
  <img src="screenshots/8.png" width="900" alt="ZakoFlu 截图">
</div>

## 特性

### 🎵 媒体播放
- 后台播放与自动缓存机制
- 迷你播放器、播放项目与播放进度持久化
- 倍速播放
- 单曲循环、列表循环、随机播放
- 音频触感反馈（Beta）：移动端根据声音特征控制设备振动
- 多媒体支持：音频、视频、文本、图片、PDF 等
- 支持整部作品或选择性下载，并支持并发下载管理
- 离线下载搜索与排序
- 支持本地导入作品的元数据识别

### 📝 字幕系统
- 自动字幕加载
- 字幕导入、编辑、调轴
- 支持 `.vtt`、`.srt`、`.lrc`、`.txt`、`.ass`、`.ssa`、`.sub`、`.idx`、`.sbv`、`.dfxp`、`.ttml`
- 字幕翻译（播放时实时翻译歌词/台词）
- 播放器内翻译当前播放字幕，完成后立即显示并保存
- 歌词/字幕全屏显示
- 字幕库（SQLite 索引，快速检索）
- 支持修改保存目录与跨硬盘拷贝

### 🎨 界面
- 支持 Android 与 Linux
- Material Design 3 设计规范
- 液态玻璃导航栏与迷你播放器（兼容模式）
- 横屏模式支持
- 明暗主题自适应
- 标题、文件目录、文本文件翻译
- 标签自动翻译（中/英/日）
- 防社死模式
- 评分系统
- 推荐作品功能

### 🔍 搜索
- 高级搜索，支持多标签 / 排除标签
- 多维度筛选（标签、评分、发售日期等）
- 完整作品信息展示

### 🌐 国际化
- 简体中文 / 繁體中文 / English / 日本語 / Русский
- 多形式、多语言翻译支持

### ⚙️ 设置
- 多账户支持
- 自定义服务器地址（[使用指南](https://github.com/pa-jesusf/KikoFlu/wiki/%E4%BD%BF%E7%94%A8%E8%87%AA%E5%BB%BA%E5%90%8E%E7%AB%AF%E6%9C%8D%E5%8A%A1%E5%99%A8)），可测试连接延迟
- 作品缓存与翻译缓存分别设置大小上限（翻译缓存最高 1GB）及清理策略
- 主题模式、配色方案自由选择
- 翻译目标语言可单独设置，LLM 模式支持自定义目标语言
- 字幕库优先级、音频格式偏好、预加载等播放设置
- 丰富的界面自定义选项
- 应用内日志系统（支持导出）
- 更新检查

### 📝 悬浮字幕
- Android 与 Linux 支持悬浮字幕
- Android 支持锁定 / 解锁与触控穿透，Linux 桌面支持点击穿透

---

## 下载

前往 [Releases](../../releases/latest) 下载最新版本。

支持平台：Android 7.0+（仅 arm64-v8a，targetSdk 37 / Android 17；包名 `com.zakoflu.app`，可与原版共存）、Linux（x64）。


## 源码构建

### 环境要求
- Flutter SDK 3.44.7（见 `.fvmrc`）
- Dart SDK 3.12.1+

```bash
git clone https://github.com/Lillian-Iris/ZakoFlu.git
cd ZakoFlu
flutter pub get
```

### 构建命令

| 平台 | 命令 |
|------|------|
| Android（仅 arm64-v8a / Android 17） | `./build_android.sh`（内部调用 `android/gradlew assembleRelease -Ptarget-platform=android-arm64`，包名 `com.zakoflu.app`） |
| Linux | `flutter build linux --release`（标准构建）；`./build_linux.sh`（可选，在构建后复制许可证并打包 tar.gz） |

Linux 构建需要 `clang cmake ninja-build pkg-config libgtk-3-dev libjson-glib-dev libmpv-dev libsqlite3-dev`；运行时需要系统提供 libmpv（Ubuntu/Debian 通常为 `libmpv1` 或 `libmpv2`）和 SQLite 运行库。ZakoFlu 的 Linux 包**不捆绑 libmpv**。Linux 端转码还依赖系统的 `ffmpeg`（Opus 编码需要带 libopus 的版本；FLAC 会优先调用 `flac` 命令，缺失时回退 `ffmpeg`）。标准构建产物位于 `build/linux/x64/release/bundle/`。

Linux 端使用 ZakoFlu 自己的位置：配置目录 `~/.local/share/com.zakoflu.app`，缓存 `~/.cache/com.zakoflu.app`，数据目录 `$XDG_DOCUMENTS_DIR/ZakoFlu`（通常是 `~/文档/ZakoFlu` 或 `~/Documents/ZakoFlu`），悬浮歌词日志 `~/.local/share/com.zakoflu.app/floating_lyric_linux.log`。不会读取或迁移上游的 `com.meteor.kikoflu` / `KikoFlu` 目录。

---

## 相关项目

- [Kikoeru](https://github.com/Number178/kikoeru-express) — 自建后端服务器
- [asmr.one](https://www.asmr.one) — 在线服务

## 开源协议

[GPL-3.0 License](LICENSE) · [第三方组件声明](THIRD_PARTY_NOTICES.md) · [修改声明](NOTICE)

## 联系方式

- **问题反馈**：[Issues](../../issues)

---

<div align="center">

  **如果这个项目对你有帮助，请给个 ⭐ Star 支持一下！**

</div>
