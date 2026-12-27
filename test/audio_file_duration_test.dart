import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/work.dart';

void main() {
  group('AudioFile duration', () {
    test('keeps the numeric value from JSON without truncating', () {
      final file = AudioFile.fromJson(const {
        'title': 'track.flac',
        'type': 'audio',
        'duration': 123.5,
      });

      expect(file.duration, 123.5);
      expect(file.toJson()['duration'], 123.5);
    });

    test('accepts a missing duration and rejects a non-numeric value', () {
      final missing = AudioFile.fromJson(const {'title': 'track.flac'});

      expect(missing.duration, isNull);
      expect(
        () => AudioFile.fromJson(const {
          'title': 'track.flac',
          'duration': 'unknown',
        }),
        throwsA(isA<TypeError>()),
      );
    });
  });
}
