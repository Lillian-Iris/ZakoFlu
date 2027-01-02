package com.ryanheise.just_audio;

import android.media.AudioTrack;
import androidx.media3.common.C;
import androidx.media3.common.audio.AudioProcessor;
import androidx.media3.common.audio.SonicAudioProcessor;
import java.nio.ByteBuffer;

/**
 * Keeps the system AudioTrack on a sample rate the device actually supports.
 *
 * <p>Placed at the end of the chain, after {@link UsbOutputAudioProcessor}, so the
 * USB DAC still receives the source PCM at its native sample rate. When the
 * source rate is not accepted by AudioTrack (high-rate PCM such as 352.8 kHz /
 * 384 kHz / 768 kHz on phones whose AudioTrack tops out at 192 kHz), this
 * processor resamples the system-side track with Media3's Sonic so the muted
 * AudioTrack used for timing (or the fallback output) can be initialized.
 */
final class SafeOutputRateAudioProcessor implements AudioProcessor {
    private static final int[] FALLBACK_RATES = {
        192000, 176400, 96000, 88200, 48000, 44100
    };

    private final SonicAudioProcessor resampler = new SonicAudioProcessor();
    private boolean resampling;

    @Override
    public AudioFormat configure(AudioFormat inputAudioFormat)
            throws UnhandledAudioFormatException {
        resampling = false;
        if (inputAudioFormat.encoding != C.ENCODING_PCM_16BIT
                && inputAudioFormat.encoding != C.ENCODING_PCM_FLOAT) {
            return AudioFormat.NOT_SET;
        }
        if (isAudioTrackRateSupported(inputAudioFormat)) {
            return AudioFormat.NOT_SET;
        }
        if (inputAudioFormat.channelCount < 1 || inputAudioFormat.channelCount > 2) {
            return AudioFormat.NOT_SET;
        }
        // While the USB clock output is driving playback the source rate goes
        // straight to the DAC; there is no system AudioTrack to initialize.
        final AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
        if (backend != null && backend.isUsbStreaming()) {
            return AudioFormat.NOT_SET;
        }
        for (int rate : FALLBACK_RATES) {
            AudioFormat candidate =
                    new AudioFormat(
                            rate, inputAudioFormat.channelCount, inputAudioFormat.encoding);
            if (isAudioTrackRateSupported(candidate)) {
                resampler.setOutputSampleRateHz(rate);
                AudioFormat output = resampler.configure(inputAudioFormat);
                resampling = true;
                return output;
            }
        }
        return AudioFormat.NOT_SET;
    }

    private static boolean isAudioTrackRateSupported(AudioFormat format) {
        int channelConfig;
        if (format.channelCount == 1) {
            channelConfig = android.media.AudioFormat.CHANNEL_OUT_MONO;
        } else if (format.channelCount == 2) {
            channelConfig = android.media.AudioFormat.CHANNEL_OUT_STEREO;
        } else {
            return false;
        }
        int encoding =
                format.encoding == C.ENCODING_PCM_FLOAT
                        ? android.media.AudioFormat.ENCODING_PCM_FLOAT
                        : android.media.AudioFormat.ENCODING_PCM_16BIT;
        int minBufferSize =
                AudioTrack.getMinBufferSize(format.sampleRate, channelConfig, encoding);
        return minBufferSize > 0;
    }

    @Override
    public boolean isActive() {
        return resampling;
    }

    @Override
    public void queueInput(ByteBuffer inputBuffer) {
        if (resampling) {
            resampler.queueInput(inputBuffer);
        }
    }

    @Override
    public void queueEndOfStream() {
        if (resampling) {
            resampler.queueEndOfStream();
        }
    }

    @Override
    public ByteBuffer getOutput() {
        return resampling ? resampler.getOutput() : EMPTY_BUFFER;
    }

    @Override
    public boolean isEnded() {
        return resampling && resampler.isEnded();
    }

    @Override
    public void flush() {
        if (resampling) {
            resampler.flush();
        }
    }

    @Override
    public void flush(StreamMetadata streamMetadata) {
        if (resampling) {
            resampler.flush(streamMetadata);
        }
    }

    @Override
    public void reset() {
        if (resampling) {
            resampler.reset();
        }
        resampling = false;
    }

    @Override
    public long getDurationAfterProcessorApplied(long durationUs) {
        return resampling
                ? resampler.getDurationAfterProcessorApplied(durationUs)
                : durationUs;
    }
}
