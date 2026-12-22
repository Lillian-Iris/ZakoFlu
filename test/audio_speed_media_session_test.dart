import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kikoeru_flutter/src/services/audio_player_service.dart';

class _SpeedPlayer extends Fake implements AudioPlayer {
  final _speedUpdates = StreamController<double>.broadcast();

  double _speed = 1.0;

  @override
  double get speed => _speed;

  @override
  Stream<double> get speedStream => _speedUpdates.stream;

  @override
  bool get playing => false;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  Duration get position => Duration.zero;

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  Stream<PlayerState> get playerStateStream => const Stream.empty();

  @override
  Stream<Duration> get positionStream => const Stream.empty();

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed;
    _speedUpdates.add(speed);
  }

  @override
  Future<void> dispose() => _speedUpdates.close();
}

class _RecordingHandler extends BaseAudioHandler {}

class _Service extends AudioPlayerService {
  _Service(super.player, BaseAudioHandler handler)
    : super.forTesting(audioHandler: handler);

  @override
  Future<void> persistPlaybackPosition() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'setSpeed publishes the new speed to MediaSession immediately',
    () async {
      final player = _SpeedPlayer();
      final handler = _RecordingHandler();
      final service = _Service(player, handler);
      addTearDown(service.dispose);

      await service.setSpeed(1.5);
      expect(handler.playbackState.value.speed, 1.5);

      await service.setSpeed(1.0);
      expect(handler.playbackState.value.speed, 1.0);
    },
  );
}
