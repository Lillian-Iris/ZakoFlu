/// Target formats for in-place WAV transcoding.
///
/// Transcoding keeps the original file name and `.wav` suffix so the existing
/// download recognition, metadata tree and offline playback paths stay valid.
/// The real codec is recorded in the work directory marker file managed by
/// [TranscodeMarkerService].
enum TranscodeFormat {
  none('none', 'WAV'),
  flac('flac', 'FLAC'),
  alac('alac', 'ALAC'),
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
    TranscodeFormat.alac,
    TranscodeFormat.aac,
  ];

  bool get isEnabled => this != TranscodeFormat.none;

  static TranscodeFormat fromValue(String? value) {
    for (final format in values) {
      if (format.value == value) return format;
    }
    return TranscodeFormat.none;
  }
}
