package com.ryanheise.just_audio;

import android.content.Context;
import androidx.media3.common.audio.AudioProcessor;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.common.audio.SonicAudioProcessor;
import androidx.media3.exoplayer.audio.AudioSink;
import androidx.media3.exoplayer.audio.ZakoDefaultAudioSink;

/**
 * Installs the unified PCM processor chain (channel swap + Sonic) and the USB DAC
 * output bridge in ExoPlayer's audio sink.
 */
final class ChannelSwapRenderersFactory extends DefaultRenderersFactory {
    private final AudioProcessor channelSwapProcessor;

    ChannelSwapRenderersFactory(Context context, AudioProcessor channelSwapProcessor) {
        super(context);
        this.channelSwapProcessor = channelSwapProcessor;
        // Keep high-resolution PCM (24/32-bit, float) in float form instead of
        // down-converting it to 16-bit for AudioTrack. 16-bit sources are
        // unaffected, and Media3 falls back automatically when unsupported.
        setEnableAudioFloatOutput(true);
    }

    @Override
    protected AudioSink buildAudioSink(
            Context context,
            boolean enableFloatOutput,
            boolean enableAudioTrackPlaybackParams) {
        UsbOutputAudioProcessor usbProcessor = new UsbOutputAudioProcessor(null);
        PcmAudioProcessorChain processorChain =
                new PcmAudioProcessorChain(
                        channelSwapProcessor,
                        new SonicAudioProcessor(),
                        usbProcessor,
                        new SafeOutputRateAudioProcessor());
        UsbAudioOutputProvider outputProvider = new UsbAudioOutputProvider(context);
        AudioSink sink =
                new ZakoDefaultAudioSink.Builder(context)
                .setAudioProcessorChain(processorChain)
                .setAudioOutputProvider(outputProvider)
                .setEnableFloatOutput(enableFloatOutput)
                .setEnableAudioOutputPlaybackParameters(enableAudioTrackPlaybackParams)
                .build();
        return new UsbRoutingAudioSink((ZakoDefaultAudioSink) sink, usbProcessor, outputProvider);
    }
}
