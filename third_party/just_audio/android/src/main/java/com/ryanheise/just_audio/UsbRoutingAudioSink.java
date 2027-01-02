package com.ryanheise.just_audio;

import android.media.AudioDeviceInfo;
import android.util.Log;
import androidx.annotation.OptIn;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.exoplayer.audio.AudioSink;
import androidx.media3.exoplayer.audio.ForwardingAudioSink;
import androidx.media3.exoplayer.audio.ZakoDefaultAudioSink;

/**
 * Coordinates the USB backend with the sink processors and audio output.
 *
 * <p>The system AudioTrack is only used when USB output is not active. While
 * the USB clock output drives playback, volume is applied in the native USB
 * driver and system audio route changes do not affect playback.
 */
@OptIn(markerClass = UnstableApi.class)
final class UsbRoutingAudioSink extends ForwardingAudioSink
        implements UsbOutputAudioProcessor.Listener {
    private static final String TAG = "ZakoUsbSink";

    private final UsbOutputAudioProcessor processor;
    private final UsbAudioOutputProvider outputProvider;
    private float pendingVolume = 1f;
    private boolean playing;

    UsbRoutingAudioSink(
            ZakoDefaultAudioSink delegate,
            UsbOutputAudioProcessor processor,
            UsbAudioOutputProvider outputProvider) {
        super(delegate);
        this.processor = processor;
        this.outputProvider = outputProvider;
        processor.setListener(this);
    }

    private void syncProcessorBackend() {
        AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
        if (backend == null) return;
        if (processor.isUsbActive()) {
            backend.pauseStream(!playing);
        }
    }

    @Override
    public void onUsbActiveChanged(boolean active) {
        Log.i(TAG, active ? "USB output active (USB clock)" : "USB output inactive");
        if (!active && outputProvider.isUsingUsbOutput()) {
            outputProvider.requestSystemOutput();
        }
        syncProcessorBackend();
    }

    @Override
    public void configure(AudioSink.AudioSinkConfig audioSinkConfig)
            throws AudioSink.ConfigurationException {
        super.configure(audioSinkConfig);
        Log.i(
                TAG,
                "configure: "
                        + (outputProvider.isUsingUsbOutput() ? "USB clock" : "system AudioTrack"));
        syncProcessorBackend();
    }

    @Override
    public void play() {
        playing = true;
        super.play();
        syncProcessorBackend();
    }

    @Override
    public void pause() {
        playing = false;
        super.pause();
        syncProcessorBackend();
    }

    @Override
    public void setVolume(float volume) {
        pendingVolume = volume;
        super.setVolume(volume);
    }

    @Override
    public void setPreferredDevice(AudioDeviceInfo device) {
        if (!outputProvider.isUsingUsbOutput()) {
            super.setPreferredDevice(device);
        }
    }

    @Override
    public void reset() {
        playing = false;
        super.reset();
        syncProcessorBackend();
    }

    @Override
    public void release() {
        playing = false;
        super.release();
        processor.releaseOutput();
        syncProcessorBackend();
    }
}
