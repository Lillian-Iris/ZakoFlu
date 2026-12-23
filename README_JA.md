<div align="center">
  <img src="assets/icons/app_icon_opaque.png" alt="ZakoFlu" width="120" height="120">

  # ZakoFlu

  [English](README_EN.md) | 日本語 | [简体中文](README.md)
  
  Android と Linux 向けの同人音声クライアント。Kikoeru の自前サーバーまたはオンラインサービスに接続できます。

  [![Flutter](https://img.shields.io/badge/Flutter-3.0+-02569B?logo=flutter)](https://flutter.dev)
  [![Platform](https://img.shields.io/badge/Platform-Android%20%7C%20Linux-lightgrey)](#)
  [![License](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)


</div>

> **ZakoFlu** は [pa-jesusf/KikoFlu](https://github.com/pa-jesusf/KikoFlu) をベースにしたフォークです。
>
> 本ブランチは個人利用のためにいくつかの機能を追加したもので、広範囲なテストは行っていません。安定性や互換性は保証されないため、リスクをご自身で判断し、重要なデータは事前にバックアップしてください。
>
> 上流からの主な変更：
>
> - ダウンロード後に自動でインプレース変換（WAV → FLAC / Opus 192kbps / AAC 256kbps）。`.wav` のファイル名と拡張子はそのまま維持し、実際のエンコード方式を作業ディレクトリ内のファイルに記録します。Android の FLAC エンコードには libFLAC のマルチスレッド処理、Opus には libopus を使用しています。FLAC は 1 ファイルずつ、Opus/AAC は最大 4 ファイルを並行して処理します。ダウンロードおよび変換後に再生可能性の検証を行います。
> - ダウンロードは Range によるレジューム、失敗時のバックオフ再試行、403/404/410 時のリンク自動更新に対応しています。

<div align="center">
  <img src="screenshots/8.png" width="900" alt="ZakoFlu スクリーンショット">
</div>

## 機能

### 🎵 メディア再生
- バックグラウンド再生と自動キャッシュ
- ミニプレーヤー、再生項目、再生位置の永続化
- 再生速度調整
- リピート（単曲 / リスト）・シャッフル再生
- グローバル音声ゲイン（減衰 / 増幅）
- 音声ハプティクス（Beta）：モバイル端末で音声の特徴に応じた振動を制御
- マルチフォーマット対応：音声、動画、テキスト、画像、PDF など
- 作品全体または選択的ダウンロード、並行ダウンロード管理に対応
- オフラインダウンロードの検索・並べ替え
- ローカルにインポートした作品のメタデータ認識に対応

### 📝 字幕システム
- 字幕の自動読み込み
- 字幕のインポート、編集、タイミング調整
- `.vtt`、`.srt`、`.lrc`、`.txt`、`.ass`、`.ssa`、`.sub`、`.idx`、`.sbv`、`.dfxp`、`.ttml` に対応
- 字幕翻訳（再生中に歌詞・セリフをリアルタイム翻訳）
- プレイヤー内で再生中の字幕を翻訳し、完了後にすぐ表示・保存
- 歌詞 / 字幕の全画面表示
- 字幕ライブラリ（SQLite インデックス、高速検索）
- 保存先ディレクトリの変更とドライブ間コピーに対応

### 🎨 インターフェース
- Android と Linux に対応
- Material Design 3 デザイン
- Liquid Glass ナビゲーションバーとミニプレーヤー（互換モード）
- 横画面モードに対応
- ライト・ダークテーマに自動対応
- タイトル、ファイルディレクトリ、テキストファイルの翻訳
- タグ自動翻訳（中国語 / 英語 / 日本語）
- プライバシーモード
- 評価システム
- おすすめ作品機能

### 🔍 検索
- 高度な検索（複数タグ / 除外タグ対応）
- 多次元フィルタ（タグ、評価、発売日など）
- 作品情報の詳細表示

### 🌐 多言語対応
- 简体中文 / 繁體中文 / English / 日本語 / Русский
- 多形式・多言語翻訳に対応

### ⚙️ 設定
- マルチアカウント対応
- カスタムサーバーアドレス（[ガイド](https://github.com/pa-jesusf/KikoFlu/wiki/%E4%BD%BF%E7%94%A8%E8%87%AA%E5%BB%BA%E5%90%8E%E7%AB%AF%E6%9C%8D%E5%8A%A1%E5%99%A8)）、接続遅延テスト可能
- 作品キャッシュと翻訳キャッシュに個別のサイズ上限（翻訳キャッシュは最大 1GB）とクリーンアップ戦略を設定可能
- テーマモード・カラースキームを自由に選択可能
- 翻訳ターゲット言語を個別に設定可能、LLM モードではカスタムのターゲット言語に対応
- 字幕ライブラリの優先度、音声形式の好み、プリロード、音声ゲインなどの再生設定
- 豊富な UI カスタマイズオプション
- アプリ内ログシステム（エクスポート対応）
- アップデートチェック

### 📝 フローティング字幕
- Android と Linux でフローティング字幕に対応
- Android はロック / アンロックとタッチパススルー、Linux デスクトップはクリック透過に対応

---

## ダウンロード

最新バージョンは [Releases](../../releases/latest) からダウンロードできます。

対応プラットフォーム：Android 7.0+（arm64-v8a のみ、targetSdk 37 / Android 17、パッケージ名 `com.zakoflu.app`、オリジナル版との共存可）、Linux（x64）。


## ソースからビルド

### 必要環境
- Flutter SDK 3.44.7（`.fvmrc` 参照）
- Dart SDK 3.12.1+

```bash
git clone https://github.com/Lillian-Iris/ZakoFlu.git
cd ZakoFlu
flutter pub get
```

### ビルドコマンド

| プラットフォーム | コマンド |
|------------------|---------|
| Android（arm64-v8a のみ / Android 17） | `./build_android.sh`（内部で `android/gradlew assembleRelease -Ptarget-platform=android-arm64` を実行、パッケージ名 `com.zakoflu.app`） |
| Linux | `flutter build linux --release`（標準ビルド）；`./build_linux.sh`（任意、ビルド後にライセンスファイルを同梱して tar.gz を作成） |

Linux のビルドには `clang cmake ninja-build pkg-config libgtk-3-dev libjson-glib-dev libmpv-dev libsqlite3-dev` が必要です。実行時にはシステムの libmpv（Ubuntu/Debian では通常 `libmpv1` または `libmpv2`）と SQLite ランタイムが必要です。ZakoFlu の Linux パッケージは **libmpv を同梱しません**。Linux での変換にはシステムの `ffmpeg` も必要です（Opus には libopus を含むビルドが必要で、FLAC は `flac` コマンドを優先し、ない場合は `ffmpeg` にフォールバックします）。標準ビルドの出力は `build/linux/x64/release/bundle/` です。

Linux では ZakoFlu 独自の場所を使用します：設定 `~/.local/share/com.zakoflu.app`、キャッシュ `~/.cache/com.zakoflu.app`、データ `$XDG_DOCUMENTS_DIR/ZakoFlu`（通常は `~/Documents/ZakoFlu`）、フローティング歌詞ログ `~/.local/share/com.zakoflu.app/floating_lyric_linux.log`。上流の `com.meteor.kikoflu` / `KikoFlu` ディレクトリは読み込まず、移行しません。

---

## 関連プロジェクト

- [Kikoeru](https://github.com/Number178/kikoeru-express) — セルフホスト型バックエンドサーバー
- [asmr.one](https://www.asmr.one) — オンラインサービス

## ライセンス

[GPL-3.0 License](LICENSE) · [サードパーティー通知](THIRD_PARTY_NOTICES.md) · [変更通知](NOTICE)

## お問い合わせ

- **バグ報告**：[Issues](../../issues)

---

<div align="center">

  **このプロジェクトが役に立ったら、⭐ Star をいただけると嬉しいです！**

</div>
