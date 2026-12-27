import '../../l10n/app_localizations.dart';
import '../services/log_service.dart';
import '../utils/error_classification.dart';

export '../utils/error_classification.dart';

/// Returns the localized message for a classified error.
String userFacingErrorKind(S l10n, UserErrorKind kind) {
  return switch (kind) {
    UserErrorKind.cancelled => l10n.errorCancelled,
    UserErrorKind.network => l10n.networkConnectionFailed,
    UserErrorKind.timeout => l10n.timeout,
    UserErrorKind.auth => l10n.errorAuthRequired,
    UserErrorKind.server => l10n.errorServer,
    UserErrorKind.dataFormat => l10n.errorDataFormat,
    UserErrorKind.storage => l10n.errorStorage,
    UserErrorKind.unknown => l10n.unknownError,
  };
}

/// Classifies [error], logs the raw detail (redacted by LogService), and
/// returns a short localized message suitable for a snackbar, inline error,
/// or dialog.
String userFacingError(S l10n, Object error, {String? tag}) {
  final kind = classifyUserError(error);
  final detail = '[UI] ${error.runtimeType}: $error';
  if (kind == UserErrorKind.cancelled) {
    LogService.instance.debug(detail, tag: tag ?? 'UIError');
  } else {
    LogService.instance.warning(detail, tag: tag ?? 'UIError');
  }
  return userFacingErrorKind(l10n, kind);
}
