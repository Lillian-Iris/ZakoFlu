package com.meteor.kikoeruflutter

import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.audio.ForwardingAudioSink
import java.nio.ByteBuffer

/**
 * Media3 AudioSink that optionally routes PCM bit-perfectly to a USB Audio
 * Class DAC via libusb while keeping the default AudioSink muted as fallback.
 *
 * - When USB DAC mode is disabled / no DAC is open: behaves exactly like the
 *   wrapped [DefaultAudioSink].
 * - When a DAC is open and [UsbDacManager.startStream] succeeds: decoded PCM
 *   from ExoPlayer is forwarded to the native isochronous engine; playback
 *   position is derived from frames actually consumed by the USB host.
 * - Any write failure / stalled transfer flips back to the default sink
 *   immediately and reports the failure to Dart.
 */
@OptIn(UnstableApi::class)
class UsbDacAudioSink(
    private val appContext: Context,
    delegate: DefaultAudioSink,
) : ForwardingAudioSink(delegate) {

    private companion object {
        const val TAG = "ZakoUsbSink"
    }

    private var pendingVolume = 1f
    private val audioManager =
        appContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
    private var lastAppliedUsbVolume = -1f
    private var lastVolumeRefreshNs = 0L
    private var preferredDevice: AudioDeviceInfo? = null
    private var speakerDevice: AudioDeviceInfo? = null
    private var speakerResolved = false

    @Volatile private var usbActive = false
    // Mirrors DefaultAudioSink's playing flag. ExoPlayer may call play()
    // before configure() (e.g. when restoring a session or switching tracks),
    // so configure() must preserve the current playing state instead of
    // starting the native stream paused unconditionally.
    private var playing = false
    private var sampleRate = 48000
    private var channelCount = 2
    private var sourceBits = 16
    private var sourceIsFloat = false
    private var sourceFrameBytes = 4

    private var anchorMediaTimeUs = -1L
    private var anchorFrames = 0L
    private var pendingBase = 0L
    private var pendingEnqueued = 0L
    private var handledEndOfStream = false

    private fun resolveSpeaker(): AudioDeviceInfo? {
        if (speakerResolved) return speakerDevice
        speakerResolved = true
        speakerDevice = try {
            val am = appContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            am?.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                ?.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
        } catch (t: Throwable) {
            Log.w(TAG, "resolveSpeaker failed", t)
            null
        }
        return speakerDevice
    }

    private fun updateUsbVolume(force: Boolean = false) {
        if (!usbActive) return
        val now = System.nanoTime()
        if (!force && now - lastVolumeRefreshNs < 250_000_000L) return
        lastVolumeRefreshNs = now

        val ratio = try {
            val am = audioManager
            val max = am?.getStreamMaxVolume(AudioManager.STREAM_MUSIC) ?: 0
            if (am != null && max > 0) {
                if (am.isStreamMute(AudioManager.STREAM_MUSIC)) {
                    0f
                } else {
                    (am.getStreamVolume(AudioManager.STREAM_MUSIC).toFloat() /
                            max.toFloat()).coerceIn(0f, 1f)
                }
            } else {
                1f
            }
        } catch (t: Throwable) {
            Log.w(TAG, "read system volume failed", t)
            1f
        }

        // The direct USB path bypasses AudioFlinger's volume stage, so apply
        // the app's player volume multiplied by the system media volume here.
        // At 100% + max system volume this stays unity (bit-perfect) and the
        // native converter can keep its direct-copy fast path.
        val effective = (pendingVolume * ratio).coerceIn(0f, 1f)
        if (force || effective != lastAppliedUsbVolume) {
            lastAppliedUsbVolume = effective
            UsbDacManager.setVolume(effective)
            Log.i(TAG, "USB volume app=$pendingVolume system=$ratio effective=$effective")
        }
    }

    private fun muteDelegateForUsb() {
        super.setVolume(0f)
        val speaker = resolveSpeaker()
        if (speaker != null) {
            runCatching { super.setPreferredDevice(speaker) }
                .onFailure { Log.w(TAG, "setPreferredDevice(speaker) failed", it) }
        }
    }

    private fun unmuteDelegate() {
        super.setVolume(pendingVolume)
        runCatching { super.setPreferredDevice(preferredDevice) }
            .onFailure { Log.w(TAG, "restore preferred device failed", it) }
    }

    override fun configure(format: Format, specifiedBufferSize: Int, outputChannels: IntArray?) {
        sampleRate = if (format.sampleRate > 0) format.sampleRate else 48000
        channelCount = if (format.channelCount > 0) format.channelCount else 2
        sourceIsFloat = format.pcmEncoding == C.ENCODING_PCM_FLOAT
        sourceBits = when (format.pcmEncoding) {
            C.ENCODING_PCM_24BIT -> 24
            C.ENCODING_PCM_32BIT, C.ENCODING_PCM_FLOAT -> 32
            else -> 16
        }
        sourceFrameBytes = (((sourceBits + 7) / 8).coerceAtLeast(1)) * channelCount

        val canUseUsb = UsbDacManager.isEnabled &&
            UsbDacManager.isDeviceOpen() &&
            UsbDacManager.startStream(sampleRate, channelCount, sourceBits, sourceIsFloat)

        if (canUseUsb) {
            usbActive = true
            resetAnchors()
            UsbDacManager.pauseStream(!playing)
            updateUsbVolume(force = true)
            muteDelegateForUsb()
            val delegateFormat = if (sampleRate > 48000) {
                format.buildUpon().setSampleRate(48000).build()
            } else {
                format
            }
            super.configure(delegateFormat, specifiedBufferSize, outputChannels)
            Log.i(
                TAG,
                "USB sink configured: ${sampleRate}Hz/${sourceBits}bit/$channelCount ch " +
                    "float=$sourceIsFloat playing=$playing status=${UsbDacManager.statusText()}",
            )
        } else {
            if (usbActive) {
                UsbDacManager.stopStream()
            }
            usbActive = false
            unmuteDelegate()
            super.configure(format, specifiedBufferSize, outputChannels)
            if (UsbDacManager.isEnabled) {
                Log.i(
                    TAG,
                    "USB sink unavailable for ${sampleRate}Hz -> fallback to DefaultAudioSink " +
                        "(open=${UsbDacManager.isDeviceOpen()}, status=${UsbDacManager.statusText()})",
                )
            }
        }
    }

    private fun resetAnchors() {
        anchorMediaTimeUs = -1L
        anchorFrames = 0L
        pendingBase = 0L
        pendingEnqueued = 0L
        handledEndOfStream = false
    }

    override fun handleBuffer(
        buffer: ByteBuffer,
        presentationTimeUs: Long,
        encodedAccessUnitCount: Int,
    ): Boolean {
        if (!usbActive) {
            return super.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount)
        }
        val remaining = buffer.remaining()
        if (remaining <= 0) return true
        updateUsbVolume()

        val direct: ByteBuffer = if (buffer.isDirect) {
            buffer.slice().order(buffer.order())
        } else {
            ByteBuffer.allocateDirect(remaining).also { copy ->
                val dup = buffer.slice()
                copy.put(dup)
                copy.flip()
            }
        }

        val written = UsbDacManager.write(direct, remaining)
        if (written < 0 || UsbDacManager.hasFatalError()) {
            Log.w(
                TAG,
                "USB write failed (written=$written/$remaining) — falling back to system output",
            )
            usbActive = false
            UsbDacManager.stopStream()
            UsbDacManager.reportStreamFailure("USB 输出失败，已自动回退系统输出")
            unmuteDelegate()
            return super.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount)
        }
        if (written == 0) {
            // Ring is full (normal while ExoPlayer pre-buffers when paused).
            // Retain this buffer and let ExoPlayer retry it later.
            return false
        }

        buffer.position(buffer.position() + written)
        if (anchorMediaTimeUs < 0L) {
            anchorMediaTimeUs = maxOf(0L, presentationTimeUs)
            anchorFrames = UsbDacManager.framesWritten()
            pendingBase = anchorFrames
            pendingEnqueued = 0L
        }
        pendingEnqueued += (written / sourceFrameBytes).toLong()
        return written == remaining
    }

    override fun getCurrentPositionUs(sourceEnded: Boolean): Long {
        if (!usbActive || anchorMediaTimeUs < 0L) {
            return super.getCurrentPositionUs(sourceEnded)
        }
        val consumed = (UsbDacManager.framesWritten() - anchorFrames).coerceAtLeast(0L)
        val rate = sampleRate.coerceAtLeast(1).toLong()
        return anchorMediaTimeUs + consumed * 1_000_000L / rate
    }

    override fun hasPendingData(): Boolean {
        if (!usbActive) return super.hasPendingData()
        val consumed = UsbDacManager.framesWritten() - pendingBase
        return pendingEnqueued > consumed || super.hasPendingData()
    }

    override fun isEnded(): Boolean {
        if (!usbActive) return super.isEnded()
        return handledEndOfStream && !hasPendingData()
    }

    override fun playToEndOfStream() {
        handledEndOfStream = true
        super.playToEndOfStream()
    }

    override fun play() {
        playing = true
        super.play()
        Log.i(TAG, "USB sink play (usbActive=$usbActive)")
        if (usbActive) {
            updateUsbVolume(force = true)
            UsbDacManager.pauseStream(false)
        }
    }

    override fun pause() {
        playing = false
        super.pause()
        Log.i(TAG, "USB sink pause (usbActive=$usbActive)")
        if (usbActive) {
            UsbDacManager.pauseStream(true)
        }
    }

    override fun flush() {
        super.flush()
        if (usbActive) {
            UsbDacManager.flushStream()
            anchorMediaTimeUs = -1L
            anchorFrames = UsbDacManager.framesWritten()
            pendingBase = anchorFrames
            pendingEnqueued = 0L
            handledEndOfStream = false
        }
    }

    override fun reset() {
        playing = false
        if (usbActive) {
            UsbDacManager.stopStream()
            usbActive = false
        }
        unmuteDelegate()
        resetAnchors()
        super.reset()
    }

    override fun release() {
        playing = false
        if (usbActive) {
            UsbDacManager.stopStream()
            usbActive = false
        }
        unmuteDelegate()
        resetAnchors()
        super.release()
    }

    override fun setVolume(volume: Float) {
        pendingVolume = volume
        if (usbActive) {
            super.setVolume(0f)
            updateUsbVolume(force = true)
        } else {
            super.setVolume(volume)
        }
    }

    override fun setPreferredDevice(device: AudioDeviceInfo?) {
        preferredDevice = device
        if (usbActive) {
            val speaker = resolveSpeaker()
            if (speaker != null) runCatching { super.setPreferredDevice(speaker) }
        } else {
            super.setPreferredDevice(device)
        }
    }
}
