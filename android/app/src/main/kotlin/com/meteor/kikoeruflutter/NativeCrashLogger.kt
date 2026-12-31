package com.meteor.kikoeruflutter

import android.content.Context
import android.os.Build
import android.util.Log
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Records uncaught Java/Kotlin exceptions into the same log directory that
 * [LogService] reads on the next startup. Native (C/C++) crashes are outside
 * the JVM handler and are not covered here.
 */
internal object NativeCrashLogger {
    @Volatile
    private var installed = false

    fun install(context: Context) {
        if (installed) return
        installed = true
        val appContext = context.applicationContext
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            try {
                val dir = File(appContext.filesDir, "logs")
                if (!dir.exists()) dir.mkdirs()
                val timestamp = SimpleDateFormat(
                    "yyyy-MM-dd HH:mm:ss.SSS",
                    Locale.US
                ).format(Date())
                val report = buildString {
                    appendLine("Time: $timestamp")
                    appendLine("Thread: ${thread.name}")
                    appendLine(
                        "Device: ${Build.MANUFACTURER} ${Build.MODEL} " +
                            "(SDK ${Build.VERSION.SDK_INT})"
                    )
                    appendLine(Log.getStackTraceString(throwable))
                }
                File(dir, "native_crash.log").appendText(report)
            } catch (_: Throwable) {
                // Crash logging must never hide the original crash.
            }
            previous?.uncaughtException(thread, throwable)
        }
    }
}
