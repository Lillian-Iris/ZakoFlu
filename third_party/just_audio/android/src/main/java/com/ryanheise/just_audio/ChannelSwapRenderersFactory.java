package com.ryanheise.just_audio;

import android.content.Context;
import androidx.media3.common.audio.AudioProcessor;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.exoplayer.audio.AudioSink;
import androidx.media3.exoplayer.audio.DefaultAudioSink;

/** Installs the channel-swap PCM processor in ExoPlayer's audio sink. */
final class ChannelSwapRenderersFactory extends DefaultRenderersFactory {
    private final AudioProcessor channelSwapProcessor;

    ChannelSwapRenderersFactory(Context context, AudioProcessor channelSwapProcessor) {
        super(context);
        this.channelSwapProcessor = channelSwapProcessor;
    }

    @Override
    protected AudioSink buildAudioSink(
            Context context,
            boolean enableFloatOutput,
            boolean enableAudioTrackPlaybackParams) {
        return new DefaultAudioSink.Builder(context)
                .setAudioProcessors(new AudioProcessor[]{channelSwapProcessor})
                .setEnableFloatOutput(enableFloatOutput)
                .setEnableAudioTrackPlaybackParams(enableAudioTrackPlaybackParams)
                .build();
    }
}
