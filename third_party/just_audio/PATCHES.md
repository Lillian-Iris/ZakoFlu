# Local just_audio patch

Based on `just_audio` 0.9.44.

Android-only additions:

- `ChannelSwapAudioProcessor` swaps the two PCM channels of stereo audio while
  keeping the input/output format unchanged, so the switch can be toggled
  during playback.
- `ChannelSwapRenderersFactory` installs that processor in ExoPlayer's
  `DefaultAudioSink`.
- `AudioPlayer.ensurePlayerInitialized` uses the custom renderers factory and
  disables audio offload so the PCM processor is not bypassed.
- `AudioPlayer.setChannelSwapEnabled(boolean)` is the native entry point used
  by the app's `channel_swap` method channel.

No public Dart API changes were made. Keep this patch small when updating the
fork.
