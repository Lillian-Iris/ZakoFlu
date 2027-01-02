package com.meteor.kikoeruflutter

import android.app.ActivityManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.provider.Settings
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbInterface
import android.hardware.usb.UsbManager
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import androidx.core.content.ContextCompat
import com.ryanheise.just_audio.AudioSinkHook
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import kotlin.math.pow

/**
 * Owns the Android USB Host lifecycle for a USB Audio Class DAC and forwards
 * PCM to the native libusb driver.
 *
 * Exposed to Dart on MethodChannel "com.meteor.kikoeruflutter/usb_dac":
 *  - getState
 *  - setEnabled(enabled: Boolean)
 *  - refresh
 * Native -> Dart callback: onStateChanged(map)
 */
object UsbDacManager : AudioSinkHook.Backend {
    private const val TAG = "ZakoUsbDac"
    private const val CHANNEL = "com.meteor.kikoeruflutter/usb_dac"
    private const val ACTION_USB_PERMISSION = "com.zakoflu.app.USB_DAC_PERMISSION"
    // Standard audio-taper curve for the software volume used when USB output
    // bypasses AudioFlinger: system min step ≈ -60 dB, max step = 0 dB.
    private const val VOLUME_RANGE_DB = 60.0

    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()

    private var native: UsbDacNative? = null
    private var nativePtr: Long = 0L
    private var appContext: Context? = null
    private var usbManager: UsbManager? = null
    private var audioManager: AudioManager? = null
    private var powerManager: PowerManager? = null
    private val wakeLockLock = Any()
    @Volatile private var usbWakeLock: PowerManager.WakeLock? = null
    private var channel: MethodChannel? = null
    private var receiverRegistered = false
    private var screenReceiverRegistered = false
    private var processStartedAtElapsed: Long = 0L
    @Volatile private var lastLoggedUnderruns: Int = 0
    @Volatile private var lastLoggedVolume: Float = -1f

    @Volatile private var enabled: Boolean = false
    @Volatile private var currentDevice: UsbDevice? = null
    @Volatile private var connection: UsbDeviceConnection? = null
    @Volatile private var deviceName: String = ""
    @Volatile private var lastError: String? = null
    @Volatile private var pendingPermissionDeviceId: Int = -1
    @Volatile private var initialNativeError: String? = null

    // ── software volume follows the system media volume on a standard dB curve ──
    @Volatile private var startGeneration: Int = 0
    private val volumeHandler = Handler(Looper.getMainLooper())
    @Volatile private var volumePolling = false
    private val volumePoller = object : Runnable {
        override fun run() {
            applyVolumeNow()
            monitorUnderruns()
            if (volumePolling) volumeHandler.postDelayed(this, 250L)
        }
    }

    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_SCREEN_ON -> {
                    UsbDacLog.i("screen on (streaming=${isStreaming()}, status=${statusText()})")
                }
                Intent.ACTION_SCREEN_OFF -> {
                    UsbDacLog.i("screen off (streaming=${isStreaming()}, status=${statusText()})")
                }
            }
        }
    }

    private val usbReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                ACTION_USB_PERMISSION -> {
                    val device = getUsbDeviceExtra(intent)
                    val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
                    UsbDacLog.i("USB permission result: granted=$granted device=${device?.deviceName}")
                    pendingPermissionDeviceId = -1
                    if (granted && device != null && enabled) {
                        worker.execute { openDevice(device) }
                    } else if (!granted) {
                        lastError = "USB 权限被拒绝"
                        notifyState()
                    }
                }
                UsbManager.ACTION_USB_DEVICE_ATTACHED -> {
                    UsbDacLog.i("USB device attached")
                    if (enabled) worker.execute { attachIfPossible() } else notifyState()
                }
                UsbManager.ACTION_USB_DEVICE_DETACHED -> {
                    val device = getUsbDeviceExtra(intent)
                    UsbDacLog.i("USB device detached: ${device?.deviceName}")
                    if (device != null && currentDevice?.deviceId == device.deviceId) {
                        lastError = "USB DAC 已断开"
                        worker.execute {
                            closeCurrent()
                            notifyState()
                        }
                    } else {
                        notifyState()
                    }
                }
            }
        }
    }

    private fun getUsbDeviceExtra(intent: Intent): UsbDevice? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
        }
    }

    /**
     * USB exclusive output keeps playing through the screen being off, which
     * fails on devices that freeze background apps. Require the standard
     * "ignore battery optimizations" / unrestricted background state first.
     */
    fun isBackgroundUnrestricted(): Boolean {
        val ctx = appContext ?: return true
        val ignoring = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val pm = powerManager ?: ctx.getSystemService(Context.POWER_SERVICE) as? PowerManager
            pm?.isIgnoringBatteryOptimizations(ctx.packageName) ?: true
        } else {
            true
        }
        val restricted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val am = ctx.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            am?.isBackgroundRestricted == true
        } else {
            false
        }
        return ignoring && !restricted
    }

    private fun openBackgroundSettings() {
        val ctx = appContext ?: return
        val pkg = ctx.packageName
        val candidates = listOf(
            Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$pkg"),
            ),
            Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$pkg")),
        )
        for (intent in candidates) {
            try {
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                if (intent.resolveActivity(ctx.packageManager) != null) {
                    ctx.startActivity(intent)
                    return
                }
            } catch (t: Throwable) {
                Log.w(TAG, "openBackgroundSettings failed", t)
            }
        }
    }

    fun initialize(context: Context, messenger: BinaryMessenger) {
        val ctx = context.applicationContext
        processStartedAtElapsed = android.os.SystemClock.elapsedRealtime()
        appContext = ctx
        usbManager = ctx.getSystemService(Context.USB_SERVICE) as? UsbManager
        audioManager = ctx.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        powerManager = ctx.getSystemService(Context.POWER_SERVICE) as? PowerManager
        channel = MethodChannel(messenger, CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "getState" -> result.success(stateMap())
                    "setEnabled" -> {
                        val value = call.argument<Boolean>("enabled") ?: false
                        setEnabled(value)
                        result.success(stateMap())
                    }
                    "refresh" -> {
                        if (enabled) worker.execute { attachIfPossible() }
                        result.success(stateMap())
                    }
                    "getLog" -> result.success(UsbDacLog.recentText())
                    "isBackgroundUnrestricted" -> result.success(isBackgroundUnrestricted())
                    "openBackgroundSettings" -> {
                        openBackgroundSettings()
                        result.success(null)
                    }
                    "clearLog" -> {
                        UsbDacLog.clear()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        UsbDacLog.initialize(ctx, channel!!) { stateMap() }
        UsbDacLog.i(
            "initialize: enabled=$enabled devicePresent=${findAudioDevice() != null} " +
                "status=${statusText() ?: initialNativeError ?: ""}",
        )

        try {
            val n = UsbDacNative()
            native = n
            nativePtr = n.nativeCreate()
        } catch (t: Throwable) {
            initialNativeError = "USB 独占不可用: ${t.message}"
            UsbDacLog.e("Failed to load usb_dac_driver", t)
        }
        AudioSinkHook.setBackend(this)

        registerReceivers(ctx)
    }

    private fun registerReceivers(ctx: Context) {
        if (receiverRegistered) return
        val filter = IntentFilter().apply {
            addAction(ACTION_USB_PERMISSION)
            addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED)
            addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
        }
        try {
            ContextCompat.registerReceiver(
                ctx,
                usbReceiver,
                filter,
                ContextCompat.RECEIVER_NOT_EXPORTED,
            )
            receiverRegistered = true
        } catch (t: Throwable) {
            UsbDacLog.w("registerReceiver failed: ${t.message}")
        }
        if (!screenReceiverRegistered) {
            try {
                ContextCompat.registerReceiver(
                    ctx,
                    screenReceiver,
                    IntentFilter().apply {
                        addAction(Intent.ACTION_SCREEN_ON)
                        addAction(Intent.ACTION_SCREEN_OFF)
                    },
                    ContextCompat.RECEIVER_NOT_EXPORTED,
                )
                screenReceiverRegistered = true
            } catch (t: Throwable) {
                UsbDacLog.w("register screen receiver failed: ${t.message}")
            }
        }
    }

    private fun findAudioDevice(): UsbDevice? {
        val manager = usbManager ?: return null
        val devices = try {
            manager.deviceList.values
        } catch (t: Throwable) {
            return null
        }
        // Prefer a device exposing Audio Streaming (class 1, subclass 2)
        val streaming = devices.firstOrNull { dev ->
            (0 until dev.interfaceCount).any { i ->
                val intf = dev.getInterface(i)
                intf.interfaceClass == UsbConstants.USB_CLASS_AUDIO &&
                    intf.interfaceSubclass == 2
            }
        }
        if (streaming != null) return streaming
        return devices.firstOrNull { dev ->
            (0 until dev.interfaceCount).any { i ->
                dev.getInterface(i).interfaceClass == UsbConstants.USB_CLASS_AUDIO
            }
        }
    }

    private fun findStreamingInterface(device: UsbDevice): UsbInterface? {
        for (i in 0 until device.interfaceCount) {
            val intf = device.getInterface(i)
            if (intf.interfaceClass == UsbConstants.USB_CLASS_AUDIO &&
                intf.interfaceSubclass == 2
            ) {
                return intf
            }
        }
        for (i in 0 until device.interfaceCount) {
            val intf = device.getInterface(i)
            if (intf.interfaceClass == UsbConstants.USB_CLASS_AUDIO) return intf
        }
        return null
    }

    private fun setEnabled(value: Boolean) {
        UsbDacLog.i("setEnabled: $value (previous=$enabled)")
        enabled = value
        startGeneration++
        if (!value) {
            lastError = null
        }
        worker.execute {
            if (value) attachIfPossible() else closeCurrent()
            notifyState()
        }
    }

    private fun attachIfPossible() {
        if (!enabled) return
        if (initialNativeError != null) {
            lastError = initialNativeError
            notifyState()
            return
        }
        val device = findAudioDevice()
        if (device == null) {
            closeCurrent()
            lastError = null
            notifyState()
            return
        }
        val manager = usbManager ?: return
        if (currentDevice?.deviceId == device.deviceId && connection != null) {
            notifyState()
            return
        }
        if (manager.hasPermission(device)) {
            openDevice(device)
        } else {
            requestPermission(device)
        }
    }

    private fun requestPermission(device: UsbDevice) {
        val ctx = appContext ?: return
        val manager = usbManager ?: return
        if (pendingPermissionDeviceId == device.deviceId) return
        pendingPermissionDeviceId = device.deviceId
        Log.i(TAG, "Requesting USB permission for ${device.deviceName}")
        mainHandler.post {
            try {
                val intent = Intent(ACTION_USB_PERMISSION).setPackage(ctx.packageName)
                var flags = PendingIntent.FLAG_UPDATE_CURRENT
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    flags = flags or PendingIntent.FLAG_MUTABLE
                }
                val pi = PendingIntent.getBroadcast(ctx, 0, intent, flags)
                manager.requestPermission(device, pi)
            } catch (t: Throwable) {
                pendingPermissionDeviceId = -1
                lastError = "请求 USB 权限失败: ${t.message}"
                notifyState()
            }
        }
    }

    private fun openDevice(device: UsbDevice) {
        if (!enabled) return
        val manager = usbManager ?: return
        val n = native
        if (n == null || nativePtr == 0L) {
            lastError = initialNativeError ?: "USB 驱动未初始化"
            notifyState()
            return
        }
        if (!manager.hasPermission(device)) {
            requestPermission(device)
            return
        }

        closeCurrent()

        if (findStreamingInterface(device) == null) {
            lastError = "该 USB 设备没有音频流接口"
            notifyState()
            return
        }

        var conn: UsbDeviceConnection? = null
        try {
            conn = manager.openDevice(device)
            if (conn == null) {
                lastError = "无法打开 USB 设备"
                notifyState()
                return
            }
            // Interface claims (AudioControl + AudioStreaming) are owned by
            // the native libusb driver, which also detaches the kernel audio
            // driver. Claiming in Java first makes libusb_claim_interface()
            // fail with BUSY and breaks libusb_set_interface_alt_setting().
            val opened = n.nativeOpen(nativePtr, conn.fileDescriptor)
            if (!opened) {
                lastError = "无法初始化 USB DAC（可能被系统音频驱动占用或不支持 UAC 音频流）"
                UsbDacLog.e("nativeOpen failed: ${lastError}")
                conn.close()
                notifyState()
                return
            }
            connection = conn
            currentDevice = device
            deviceName = try {
                device.productName?.takeIf { it.isNotBlank() } ?: "USB DAC"
            } catch (_: Throwable) {
                "USB DAC"
            }
            lastError = null
            startGeneration++
            lastLoggedUnderruns = 0
            UsbDacLog.i("USB DAC opened: $deviceName (${device.deviceName})")
            UsbDacLog.i("status=${statusText() ?: ""}")
            notifyState()
        } catch (t: Throwable) {
            UsbDacLog.e("openDevice failed", t)
            lastError = "打开 USB DAC 失败: ${t.message}"
            runCatching { conn?.close() }
            notifyState()
        }
    }

    private fun closeCurrent() {
        UsbDacLog.i("closeCurrent (streaming=${isStreaming()}, status=${statusText() ?: ""})")
        releaseUsbWakeLock()
        stopVolumePolling()
        if (nativePtr != 0L) {
            runCatching { native?.nativeStop(nativePtr) }
            runCatching { native?.nativeClose(nativePtr) }
        }
        val conn = connection
        connection = null
        currentDevice = null
        deviceName = ""
        lastLoggedUnderruns = 0
        startGeneration++
        if (conn != null) {
            runCatching { conn.close() }
        }
    }

    private fun safeProductName(device: UsbDevice?): String {
        if (device == null) return ""
        return try {
            device.productName?.takeIf { it.isNotBlank() } ?: ""
        } catch (_: Throwable) {
            ""
        }
    }

    private fun safeManufacturerName(device: UsbDevice?): String {
        if (device == null) return ""
        return try {
            device.manufacturerName?.takeIf { it.isNotBlank() } ?: ""
        } catch (_: Throwable) {
            ""
        }
    }

    private fun stateMap(): Map<String, Any?> {
        val presentDevice = findAudioDevice()
        val infoDevice = currentDevice ?: presentDevice
        val displayName = deviceName.ifBlank { safeProductName(infoDevice) }
        return mapOf(
            "enabled" to enabled,
            "devicePresent" to (presentDevice != null),
            "deviceName" to displayName,
            "manufacturer" to safeManufacturerName(infoDevice),
            "vendorId" to infoDevice?.vendorId,
            "productId" to infoDevice?.productId,
            "devicePath" to (infoDevice?.deviceName ?: ""),
            "opened" to (connection != null && nativePtr != 0L),
            "streaming" to isStreaming(),
            "fatal" to (nativePtr != 0L && (runCatching { native?.nativeHasFatalError(nativePtr) == true }.getOrDefault(false))),
            "error" to lastError,
            "status" to statusText(),
        )
    }

    private fun isStreaming(): Boolean {
        val v = statusText() ?: return false
        return v.contains("streaming=1")
    }

    fun statusText(): String? {
        if (nativePtr == 0L) return initialNativeError
        return runCatching { native?.nativeStatus(nativePtr) }.getOrNull()
    }

    private fun notifyState() {
        val map = stateMap()
        mainHandler.post {
            runCatching { channel?.invokeMethod("onStateChanged", map) }
        }
    }

    // ── Sink-facing API (audio processor / routing sink, ExoPlayer playback thread) ──

    override fun isEnabled(): Boolean = enabled

    override fun startGeneration(): Int = startGeneration

    override fun isDeviceOpen(): Boolean = connection != null && nativePtr != 0L

    override fun isUsbStreaming(): Boolean {
        val ptr = nativePtr
        if (ptr == 0L) return false
        return try {
            native?.nativeStatus(ptr)?.contains("streaming=1") == true
        } catch (t: Throwable) {
            false
        }
    }

    override fun startStream(
        sampleRate: Int,
        channels: Int,
        bits: Int,
        isFloat: Boolean,
    ): Boolean {
        if (!enabled || !isDeviceOpen()) return false
        val n = native ?: return false
        val request = "startStream: rate=$sampleRate ch=$channels bits=$bits float=$isFloat"
        val ok = try {
            n.nativeStart(nativePtr, sampleRate, channels, bits, isFloat)
        } catch (t: Throwable) {
            UsbDacLog.e("nativeStart failed: $request", t)
            false
        }
        if (!ok) {
            lastError = "无法启动 USB 音频流，已回退系统输出"
            UsbDacLog.e("$request -> failed: ${lastError} status=${statusText() ?: ""}")
            notifyState()
        } else {
            lastLoggedUnderruns = 0
            lastLoggedVolume = -1f
            UsbDacLog.i("$request -> ok status=${statusText() ?: ""}")
            acquireUsbWakeLock()
            startVolumePolling()
            applyVolumeNow()
            if (lastError != null) {
                lastError = null
                notifyState()
            }
        }
        return ok
    }

    override fun stopStream() {
        UsbDacLog.i("stopStream (streaming=${isStreaming()}, status=${statusText() ?: ""})")
        releaseUsbWakeLock()
        stopVolumePolling()
        if (nativePtr == 0L) return
        runCatching { native?.nativeStop(nativePtr) }
    }

    override fun pauseStream(paused: Boolean) {
        if (paused) {
            releaseUsbWakeLock()
        } else {
            acquireUsbWakeLock()
        }
        if (nativePtr == 0L) return
        UsbDacLog.i("pauseStream: paused=$paused")
        runCatching { native?.nativeSetPaused(nativePtr, paused) }
    }

    /**
     * Keeps the CPU (and this app) alive while USB playback is running with the
     * screen off. Without a system AudioTrack the OS may consider the app idle
     * and freeze it, which stops the USB clock.
     */
    private fun acquireUsbWakeLock() {
        val pm = powerManager ?: return
        synchronized(wakeLockLock) {
            var lock = usbWakeLock
            if (lock == null) {
                lock = pm.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "ZakoFlu:UsbDac",
                )
                lock.setReferenceCounted(false)
                usbWakeLock = lock
            }
            if (!lock.isHeld) {
                runCatching {
                    lock.acquire()
                    UsbDacLog.i("wakeLock acquired")
                }.onFailure { UsbDacLog.w("acquire wakeLock failed: ${it.message}") }
            }
        }
    }

    private fun releaseUsbWakeLock() {
        val lock = usbWakeLock ?: return
        synchronized(wakeLockLock) {
            if (lock.isHeld) {
                runCatching {
                    lock.release()
                    UsbDacLog.i("wakeLock released")
                }.onFailure { UsbDacLog.w("release wakeLock failed: ${it.message}") }
            }
        }
    }

    private fun startVolumePolling() {
        if (volumePolling) return
        volumePolling = true
        volumeHandler.post(volumePoller)
    }

    private fun stopVolumePolling() {
        volumePolling = false
        volumeHandler.removeCallbacks(volumePoller)
    }

    private fun applyVolumeNow() {
        val ptr = nativePtr
        val n = native
        if (ptr == 0L || n == null) return
        val ratio = try {
            val am = audioManager
            val max = am?.getStreamMaxVolume(AudioManager.STREAM_MUSIC) ?: 0
            if (am != null && max > 0) {
                if (am.isStreamMute(AudioManager.STREAM_MUSIC)) {
                    0f
                } else {
                    (am.getStreamVolume(AudioManager.STREAM_MUSIC).toFloat() / max.toFloat())
                        .coerceIn(0f, 1f)
                }
            } else {
                1f
            }
        } catch (t: Throwable) {
            Log.w(TAG, "read system volume failed", t)
            1f
        }
        val volume = if (ratio <= 0f) {
            0f
        } else {
            10.0.pow(-VOLUME_RANGE_DB * (1.0 - ratio) / 20.0).toFloat()
        }
        if (kotlin.math.abs(volume - lastLoggedVolume) > 0.001f) {
            lastLoggedVolume = volume
            UsbDacLog.i(
                "volume: systemRatio=${"%.3f".format(ratio)} effective=${"%.4f".format(volume)}",
            )
        }
        runCatching { n.nativeSetVolume(ptr, volume.coerceIn(0f, 1f)) }
    }

    private fun monitorUnderruns() {
        val status = statusText() ?: return
        val underruns = Regex("underruns=(\\d+)").find(status)?.groupValues?.get(1)?.toIntOrNull()
            ?: return
        if (underruns > lastLoggedUnderruns) {
            val delta = underruns - lastLoggedUnderruns
            lastLoggedUnderruns = underruns
            UsbDacLog.w("underruns +$delta -> $underruns, status=$status")
        } else if (underruns < lastLoggedUnderruns) {
            lastLoggedUnderruns = underruns
        }
    }

    override fun flushStream() {
        if (nativePtr == 0L) return
        runCatching { native?.nativeFlush(nativePtr) }
    }

    override fun write(buffer: ByteBuffer, length: Int): Int {
        if (nativePtr == 0L) return -1
        return try {
            native?.nativeWrite(nativePtr, buffer, length) ?: -1
        } catch (t: Throwable) {
            UsbDacLog.e("nativeWrite failed", t)
            -1
        }
    }

    fun framesWritten(): Long {
        if (nativePtr == 0L) return 0L
        return runCatching { native?.nativeGetFramesWritten(nativePtr) ?: 0L }.getOrDefault(0L)
    }

    override fun hasFatalError(): Boolean {
        if (nativePtr == 0L) return true
        return runCatching { native?.nativeHasFatalError(nativePtr) ?: true }.getOrDefault(true)
    }

    override fun reportStreamFailure(reason: String) {
        UsbDacLog.e("reportStreamFailure: $reason status=${statusText() ?: ""}")
        if (!enabled) {
            worker.execute {
                runCatching { native?.nativeStop(nativePtr) }
                stopVolumePolling()
                notifyState()
            }
            return
        }
        if (lastError.isNullOrEmpty()) lastError = reason
        notifyState()
        worker.execute {
            // Stop this stream so the next configure/queueInput can retry a fresh
            // one; close the device on fatal errors so system audio can resume.
            runCatching { native?.nativeStop(nativePtr) }
            stopVolumePolling()
            if (hasFatalError() || !isDeviceOpen()) {
                closeCurrent()
            }
            notifyState()
        }
    }
}
