/// Target formats for in-place WAV transcoding.
///
/// Transcoding keeps the original file name and `.wav` suffix so the existing
/// download recognition, metadata tree and offline playback paths stay valid.
/// The real codec is recorded in the work directory marker file managed by
/// [TranscodeMarkerService].
enum TranscodeFormat {
  none('none', 'WAV'),
  flac('flac', 'FLAC'),

  /// Legacy format: no longer offered for new conversions, but kept so old
  /// markers (`.zakoflu_transcode.json`) and UI badges keep their real codec.
  alac('alac', 'ALAC'),
  opus('opus', 'Opus'),
  aac('aac', 'AAC');

  const TranscodeFormat(this.value, this.displayName);

  /// Persisted preference / marker value.
  final String value;

  /// Human readable codec name.
  final String displayName;

  /// SharedPreferences key for automatic transcoding after download.
  static const String preferenceKey = 'transcode_after_download_format';

  /// Formats offered for manual / automatic conversion (excludes none).
  static const List<TranscodeFormat> targets = [
    TranscodeFormat.flac,
    TranscodeFormat.opus,
    TranscodeFormat.aac,
  ];

  bool get isEnabled => this != TranscodeFormat.none;

  static TranscodeFormat fromValue(String? value) {
    for (final format in values) {
      if (format.value == value) return format;
    }
    return TranscodeFormat.none;
  }

  /// Reads the persisted auto-transcode preference. Preferences written by
  /// older versions may still say `alac`; that format is no longer offered, so
  /// fall back to the closest lossless target instead of silently keeping it.
  static TranscodeFormat fromPreferenceValue(String? value) {
    final format = fromValue(value);
    return format == TranscodeFormat.alac ? TranscodeFormat.flac : format;
  }
}
