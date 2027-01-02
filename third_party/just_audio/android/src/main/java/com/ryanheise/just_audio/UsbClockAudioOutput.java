package com.ryanheise.just_audio;

import android.media.AudioDeviceInfo;
import android.media.AudioTrack;
import android.os.SystemClock;
import androidx.annotation.Nullable;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.PlaybackParameters;
import androidx.media3.exoplayer.analytics.PlayerId;
import androidx.media3.exoplayer.audio.AudioOutput;
import androidx.media3.exoplayer.audio.AudioOutputProvider;
import androidx.media3.exoplayer.audio.AudioOutputProvider.FormatConfig;
import androidx.media3.exoplayer.audio.AudioOutputProvider.OutputConfig;
import androidx.media3.exoplayer.audio.AudioTrackAudioOutputProvider;
import java.nio.ByteBuffer;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;

/**
 * AudioOutput used while USB exclusive output is active.
 *
 * <p>PCM bytes are already written to the USB driver by {@link UsbOutputAudioProcessor};
 * this output consumes them and advances ExoPlayer's playback clock from elapsed time,
 * so no system AudioTrack is needed. If the USB stream stops or fails, it lazily
 * creates the wrapped AudioTrack output and continues playback there.
 */
final class UsbClockAudioOutput implements AudioOutput {
    private final OutputConfig outputConfig;
    private final AudioTrackAudioOutputProvider fallbackProvider;
    private final FormatConfig formatConfig;
    private final List<Listener> listeners = new CopyOnWriteArrayList<>();
    private final int frameSizeBytes;

    private AudioOutput fallbackOutput;
    private boolean usingFallback;
    private volatile boolean released;
    private float volume = 1f;
    private PlaybackParameters playbackParameters = PlaybackParameters.DEFAULT;
    private boolean playing;
    private long basePositionUs;
    private long resumeRealtimeMs;
    private long fallbackPositionOffsetUs;
    @Nullable private AudioDeviceInfo preferredDevice;
    private int attachedAuxEffectId;
    private float auxEffectSendLevel = 1f;
    @Nullable private PlayerId playerId;

    UsbClockAudioOutput(
            OutputConfig outputConfig,
            AudioTrackAudioOutputProvider fallbackProvider,
            FormatConfig formatConfig) {
        this.outputConfig = outputConfig;
        this.fallbackProvider = fallbackProvider;
        this.formatConfig = formatConfig;
        int bytesPerSample = outputConfig.encoding == C.ENCODING_PCM_FLOAT ? 4 : 2;
        int channels = Integer.bitCount(outputConfig.channelMask);
        this.frameSizeBytes = bytesPerSample * Math.max(1, channels);
    }

    boolean isUsingUsbClock() {
        return !released && !usingFallback;
    }

    /** Switches the current stream to the system AudioTrack output after a USB failure. */
    void requestSystemOutput() {
        if (!released && !usingFallback) {
            try {
                ensureFallbackOutput();
            } catch (WriteException e) {
                // Nothing else can be done here; the sink will report the failure.
            }
        }
    }

    private long currentPositionUs() {
        if (usingFallback && fallbackOutput != null) {
            return fallbackPositionOffsetUs + Math.max(0L, fallbackOutput.getPositionUs());
        }
        if (!playing) {
            return basePositionUs;
        }
        return basePositionUs
                + (SystemClock.elapsedRealtime() - resumeRealtimeMs) * 1000L;
    }

    private void ensureFallbackOutput() throws WriteException {
        if (fallbackOutput != null) return;
        long positionUs = currentPositionUs();
        android.util.Log.i("ZakoUsbClock", "creating fallback AudioTrack output");
        try {
            OutputConfig fallbackConfig = fallbackProvider.getOutputConfig(formatConfig);
            AudioOutput output = fallbackProvider.getAudioOutput(fallbackConfig);
            output.setVolume(volume);
            output.setPlaybackParameters(playbackParameters);
            if (preferredDevice != null) output.setPreferredDevice(preferredDevice);
            if (attachedAuxEffectId != 0) output.attachAuxEffect(attachedAuxEffectId);
            output.setAuxEffectSendLevel(auxEffectSendLevel);
            if (playerId != null) output.setPlayerId(playerId);
            for (Listener listener : listeners) {
                output.addListener(listener);
            }
            fallbackOutput = output;
            fallbackPositionOffsetUs = positionUs;
            usingFallback = true;
            if (playing) {
                output.play();
            } else {
                output.pause();
            }
        } catch (Exception e) {
            throw new WriteException(AudioTrack.ERROR_INVALID_OPERATION, false);
        }
    }

    @Override
    public void play() {
        if (fallbackOutput != null) fallbackOutput.play();
        if (!playing) {
            playing = true;
            resumeRealtimeMs = SystemClock.elapsedRealtime();
        }
    }

    @Override
    public void pause() {
        if (fallbackOutput != null) fallbackOutput.pause();
        if (playing) {
            basePositionUs = currentPositionUs();
            playing = false;
        }
    }

    @Override
    public boolean write(ByteBuffer source, int encodedAccessUnitCount, long presentationTimeUs)
            throws WriteException {
        if (usingFallback) {
            return fallbackOutput.write(source, encodedAccessUnitCount, presentationTimeUs);
        }
        AudioSinkHook.Backend backend = AudioSinkHook.getBackend();
        if (backend == null || !backend.isUsbStreaming()) {
            ensureFallbackOutput();
            return fallbackOutput.write(source, encodedAccessUnitCount, presentationTimeUs);
        }
        final int wanted = source.remaining();
        final int written = backend.write(source.slice(), wanted);
        if (written < 0) {
            backend.stopStream();
            backend.reportStreamFailure("USB 输出失败，已自动回退系统输出");
            ensureFallbackOutput();
            return fallbackOutput.write(source, encodedAccessUnitCount, presentationTimeUs);
        }
        if (written > wanted) {
            source.position(source.limit());
            return true;
        }
        if (written > 0) {
            source.position(source.position() + written);
        }
        // Partial or zero progress means the USB ring is full: returning false
        // gives Media3 standard AudioOutput backpressure and it retries later.
        return written == wanted;
    }

    @Override
    public void flush() {
        if (fallbackOutput != null) fallbackOutput.flush();
        basePositionUs = 0;
        resumeRealtimeMs = SystemClock.elapsedRealtime();
        fallbackPositionOffsetUs = 0;
    }

    @Override
    public void stop() {
        if (fallbackOutput != null) fallbackOutput.stop();
        playing = false;
        basePositionUs = 0;
    }

    @Override
    public void release() {
        if (fallbackOutput != null) {
            fallbackOutput.release();
            fallbackOutput = null;
        }
        released = true;
        usingFallback = false;
        listeners.clear();
    }

    @Override
    public void setVolume(float volume) {
        this.volume = volume;
        if (fallbackOutput != null) fallbackOutput.setVolume(volume);
    }

    @Override
    public boolean isOffloadedPlayback() {
        return false;
    }

    @Override
    public int getAudioSessionId() {
        return outputConfig.audioSessionId;
    }

    @Override
    public int getSampleRate() {
        return outputConfig.sampleRate;
    }

    @Override
    public long getBufferSizeInFrames() {
        return Math.max(1, outputConfig.bufferSize / frameSizeBytes);
    }

    @Override
    public long getPositionUs() {
        return currentPositionUs();
    }

    @Override
    public PlaybackParameters getPlaybackParameters() {
        return playbackParameters;
    }

    @Override
    public boolean isStalled() {
        return fallbackOutput != null && fallbackOutput.isStalled();
    }

    @Override
    public void addListener(Listener listener) {
        listeners.add(listener);
        if (fallbackOutput != null) fallbackOutput.addListener(listener);
    }

    @Override
    public void removeListener(Listener listener) {
        listeners.remove(listener);
        if (fallbackOutput != null) fallbackOutput.removeListener(listener);
    }

    @Override
    public void setPlaybackParameters(PlaybackParameters playbackParameters) {
        this.playbackParameters = playbackParameters;
        if (fallbackOutput != null) fallbackOutput.setPlaybackParameters(playbackParameters);
    }

    @Override
    public void setOffloadDelayPadding(int delayInFrames, int paddingInFrames) {
        // Offload is not used for USB output.
    }

    @Override
    public void setOffloadEndOfStream() {
        // Offload is not used for USB output.
    }

    @Override
    public void setPlayerId(PlayerId playerId) {
        this.playerId = playerId;
        if (fallbackOutput != null) fallbackOutput.setPlayerId(playerId);
    }

    @Override
    public void attachAuxEffect(int effectId) {
        attachedAuxEffectId = effectId;
        if (fallbackOutput != null) fallbackOutput.attachAuxEffect(effectId);
    }

    @Override
    public void setAuxEffectSendLevel(float level) {
        auxEffectSendLevel = level;
        if (fallbackOutput != null) fallbackOutput.setAuxEffectSendLevel(level);
    }

    @Override
    public void setPreferredDevice(@Nullable AudioDeviceInfo audioDeviceInfo) {
        preferredDevice = audioDeviceInfo;
        if (fallbackOutput != null) fallbackOutput.setPreferredDevice(audioDeviceInfo);
    }
}
