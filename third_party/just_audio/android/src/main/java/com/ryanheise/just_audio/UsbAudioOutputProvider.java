package com.ryanheise.just_audio;

import android.content.Context;
import android.media.AudioFormat;
import android.util.Log;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MimeTypes;
import androidx.media3.exoplayer.audio.AudioOutput;
import androidx.media3.exoplayer.audio.AudioOutputProvider;
import androidx.media3.exoplayer.audio.AudioTrackAudioOutputProvider;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;

/**
 * Chooses between the USB DAC clock output and the normal AudioTrack output.
 *
 * <p>When a USB stream is active for a compatible PCM format, the sink gets a
 * {@link UsbClockAudioOutput} so ExoPlayer timing no longer depends on the muted
 * system AudioTrack and is unaffected by screen-off audio route changes. If the
 * USB stream is unavailable or fails, the provider returns a regular
 * AudioTrack output instead.
 */
final class UsbAudioOutputProvider implements AudioOutputProvider {
    private static final String TAG = "ZakoUsbProvider";
    private final AudioTrackAudioOutputProvider fallback;
    private final List<Listener> listeners = new CopyOnWriteArrayList<>();
    private volatile UsbClockAudioOutput currentOutput;
    private boolean fallbackListenerAttached;
    /** Format config of the most recent output config that selected the USB clock path. */
    private volatile FormatConfig usbFormatConfig;

    UsbAudioOutputProvider(Context context) {
        this.fallback = new AudioTrackAudioOutputProvider.Builder(context).build();
    }

    private void ensureFallbackListener() {
        if (fallbackListenerAttached) return;
        fallbackListenerAttached = true;
        fallback.addListener(
                new Listener() {
                    @Override
                    public void onFormatSupportChanged() {
                        for (Listener listener : listeners) {
                            listener.onFormatSupportChanged();
                        }
                    }
                });
    }

    private boolean isUsbUsable(FormatConfig formatConfig) {
        AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
        if (backend == null || !backend.isEnabled() || !backend.isDeviceOpen()) return false;
        if (!backend.isUsbStreaming()) return false;
        if (formatConfig.enableOffload || formatConfig.enableTunneling) return false;
        Format format = formatConfig.format;
        if (!MimeTypes.AUDIO_RAW.equals(format.sampleMimeType)) return false;
        int encoding = format.pcmEncoding;
        if (encoding != C.ENCODING_PCM_16BIT && encoding != C.ENCODING_PCM_FLOAT) {
            return false;
        }
        return format.channelCount == 1 || format.channelCount == 2;
    }

    @Override
    public FormatSupport getFormatSupport(FormatConfig formatConfig) {
        return fallback.getFormatSupport(formatConfig);
    }

    @Override
    public OutputConfig getOutputConfig(FormatConfig formatConfig)
            throws ConfigurationException {
        // Register on the playback thread (not the constructor), otherwise the
        // fallback provider binds itself to the main thread and rejects the
        // later playback-thread calls.
        ensureFallbackListener();
        if (isUsbUsable(formatConfig)) {
            Format format = formatConfig.format;
            int channelMask =
                    format.channelCount == 1
                            ? AudioFormat.CHANNEL_OUT_MONO
                            : AudioFormat.CHANNEL_OUT_STEREO;
            int bytesPerSample = format.pcmEncoding == C.ENCODING_PCM_FLOAT ? 4 : 2;
            int frameSize = bytesPerSample * format.channelCount;
            int bufferSize = Math.max(format.sampleRate / 4, 4096) * frameSize;
            OutputConfig outputConfig =
                    new OutputConfig.Builder()
                            .setEncoding(format.pcmEncoding)
                            .setSampleRate(format.sampleRate)
                            .setChannelMask(channelMask)
                            .setIsTunneling(false)
                            .setIsOffload(false)
                            .setBufferSize(bufferSize)
                            .setAudioAttributes(formatConfig.audioAttributes)
                            .setAudioSessionId(formatConfig.audioSessionId)
                            .setVirtualDeviceId(formatConfig.virtualDeviceId)
                            .setUsePlaybackParameters(formatConfig.enablePlaybackParameters)
                            .setUseOffloadGapless(false)
                            .build();
            // Make sure the system path can be used if the USB stream fails midway.
            fallback.getOutputConfig(formatConfig);
            // Keep this association across flush(): Media3 releases and rebuilds
            // the AudioOutput on every flush while keeping the same output config.
            usbFormatConfig = formatConfig;
            return outputConfig;
        }
        usbFormatConfig = null;
        return fallback.getOutputConfig(formatConfig);
    }

    @Override
    public AudioOutput getAudioOutput(OutputConfig outputConfig)
            throws InitializationException {
        FormatConfig formatConfig = usbFormatConfig;
        if (formatConfig != null && isUsbUsable(formatConfig)) {
            UsbClockAudioOutput output =
                    new UsbClockAudioOutput(outputConfig, fallback, formatConfig);
            currentOutput = output;
            Log.i(TAG, "USB clock output created rate=" + outputConfig.sampleRate);
            return output;
        }
        Log.i(TAG, "fallback AudioTrack output created rate=" + outputConfig.sampleRate);
        return fallback.getAudioOutput(outputConfig);
    }

    boolean isUsingUsbOutput() {
        UsbClockAudioOutput output = currentOutput;
        return output != null && output.isUsingUsbClock();
    }

    /** Asks the currently active USB clock output to continue on the system AudioTrack. */
    void requestSystemOutput() {
        UsbClockAudioOutput output = currentOutput;
        if (output != null) output.requestSystemOutput();
    }

    @Override
    public void addListener(Listener listener) {
        listeners.add(listener);
    }

    @Override
    public void removeListener(Listener listener) {
        listeners.remove(listener);
    }

    @Override
    public void setClock(androidx.media3.common.util.Clock clock) {
        fallback.setClock(clock);
    }

    @Override
    public boolean hasPendingReleases() {
        return fallback.hasPendingReleases();
    }

    @Override
    public void release() {
        usbFormatConfig = null;
        fallback.release();
    }
}
