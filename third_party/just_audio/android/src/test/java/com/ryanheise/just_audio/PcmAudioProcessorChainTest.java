package com.ryanheise.just_audio;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;

import androidx.media3.common.C;
import androidx.media3.common.PlaybackParameters;
import androidx.media3.common.audio.AudioProcessingPipeline;
import androidx.media3.common.audio.AudioProcessor;
import androidx.media3.common.audio.SonicAudioProcessor;
import com.google.common.collect.ImmutableList;
import org.junit.Test;

public class PcmAudioProcessorChainTest {
    private static PcmAudioProcessorChain newChain() {
        return new PcmAudioProcessorChain(
                new ChannelSwapAudioProcessor(), new SonicAudioProcessor());
    }

    @Test
    public void configuresFloatPcmThroughChannelSwapAndSonic() throws Exception {
        PcmAudioProcessorChain chain = newChain();
        AudioProcessingPipeline pipeline =
                new AudioProcessingPipeline(ImmutableList.copyOf(chain.getAudioProcessors()));
        AudioProcessor.AudioFormat output =
                pipeline.configure(
                        new AudioProcessor.AudioFormat(44100, 2, C.ENCODING_PCM_FLOAT));
        assertEquals(C.ENCODING_PCM_FLOAT, output.encoding);
        assertEquals(44100, output.sampleRate);
        assertEquals(2, output.channelCount);
        pipeline.flush();
        pipeline.reset();
    }

    @Test
    public void configuresSixteenBitPcmThroughChannelSwapAndSonic() throws Exception {
        PcmAudioProcessorChain chain = newChain();
        AudioProcessingPipeline pipeline =
                new AudioProcessingPipeline(ImmutableList.copyOf(chain.getAudioProcessors()));
        AudioProcessor.AudioFormat output =
                pipeline.configure(
                        new AudioProcessor.AudioFormat(48000, 2, C.ENCODING_PCM_16BIT));
        assertEquals(C.ENCODING_PCM_16BIT, output.encoding);
        assertEquals(48000, output.sampleRate);
        assertEquals(2, output.channelCount);
        pipeline.flush();
        pipeline.reset();
    }

    @Test
    public void appliesPlaybackParametersAndScalesMediaDuration() {
        PcmAudioProcessorChain chain = newChain();
        PlaybackParameters applied =
                chain.applyPlaybackParameters(new PlaybackParameters(2.0f));
        assertEquals(2.0f, applied.speed, 0.0f);
        assertEquals(2_000_000L, chain.getMediaDuration(1_000_000L));
        assertFalse(chain.applySkipSilenceEnabled(true));
        assertEquals(0L, chain.getSkippedOutputFrameCount());
    }
}
