package com.ryanheise.just_audio;

import android.os.SystemClock;
import android.util.Log;
import androidx.media3.common.C;
import androidx.media3.common.audio.BaseAudioProcessor;
import androidx.media3.common.audio.AudioProcessor.StreamMetadata;
import java.nio.ByteBuffer;

/**
 * Pass-through processor that mirrors the final PCM stream (after channel swap
 * and Sonic speed control) to the USB DAC backend when one is active.
 *
 * <p>When USB output is unavailable or fails, the processor simply passes the
 * data through, so ExoPlayer keeps playing on the system AudioTrack.
 */
final class UsbOutputAudioProcessor extends BaseAudioProcessor {
    interface Listener {
        void onUsbActiveChanged(boolean active);
    }

    private static final String TAG = "ZakoUsbProcessor";
    private static final long WRITE_TIMEOUT_MS = 500;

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

    /** Whether PCM is currently being mirrored to the USB backend. */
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
            // Keep the running stream across gapless track changes / reconfigures.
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
            // BaseAudioProcessor may hand back the shared EMPTY_BUFFER; putting
            // a buffer into itself is illegal, so short-circuit the empty case.
            ByteBuffer outputBuffer = replaceOutputBuffer(0);
            outputBuffer.flip();
            return;
        }
        if (active) {
            final AudioSinkHook.Backend current = AudioSinkHook.getBackend();
            if (current == null || !current.isEnabled()) {
                // User turned USB output off (or the hook was removed).
                active = false;
                if (current != null) current.stopStream();
                if (listener != null) listener.onUsbActiveChanged(false);
            }
        }
        if (!active) {
            tryStart(false);
        }
        if (active) {
            final AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
            if (backend == null || !writeAll(backend, inputBuffer.duplicate())) {
                fail(backend);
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

    private boolean writeAll(AudioSinkHook.Backend backend, ByteBuffer view) {
        final long deadline = SystemClock.elapsedRealtime() + WRITE_TIMEOUT_MS;
        while (view.hasRemaining()) {
            if (backend.hasFatalError()) return false;
            final ByteBuffer slice = view.slice(); // direct, position 0
            final int wanted = slice.remaining();
            final int written = backend.write(slice, wanted);
            if (written < 0) return false;
            if (written == 0) {
                if (SystemClock.elapsedRealtime() > deadline) return false;
                try {
                    Thread.sleep(2);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    return false;
                }
                continue;
            }
            view.position(view.position() + Math.min(written, wanted));
        }
        return true;
    }

    private void fail(AudioSinkHook.Backend backend) {
        Log.w(TAG, "USB write stalled or failed — falling back to system output");
        active = false;
        if (backend != null) {
            backend.stopStream();
            backend.reportStreamFailure("USB 输出失败，已自动回退系统输出");
        }
        if (listener != null) listener.onUsbActiveChanged(false);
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
