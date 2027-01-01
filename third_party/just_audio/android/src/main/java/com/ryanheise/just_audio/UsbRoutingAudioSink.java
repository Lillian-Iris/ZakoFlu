package com.ryanheise.just_audio;

import android.content.Context;
import android.media.AudioDeviceInfo;
import android.media.AudioManager;
import android.util.Log;
import androidx.annotation.OptIn;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.exoplayer.audio.AudioSink;
import androidx.media3.exoplayer.audio.ForwardingAudioSink;

/**
 * Routes the final processed PCM to the USB backend via {@link UsbOutputAudioProcessor}
 * while keeping the delegate sink's AudioTrack running silently (routed to the
 * built-in speaker at volume 0) so ExoPlayer's clock, position and state machine
 * stay unchanged. When USB is unavailable or fails, the delegate becomes audible
 * again so playback continues on the system output.
 */
@OptIn(markerClass = UnstableApi.class)
final class UsbRoutingAudioSink extends ForwardingAudioSink
        implements UsbOutputAudioProcessor.Listener {
    private static final String TAG = "ZakoUsbSink";

    private final Context appContext;
    private final UsbOutputAudioProcessor processor;
    private float pendingVolume = 1f;
    private boolean playing;
    private boolean usbActive;
    private AudioDeviceInfo preferredDevice;
    private AudioDeviceInfo speakerDevice;
    private boolean speakerResolved;

    UsbRoutingAudioSink(Context context, AudioSink delegate, UsbOutputAudioProcessor processor) {
        super(delegate);
        this.appContext = context.getApplicationContext();
        this.processor = processor;
        processor.setListener(this);
    }

    private AudioDeviceInfo resolveSpeaker() {
        if (speakerResolved) return speakerDevice;
        speakerResolved = true;
        try {
            AudioManager am =
                    (AudioManager) appContext.getSystemService(Context.AUDIO_SERVICE);
            if (am != null) {
                for (AudioDeviceInfo device : am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
                    if (device.getType() == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER) {
                        speakerDevice = device;
                        break;
                    }
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "resolveSpeaker failed", t);
        }
        return speakerDevice;
    }

    private void applyActiveState(boolean active) {
        usbActive = active;
        AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
        if (active) {
            super.setVolume(0f);
            AudioDeviceInfo speaker = resolveSpeaker();
            if (speaker != null) {
                try {
                    super.setPreferredDevice(speaker);
                } catch (Throwable t) {
                    Log.w(TAG, "setPreferredDevice(speaker) failed", t);
                }
            }
            if (backend != null) {
                backend.pauseStream(!playing);
            }
            Log.i(TAG, "USB output active: muted system AudioTrack");
        } else {
            super.setVolume(pendingVolume);
            try {
                super.setPreferredDevice(preferredDevice);
            } catch (Throwable t) {
                Log.w(TAG, "restore preferred device failed", t);
            }
            Log.i(TAG, "USB output inactive: system AudioTrack audible");
        }
    }

    @Override
    public void onUsbActiveChanged(boolean active) {
        applyActiveState(active);
    }

    @Override
    public void configure(AudioSink.AudioSinkConfig audioSinkConfig)
            throws AudioSink.ConfigurationException {
        super.configure(audioSinkConfig);
        applyActiveState(processor.isUsbActive());
    }

    @Override
    public void play() {
        playing = true;
        super.play();
        if (usbActive) {
            AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
            if (backend != null) backend.pauseStream(false);
        }
    }

    @Override
    public void pause() {
        playing = false;
        super.pause();
        if (usbActive) {
            AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
            if (backend != null) backend.pauseStream(true);
        }
    }

    @Override
    public void setVolume(float volume) {
        pendingVolume = volume;
        if (usbActive) {
            super.setVolume(0f);
        } else {
            super.setVolume(volume);
        }
    }

    @Override
    public void setPreferredDevice(AudioDeviceInfo device) {
        preferredDevice = device;
        if (usbActive) {
            AudioDeviceInfo speaker = resolveSpeaker();
            if (speaker != null) {
                try {
                    super.setPreferredDevice(speaker);
                } catch (Throwable t) {
                    Log.w(TAG, "setPreferredDevice(speaker) failed", t);
                }
            }
        } else {
            super.setPreferredDevice(device);
        }
    }

    @Override
    public void reset() {
        playing = false;
        super.reset();
        if (usbActive) applyActiveState(false);
    }

    @Override
    public void release() {
        playing = false;
        super.release();
        processor.releaseOutput();
        if (usbActive) applyActiveState(false);
    }
}
