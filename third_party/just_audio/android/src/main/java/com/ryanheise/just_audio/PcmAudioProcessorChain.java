package com.ryanheise.just_audio;

import androidx.media3.common.PlaybackParameters;
import androidx.media3.common.audio.AudioProcessor;
import androidx.media3.common.audio.AudioProcessorChain;
import androidx.media3.common.audio.SonicAudioProcessor;

/**
 * ZakoFlu PCM processor chain used for both 16-bit integer and 32-bit float audio.
 *
 * Media3's default chain contains SilenceSkippingAudioProcessor, which only accepts 16-bit
 * PCM. ZakoFlu does not use silence skipping, so this chain only contains the channel-swap
 * processor followed by SonicAudioProcessor (which supports 16-bit and float PCM).
 */
final class PcmAudioProcessorChain implements AudioProcessorChain {
    private final AudioProcessor[] audioProcessors;
    private final SonicAudioProcessor sonicAudioProcessor;

    PcmAudioProcessorChain(
            AudioProcessor channelSwapProcessor, SonicAudioProcessor sonicAudioProcessor) {
        this(channelSwapProcessor, sonicAudioProcessor, null);
    }

    PcmAudioProcessorChain(
            AudioProcessor channelSwapProcessor,
            SonicAudioProcessor sonicAudioProcessor,
            AudioProcessor trailingProcessor) {
        this(channelSwapProcessor, sonicAudioProcessor, trailingProcessor, null);
    }

    PcmAudioProcessorChain(
            AudioProcessor channelSwapProcessor,
            SonicAudioProcessor sonicAudioProcessor,
            AudioProcessor trailingProcessor,
            AudioProcessor finalProcessor) {
        java.util.ArrayList<AudioProcessor> processors = new java.util.ArrayList<>();
        processors.add(channelSwapProcessor);
        processors.add(sonicAudioProcessor);
        if (trailingProcessor != null) processors.add(trailingProcessor);
        if (finalProcessor != null) processors.add(finalProcessor);
        this.audioProcessors = processors.toArray(new AudioProcessor[0]);
        this.sonicAudioProcessor = sonicAudioProcessor;
    }

    @Override
    public AudioProcessor[] getAudioProcessors() {
        return audioProcessors;
    }

    @Override
    public PlaybackParameters applyPlaybackParameters(PlaybackParameters playbackParameters) {
        sonicAudioProcessor.setSpeed(playbackParameters.speed);
        sonicAudioProcessor.setPitch(playbackParameters.pitch);
        return playbackParameters;
    }

    @Override
    public boolean applySkipSilenceEnabled(boolean skipSilenceEnabled) {
        // Silence skipping is intentionally unsupported: it only handles 16-bit PCM.
        return false;
    }

    @Override
    public long getMediaDuration(long playoutDuration) {
        return sonicAudioProcessor.getMediaDuration(playoutDuration);
    }

    @Override
    public long getSkippedOutputFrameCount() {
        return 0;
    }
}
