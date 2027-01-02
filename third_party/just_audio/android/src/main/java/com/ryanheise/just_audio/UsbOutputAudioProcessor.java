package com.ryanheise.just_audio;

import androidx.media3.common.C;
import androidx.media3.common.audio.BaseAudioProcessor;
import androidx.media3.common.audio.AudioProcessor.StreamMetadata;
import java.nio.ByteBuffer;

/**
 * Starts/stops the USB DAC stream at configuration time and tracks its lifecycle.
 *
 * <p>Actual PCM forwarding happens in {@link UsbClockAudioOutput#write}, after the
 * whole processing chain, so backpressure is handled by Media3's own sink loop.
 */
final class UsbOutputAudioProcessor extends BaseAudioProcessor {
    interface Listener {
        void onUsbActiveChanged(boolean active);
    }

    private Listener listener;
    private boolean active;
    private boolean formatUsable;
    private int sampleRate;
    private int channelCount;
    private int sourceBits;
    private boolean sourceFloat;
    private int lastStartGeneration = Integer.MIN_VALUE;

    UsbOutputAudioProcessor(Listener listener) {
        this.listener = listener;
    }

    void setListener(Listener listener) {
        this.listener = listener;
    }

    /** Whether the USB stream was started for the current configuration. */
    boolean isUsbActive() {
        return active;
    }

    @Override
    protected AudioFormat onConfigure(AudioFormat inputAudioFormat) {
        final int bits;
        final boolean isFloat;
        switch (inputAudioFormat.encoding) {
            case C.ENCODING_PCM_16BIT:
                bits = 16;
                isFloat = false;
                break;
            case C.ENCODING_PCM_24BIT:
                bits = 24;
                isFloat = false;
                break;
            case C.ENCODING_PCM_32BIT:
                bits = 32;
                isFloat = false;
                break;
            case C.ENCODING_PCM_FLOAT:
                bits = 32;
                isFloat = true;
                break;
            default:
                bits = 0;
                isFloat = false;
                break;
        }
        if (bits == 0 || inputAudioFormat.channelCount < 1
                || inputAudioFormat.channelCount > 2 || inputAudioFormat.sampleRate <= 0) {
            deactivateSilently();
            formatUsable = false;
            return AudioFormat.NOT_SET;
        }

        final boolean sameFormat =
                formatUsable
                        && sampleRate == inputAudioFormat.sampleRate
                        && channelCount == inputAudioFormat.channelCount
                        && sourceBits == bits
                        && sourceFloat == isFloat;
        sampleRate = inputAudioFormat.sampleRate;
        channelCount = inputAudioFormat.channelCount;
        sourceBits = bits;
        sourceFloat = isFloat;
        formatUsable = true;

        if (active && sameFormat) {
            return inputAudioFormat;
        }
        if (active) {
            deactivateSilently();
        }
        tryStart(true);
        return inputAudioFormat;
    }

    @Override
    public void queueInput(ByteBuffer inputBuffer) {
        if (!inputBuffer.hasRemaining()) {
            ByteBuffer outputBuffer = replaceOutputBuffer(0);
            outputBuffer.flip();
            return;
        }
        if (active) {
            final AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
            if (backend == null
                    || !backend.isEnabled()
                    || backend.hasFatalError()
                    || !backend.isUsbStreaming()) {
                active = false;
                if (backend != null && backend.isUsbStreaming()) backend.stopStream();
                if (listener != null) listener.onUsbActiveChanged(false);
            }
        }
        ByteBuffer outputBuffer = replaceOutputBuffer(inputBuffer.remaining());
        outputBuffer.put(inputBuffer);
        outputBuffer.flip();
    }

    private void tryStart(boolean force) {
        if (!formatUsable) return;
        final AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
        if (backend == null || !backend.isEnabled()) return;
        final int generation = backend.startGeneration();
        if (!force && generation == lastStartGeneration) return;
        lastStartGeneration = generation;
        if (backend.startStream(sampleRate, channelCount, sourceBits, sourceFloat)) {
            active = true;
            if (listener != null) listener.onUsbActiveChanged(true);
        }
    }

    private void deactivateSilently() {
        if (!active) return;
        active = false;
        final AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
        if (backend != null) backend.stopStream();
    }

    @Override
    protected void onFlush(StreamMetadata streamMetadata) {
        final AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
        if (active && backend != null) backend.flushStream();
    }

    @Override
    protected void onReset() {
        if (!active) return;
        active = false;
        final AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
        if (backend != null) backend.stopStream();
        if (listener != null) listener.onUsbActiveChanged(false);
    }

    /** Called by the routing sink on release, where BaseAudioProcessor gives no hook. */
    void releaseOutput() {
        if (!active) return;
        active = false;
        final AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
        if (backend != null) backend.stopStream();
    }
}
