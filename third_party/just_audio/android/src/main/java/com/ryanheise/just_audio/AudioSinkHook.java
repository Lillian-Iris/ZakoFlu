package com.ryanheise.just_audio;

import java.nio.ByteBuffer;

/**
 * ZakoFlu fork hook: the host app supplies a USB DAC output backend. The plugin's
 * audio processor and routing sink use it to send processed PCM to the USB
 * device while keeping the system AudioTrack as a muted playback clock.
 */
public final class AudioSinkHook {
    /** Implemented by the host app (UsbDacManager). */
    public interface Backend {
        boolean isEnabled();

        /** Changes whenever the backend can potentially start a new stream (enable toggled, device opened/closed). */
        int startGeneration();
        /** True while a native USB stream is running and accepting PCM. */
        boolean isUsbStreaming();
        /** True while a USB DAC is open and ready for streams. */
        boolean isDeviceOpen();
        boolean startStream(int sampleRate, int channels, int sourceBits, boolean sourceFloat);
        void pauseStream(boolean paused);
        void stopStream();
        void flushStream();
        int write(ByteBuffer data, int length);
        boolean hasFatalError();
        void reportStreamFailure(String reason);
    }

    private static volatile Backend backend;

    private AudioSinkHook() {}

    public static void setBackend(Backend newBackend) {
        backend = newBackend;
    }

    public static Backend getBackend() {
        return backend;
    }
}
