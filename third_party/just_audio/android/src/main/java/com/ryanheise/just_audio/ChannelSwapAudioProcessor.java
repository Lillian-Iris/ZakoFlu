package com.ryanheise.just_audio;

import androidx.media3.common.C;
import androidx.media3.common.audio.AudioProcessor;
import androidx.media3.common.audio.BaseAudioProcessor;
import java.nio.ByteBuffer;

/**
 * Swaps the left and right samples of stereo PCM without changing the format.
 *
 * <p>The processor stays active for stereo PCM even when swapping is disabled,
 * so the setting can be toggled while playback is running. Non-stereo or
 * unsupported formats are passed through untouched.
 */
final class ChannelSwapAudioProcessor extends BaseAudioProcessor {
    private static volatile boolean enabled;

    static void setEnabled(boolean value) {
        enabled = value;
    }

    static boolean isEnabled() {
        return enabled;
    }

    @Override
    protected AudioFormat onConfigure(AudioFormat inputAudioFormat)
            throws UnhandledAudioFormatException {
        if (inputAudioFormat.channelCount != 2) {
            return AudioFormat.NOT_SET;
        }
        switch (inputAudioFormat.encoding) {
            case C.ENCODING_PCM_8BIT:
            case C.ENCODING_PCM_16BIT:
            case C.ENCODING_PCM_16BIT_BIG_ENDIAN:
            case C.ENCODING_PCM_24BIT:
            case C.ENCODING_PCM_24BIT_BIG_ENDIAN:
            case C.ENCODING_PCM_32BIT:
            case C.ENCODING_PCM_32BIT_BIG_ENDIAN:
            case C.ENCODING_PCM_FLOAT:
                return inputAudioFormat;
            default:
                return AudioFormat.NOT_SET;
        }
    }

    @Override
    public void queueInput(ByteBuffer inputBuffer) {
        if (!inputBuffer.hasRemaining()) {
            // BaseAudioProcessor may return the shared EMPTY_BUFFER here; a
            // ByteBuffer.put(ByteBuffer) from a buffer into itself throws.
            ByteBuffer outputBuffer = replaceOutputBuffer(0);
            outputBuffer.flip();
            return;
        }
        ByteBuffer outputBuffer = replaceOutputBuffer(inputBuffer.remaining());
        if (!enabled) {
            outputBuffer.put(inputBuffer);
            outputBuffer.flip();
            return;
        }

        final int frameBytes = inputAudioFormat.bytesPerFrame;
        final int sampleBytes = frameBytes / 2;
        final byte[] left = new byte[sampleBytes];
        final byte[] right = new byte[sampleBytes];
        while (inputBuffer.remaining() >= frameBytes) {
            inputBuffer.get(left);
            inputBuffer.get(right);
            outputBuffer.put(right);
            outputBuffer.put(left);
        }
        if (inputBuffer.hasRemaining()) {
            outputBuffer.put(inputBuffer);
        }
        outputBuffer.flip();
    }
}
