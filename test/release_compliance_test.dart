import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/utils/app_links.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('repository URL is configured for release', () {
    expect(AppLinks.isRepositoryConfigured, isTrue);
    expect(AppLinks.repositoryUrl, isNot(contains('your-account')));
    expect(AppLinks.repositoryUrl, startsWith('https://github.com/'));
  });

  test('bundled native license notices are present and registered', () async {
    const assets = [
      'LICENSE',
      'NOTICE',
      'THIRD_PARTY_NOTICES.md',
      'assets/licenses/zakoflu-NOTICE.txt',
      'assets/licenses/ffmpeg-kit-NOTICE.txt',
      'assets/licenses/libFLAC-COPYING.Xiph.txt',
      'assets/licenses/pdfium-NOTICE.txt',
      'assets/licenses/androidx-datastore-NOTICE.txt',
      'assets/licenses/mimalloc-NOTICE.txt',
      'assets/licenses/mpv-GPL-2.0.txt',
    ];
    for (final asset in assets) {
      expect(await File(asset).exists(), isTrue, reason: asset);
    }

    final mainSource = await File('lib/main.dart').readAsString();
    for (final asset in assets.where((path) => path.startsWith('assets/'))) {
      expect(mainSource, contains(asset), reason: 'not registered: $asset');
    }

    final pdfium = await File(
      'assets/licenses/pdfium-NOTICE.txt',
    ).readAsString();
    for (final component in ['PDFium', 'AndroidPdfViewer', 'FreeType', 'libpng']) {
      expect(pdfium, contains(component));
    }
    final notices = await File('THIRD_PARTY_NOTICES.md').readAsString();
    for (final component in [
      'PDFium',
      'AndroidX DataStore',
      'mimalloc',
      'FFmpeg Kit',
      'libFLAC',
      'mpv',
    ]) {
      expect(notices, contains(component));
    }
  });
}
