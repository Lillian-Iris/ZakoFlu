import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/l10n/app_localizations_en.dart';
import 'package:kikoeru_flutter/l10n/app_localizations_zh.dart';
import 'package:kikoeru_flutter/src/models/api_exception.dart';
import 'package:kikoeru_flutter/src/utils/error_presentation.dart';

void main() {
  RequestOptions request() => RequestOptions(path: '/api/work/1');

  group('classifyUserError', () {
    test('maps Dio timeouts and connection errors', () {
      expect(
        classifyUserError(
          DioException(
            requestOptions: request(),
            type: DioExceptionType.receiveTimeout,
          ),
        ),
        UserErrorKind.timeout,
      );
      expect(
        classifyUserError(
          DioException(
            requestOptions: request(),
            type: DioExceptionType.connectionError,
          ),
        ),
        UserErrorKind.network,
      );
      expect(
        classifyUserError(
          DioException(
            requestOptions: request(),
            type: DioExceptionType.badResponse,
            response: Response(requestOptions: request(), statusCode: 401),
          ),
        ),
        UserErrorKind.auth,
      );
    });

    test('maps common system exceptions', () {
      expect(classifyUserError(TimeoutException('t')), UserErrorKind.timeout);
      expect(
        classifyUserError(const SocketException('offline')),
        UserErrorKind.network,
      );
      expect(
        classifyUserError(const FormatException('bad json')),
        UserErrorKind.dataFormat,
      );
      expect(
        classifyUserError(const FileSystemException('cannot write')),
        UserErrorKind.storage,
      );
      expect(classifyUserError(StateError('登录已取消')), UserErrorKind.cancelled);
      expect(classifyUserError('page failed'), UserErrorKind.unknown);
    });

    test('unwraps KikoeruApiException through its original error', () {
      final error = KikoeruApiException(
        'Failed to get works',
        DioException(
          requestOptions: request(),
          type: DioExceptionType.connectionError,
        ),
      );
      expect(classifyUserError(error), UserErrorKind.network);
    });

    test('recognizes HTTP status details in string causes', () {
      expect(
        classifyUserError(
          const KikoeruApiException('Login failed', 'HTTP 401'),
        ),
        UserErrorKind.auth,
      );
    });
  });

  group('userFacingError', () {
    test('returns localized messages rather than raw exception text', () {
      final en = SEn();
      final zh = SZh();

      expect(
        userFacingError(en, const SocketException('connection refused')),
        en.networkConnectionFailed,
      );
      expect(
        userFacingError(zh, const FileSystemException('disk full')),
        zh.errorStorage,
      );
      expect(userFacingErrorKind(zh, UserErrorKind.auth), zh.errorAuthRequired);
      expect(userFacingErrorKind(en, UserErrorKind.unknown), en.unknownError);
    });
  });
}
