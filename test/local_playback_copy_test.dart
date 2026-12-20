import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/audio_player_service.dart';

void main() {
  test('local playback copies are limited to the Linux/MPV workaround', () {
    expect(
      shouldCopyLocalPlaybackFile(
        isLinux: false,
        hasNonAscii: true,
        hasLyricFile: true,
      ),
      isFalse,
    );
    expect(
      shouldCopyLocalPlaybackFile(
        isLinux: true,
        hasNonAscii: true,
        hasLyricFile: false,
      ),
      isTrue,
    );
    expect(
      shouldCopyLocalPlaybackFile(
        isLinux: true,
        hasNonAscii: false,
        hasLyricFile: true,
      ),
      isTrue,
    );
    expect(
      shouldCopyLocalPlaybackFile(
        isLinux: true,
        hasNonAscii: false,
        hasLyricFile: false,
      ),
      isFalse,
    );
  });
}
