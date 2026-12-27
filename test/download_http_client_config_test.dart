import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/resumable_downloader.dart';

void main() {
  test('download client caps per-host connections and idle sockets', () {
    final dio = ResumableDownloader.createDio(maxConnectionsPerHost: 3);
    final adapter = dio.httpClientAdapter as IOHttpClientAdapter;
    final client = adapter.createHttpClient!();

    expect(client.maxConnectionsPerHost, 3);
    expect(client.idleTimeout, const Duration(seconds: 2));

    client.close(force: true);
  });
}
