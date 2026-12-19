package com.ryanheise.just_audio;

import android.content.Context;

import androidx.annotation.OptIn;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.exoplayer.audio.AudioSink;

/**
 * ZakoFlu fork hook: lets the host app wrap ExoPlayer's AudioSink
 * (e.g. to route PCM to a USB DAC via libusb) without touching just_audio's
 * Dart API. When no wrapper is installed, behaviour is unchanged.
 */
@OptIn(markerClass = UnstableApi.class)
public final class AudioSinkHook {
    public interface Wrapper {
        AudioSink wrap(Context context, AudioSink defaultSink);
    }

    private static volatile Wrapper wrapper;

    private AudioSinkHook() {}

    public static void setWrapper(Wrapper w) {
        wrapper = w;
    }

    static AudioSink wrap(Context context, AudioSink defaultSink) {
        Wrapper w = wrapper;
        if (w == null) return defaultSink;
        try {
            AudioSink wrapped = w.wrap(context, defaultSink);
            return wrapped != null ? wrapped : defaultSink;
        } catch (Throwable t) {
            return defaultSink;
        }
    }

    public static DefaultRenderersFactory renderersFactory(Context context) {
        return new DefaultRenderersFactory(context) {
            @Override
            protected AudioSink buildAudioSink(
                    Context context,
                    boolean enableFloatOutput,
                    boolean enableAudioTrackPlaybackParams) {
                AudioSink defaultSink = super.buildAudioSink(
                        context, enableFloatOutput, enableAudioTrackPlaybackParams);
                return wrap(context, defaultSink);
            }
        };
    }
}
