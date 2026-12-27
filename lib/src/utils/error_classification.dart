import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import '../models/api_exception.dart';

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
