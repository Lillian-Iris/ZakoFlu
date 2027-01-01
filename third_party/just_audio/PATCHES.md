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

## Unified PCM processor chain (Media3 1.11.2)

The Android build uses Media3 1.11.2 (aligned with the app's pinned artifacts).
Media3's stock `DefaultAudioSink` skips the `AudioProcessorChain` when float
output is enabled, so channel swap and Sonic speed handling did not apply to
24/32-bit/float sources.

- `androidx.media3.exoplayer.audio.ZakoDefaultAudioSink` is a local copy of
  Media3 1.11.2's `DefaultAudioSink` (Apache-2.0 header retained). Two changes:
  the processor chain runs after both the ToInt16 and ToFloat conversion, and
  software playback parameters are allowed for float PCM because Media3 1.11.2's
  `SonicAudioProcessor` supports float.
- `PcmAudioProcessorChain` replaces the default chain. It contains the
  channel-swap processor and `SonicAudioProcessor`; the default chain's
  `SilenceSkippingAudioProcessor` only accepts 16-bit PCM and ZakoFlu does not
  use silence skipping.

When updating the fork, rebase these changes against the new Media3
`DefaultAudioSink` source.

No public Dart API changes were made. Keep this patch small when updating the
fork.
