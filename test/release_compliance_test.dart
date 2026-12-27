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
      'assets/licenses/ffmpeg-kit-audio-NOTICE.txt',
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
    for (final component in [
      'PDFium',
      'AndroidPdfViewer',
      'FreeType',
      'libpng',
    ]) {
      expect(pdfium, contains(component));
    }
    final audioNotice = await File(
      'assets/licenses/ffmpeg-kit-audio-NOTICE.txt',
    ).readAsString();
    for (final component in [
      'FFmpegKit 9.1.1',
      'Opus 1.6.1',
      'libogg 1.3.6',
      'libvorbis 1.3.7',
      'LAME 3.100',
      'libilbc 3.0.4',
      'GNU libiconv 1.19.1',
      'OpenCORE-AMR 0.1.6',
      'shine 3.1.1',
      'SoX Resampler (libsoxr) 0.1.3',
      'Speex 1.2.1',
      'TwoLAME 0.4.0',
      'VisualOn AMR-WB encoder 0.1.3',
      'cpu_features 0.11.0',
      'LLVM libc++',
    ]) {
      expect(audioNotice, contains(component));
    }
    final notices = await File('THIRD_PARTY_NOTICES.md').readAsString();
    for (final component in [
      'PDFium',
      'AndroidX DataStore',
      'mimalloc',
      'FFmpeg Kit',
      'FFmpeg Kit Audio',
      'libFLAC',
      'mpv',
    ]) {
      expect(notices, contains(component));
    }
  });
}
