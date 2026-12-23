import '../../l10n/app_localizations.dart';
import '../models/transcode_format.dart';

/// Format label used in the settings and format picker, including the
/// encoder parameters so users can tell the options apart.
String transcodeFormatOptionLabel(S l10n, TranscodeFormat format) {
  return switch (format) {
    TranscodeFormat.flac => '${format.displayName} level 5',
    TranscodeFormat.opus => '${format.displayName} 192kbps',
    TranscodeFormat.aac => '${format.displayName} 256kbps',
    TranscodeFormat.alac ||
    TranscodeFormat.none =>
      format.displayName,
  };
}
