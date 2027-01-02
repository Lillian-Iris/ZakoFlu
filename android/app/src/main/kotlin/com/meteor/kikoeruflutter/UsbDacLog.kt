package com.meteor.kikoeruflutter

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Rolling on-device USB DAC diagnostics log.
 *
 * Every lifecycle/stream event is written to logcat and to a small file in the
 * app support directory. The settings page can show the tail and clear it, so
 * underrun/disconnect issues can be inspected without ADB.
 */
object UsbDacLog {
    private const val TAG = "ZakoUsbDac"
    private const val MAX_FILE_BYTES = 512 * 1024L
    private const val MAX_LINES = 1000
    private const val MAX_MESSAGE_CHARS = 800

    private val mainHandler = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()
    private val writeScheduled = AtomicBoolean(false)
    private val lock = Any()
    private val pending = ArrayDeque<String>()
    private val timeFormat = SimpleDateFormat("MM-dd HH:mm:ss.SSS", Locale.US)

    @Volatile private var logFile: File? = null
    @Volatile private var channel: MethodChannel? = null
    @Volatile private var stateProvider: (() -> Map<String, Any?>?)? = null

    fun initialize(
        context: Context,
        methodChannel: MethodChannel,
        states: () -> Map<String, Any?>?,
    ) {
        channel = methodChannel
        stateProvider = states
        logFile = File(File(context.filesDir, "usb_dac"), "usb_dac.log")
        logFile?.parentFile?.let { dir -> if (!dir.exists()) dir.mkdirs() }
    }

    fun i(message: String) {
        Log.i(TAG, message)
        write("I", message)
    }

    fun w(message: String) {
        Log.w(TAG, message)
        write("W", message)
    }

    fun e(message: String) {
        Log.e(TAG, message)
        write("E", message)
    }

    fun e(message: String, error: Throwable) {
        Log.e(TAG, message, error)
        write("E", message + ": " + error.stackTraceToString())
    }

    private fun write(level: String, message: String) {
        val text = synchronized(timeFormat) { timeFormat.format(Date()) } +
            " " + level + " " +
            message.replace("\n", "\\n").take(MAX_MESSAGE_CHARS)
        synchronized(lock) { pending.addLast(text) }
        if (writeScheduled.compareAndSet(false, true)) {
            io.execute { drain() }
        }
    }

    private fun drain() {
        val file = logFile
        while (true) {
            val batch = synchronized(lock) {
                if (pending.isEmpty()) {
                    writeScheduled.set(false)
                    return
                }
                val copy = pending.toList()
                pending.clear()
                copy
            }
            if (file == null) {
                writeScheduled.set(false)
                return
            }
            try {
                file.parentFile?.let { if (!it.exists()) it.mkdirs() }
                batch.forEach { line -> file.appendText(line + "\n") }
                trimIfNeeded(file)
            } catch (_: Throwable) {
                // Logging must never break playback.
            }
        }
    }

    private fun trimIfNeeded(file: File) {
        try {
            if (file.length() <= MAX_FILE_BYTES) return
            val lines = file.readLines().takeLast(MAX_LINES)
            file.writeText(lines.joinToString("\n", postfix = "\n"))
        } catch (_: Throwable) {
        }
    }

    fun recentText(maxLines: Int = 160): String {
        val file = logFile ?: return ""
        return try {
            if (!file.exists()) return ""
            file.readLines().takeLast(maxLines.coerceAtLeast(1)).joinToString("\n")
        } catch (_: Throwable) {
            ""
        }
    }

    fun clear() {
        val file = logFile ?: return
        io.execute {
            try {
                if (file.exists()) file.writeText("")
            } catch (_: Throwable) {
            }
        }
    }

    /** Called from a background thread after notable state transitions. */
    fun notifyStateChanged() {
        val ch = channel ?: return
        val provider = stateProvider ?: return
        val map = runCatching { provider() }.getOrNull() ?: return
        mainHandler.post {
            runCatching { ch.invokeMethod("onStateChanged", map) }
        }
    }
}
