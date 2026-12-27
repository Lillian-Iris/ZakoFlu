import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/services/kikoeru_api_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');

  @override
  Future<String?> getApplicationDocumentsPath() async => p.join(root, 'docs');

  @override
  Future<String?> getApplicationSupportPath() async => p.join(root, 'support');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late PathProviderPlatform originalProvider;
  HttpOverrides? originalHttpOverrides;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('zakoflu_api_test_');
    originalProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProvider(root.path);
    originalHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    Hive.init(p.join(root.path, 'hive'));
    await StorageService.init();
    addTearDown(() async {
      await Hive.close();
      PathProviderPlatform.instance = originalProvider;
      HttpOverrides.global = originalHttpOverrides;
      await root.delete(recursive: true);
    });
  });

  test('init normalizes hosts and exposes session state', () {
    final service = KikoeruApiService();
    addTearDown(service.dispose);

    service.init('token', 'localhost:8080');
    expect(service.currentHost, 'http://localhost:8080');
    expect(service.currentToken, 'token');
    expect(service.isOfficialServer, isFalse);

    service.init('', 'example.com');
    expect(service.currentHost, 'https://example.com');

    service.init('', 'api.asmr-200.com');
    expect(service.currentHost, 'https://api.asmr-200.com');
    expect(service.isOfficialServer, isTrue);

    service.clearSession();
    expect(service.currentHost, isNull);
    expect(service.currentToken, isNull);
  });

  test('builds media URLs from the initialized host', () {
    final service = KikoeruApiService();
    addTearDown(service.dispose);
    service.init('', 'http://127.0.0.1:1234');

    expect(
      service.getDownloadUrl('hash', 'track.wav'),
      'http://127.0.0.1:1234/api/media/download/hash/track.wav',
    );
    expect(
      service.getStreamUrl('hash', 'track.wav'),
      'http://127.0.0.1:1234/api/media/stream/hash/track.wav',
    );
    expect(service.getCoverUrl(42), 'http://127.0.0.1:1234/api/cover/42');
  });

  test('login posts credentials and stores the returned token', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    String? requestBody;
    server.listen((request) async {
      requestBody = await utf8.decoder.bind(request).join();
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'token': 'session-token',
            'user': {'name': 'u'},
          }),
        );
      await request.response.close();
    });

    final service = KikoeruApiService();
    addTearDown(service.dispose);
    final result = await service.login(
      'user',
      'password',
      'http://127.0.0.1:${server.port}',
    );

    expect(result['token'], 'session-token');
    expect(service.currentToken, 'session-token');
    expect(service.currentHost, 'http://127.0.0.1:${server.port}');
    final decoded = jsonDecode(requestBody!) as Map<String, dynamic>;
    expect(decoded, {'name': 'user', 'password': 'password'});
  });

  test('getWork caches the response and sends the bearer token', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    String? authorization;
    server.listen((request) async {
      requests++;
      authorization = request.headers.value(HttpHeaders.authorizationHeader);
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'id': 77, 'title': 'cached work'}));
      await request.response.close();
    });

    final service = KikoeruApiService();
    addTearDown(service.dispose);
    service.init('token', 'http://127.0.0.1:${server.port}');

    final first = await service.getWork(77);
    final second = await service.getWork(77);
    final refreshed = await service.getWork(77, forceRefresh: true);

    expect(first, {'id': 77, 'title': 'cached work'});
    expect(second, first);
    expect(refreshed, first);
    expect(authorization, 'Bearer token');
    expect(requests, 2);
  });

  test('getWorks combines custom-server pages', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requestedPages = <String?>[];
    server.listen((request) async {
      final page = request.uri.queryParameters['page'];
      requestedPages.add(page);
      final works = page == '1'
          ? [
              {'id': 1},
              {'id': 2},
            ]
          : [
              {'id': 3},
              {'id': 4},
            ];
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'works': works,
            'pagination': {'totalCount': 5},
          }),
        );
      await request.response.close();
    });

    final service = KikoeruApiService();
    addTearDown(service.dispose);
    service.init('', 'http://127.0.0.1:${server.port}');

    final result = await service.getWorks(page: 1, pageSize: 14);
    final works = result['works'] as List<dynamic>;

    expect(requestedPages, ['1', '2']);
    expect(works.map((item) => (item as Map)['id']), [1, 2, 3, 4]);
    expect((result['pagination'] as Map)['totalCount'], 5);
  });

  test('wraps server failures in KikoeruApiException', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response
        ..statusCode = 500
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'error': 'boom'}));
      await request.response.close();
    });

    final service = KikoeruApiService();
    addTearDown(service.dispose);
    service.init('', 'http://127.0.0.1:${server.port}');

    try {
      await service.getWork(99);
      fail('expected a KikoeruApiException');
    } on KikoeruApiException catch (error) {
      expect(error.message, 'Failed to get work');
      expect(error.originalError, isA<DioException>());
    }
  });

  test('testHostConnection accepts healthy endpoints', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response
        ..statusCode = 200
        ..write('ok');
      await request.response.close();
    });

    final service = KikoeruApiService();
    addTearDown(service.dispose);
    expect(
      await service.testHostConnection('http://127.0.0.1:${server.port}'),
      isTrue,
    );
  });
}
