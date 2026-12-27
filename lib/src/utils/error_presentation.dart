import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import '../../l10n/app_localizations.dart';
import '../models/api_exception.dart';
import '../services/log_service.dart';

/// Language-neutral categories for errors that are shown to the user.
enum UserErrorKind {
  cancelled,
  network,
  timeout,
  auth,
  server,
  dataFormat,
  storage,
  unknown,
}

/// Maps an arbitrary exception to a category that can be localized by the UI.
UserErrorKind classifyUserError(Object error) {
  if (error is KikoeruApiException) {
    final original = error.originalError;
    if (original != null) {
      final originalKind = classifyUserError(original);
      if (originalKind != UserErrorKind.unknown) return originalKind;
    }
    final message = error.message.toLowerCase();
    if (message.contains('login') ||
        message.contains('auth') ||
        message.contains('unauthorized') ||
        message.contains('token')) {
      return UserErrorKind.auth;
    }
    return UserErrorKind.server;
  }

  if (error is DioException) {
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return UserErrorKind.timeout;
      case DioExceptionType.connectionError:
      case DioExceptionType.badCertificate:
        return UserErrorKind.network;
      case DioExceptionType.cancel:
        return UserErrorKind.cancelled;
      case DioExceptionType.badResponse:
        final status = error.response?.statusCode ?? 0;
        if (status == 401 || status == 403) return UserErrorKind.auth;
        return UserErrorKind.server;
      case DioExceptionType.unknown:
        final inner = error.error;
        if (inner != null && inner is! DioException) {
          return classifyUserError(inner);
        }
        return UserErrorKind.unknown;
    }
  }

  if (error is TimeoutException) return UserErrorKind.timeout;
  if (error is SocketException ||
      error is HttpException ||
      error is HandshakeException) {
    return UserErrorKind.network;
  }
  if (error is FormatException || error is TypeError) {
    return UserErrorKind.dataFormat;
  }
  if (error is FileSystemException) return UserErrorKind.storage;
  if (error is StateError) {
    final message = error.message.toString().toLowerCase();
    if (message.contains('取消') || message.contains('cancel')) {
      return UserErrorKind.cancelled;
    }
  }
  if (error is String) {
    final lower = error.toLowerCase();
    if (lower.contains('timeout')) return UserErrorKind.timeout;
    if (lower.contains('401') ||
        lower.contains('403') ||
        lower.contains('unauthorized')) {
      return UserErrorKind.auth;
    }
    if (lower.contains('socket') || lower.contains('connection')) {
      return UserErrorKind.network;
    }
  }
  return UserErrorKind.unknown;
}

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
