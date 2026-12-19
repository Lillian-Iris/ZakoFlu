package com.meteor.kikoeruflutter

import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * JNI bridge to the vendored libFLAC 1.5.0 encoder for single-file
 * multithreaded WAV -> FLAC conversion.
 *
 * Methods are exposed on MethodChannel
 * "com.meteor.kikoeruflutter/flac_encoder":
 *  - encodeFlac(input, output, compressionLevel, threads) -> result code
 *    (0 = success, 1 = unsupported input/fallback to ffmpeg, other = error)
 *  - verifyFlac(path) -> result code
 *    (0 = valid, 1 = not a native FLAC stream, 2 = decode/MD5 failure)
 */
object FlacEncoder {
    private const val TAG = "ZakoFlac"
    private const val CHANNEL = "com.meteor.kikoeruflutter/flac_encoder"
    private val workers = Executors.newFixedThreadPool(2)
    private val mainHandler = Handler(Looper.getMainLooper())

    private val nativeLoaded: Boolean by lazy {
        try {
            System.loadLibrary("flac_encoder")
            true
        } catch (t: Throwable) {
            Log.e(TAG, "Failed to load libflac_encoder", t)
            false
        }
    }

    private external fun nativeEncodeWavToFlac(
        inputPath: String,
        outputPath: String,
        compressionLevel: Int,
        threads: Int,
    ): Int

    private external fun nativeVerifyFlac(path: String): Int

    fun initialize(messenger: BinaryMessenger) {
        val channel = MethodChannel(messenger, CHANNEL)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "encodeFlac" -> {
                    val input = call.argument<String>("input")
                    val output = call.argument<String>("output")
                    val level = call.argument<Int>("compressionLevel") ?: 5
                    val threads = call.argument<Int>("threads") ?: 1
                    if (input.isNullOrEmpty() || output.isNullOrEmpty()) {
                        result.error("invalid_args", "input and output are required", null)
                        return@setMethodCallHandler
                    }
                    workers.execute {
                        val code = if (!nativeLoaded) {
                            -98
                        } else {
                            try {
                                nativeEncodeWavToFlac(input, output, level, threads)
                            } catch (t: Throwable) {
                                Log.e(TAG, "nativeEncodeWavToFlac failed", t)
                                -99
                            }
                        }
                        mainHandler.post {
                            try {
                                result.success(code)
                            } catch (_: Throwable) {
                                // Activity may have gone away while encoding.
                            }
                        }
                    }
                }
                "verifyFlac" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.error("invalid_args", "path is required", null)
                        return@setMethodCallHandler
                    }
                    workers.execute {
                        val code = if (!nativeLoaded) {
                            -98
                        } else {
                            try {
                                nativeVerifyFlac(path)
                            } catch (t: Throwable) {
                                Log.e(TAG, "nativeVerifyFlac failed", t)
                                -99
                            }
                        }
                        mainHandler.post {
                            try {
                                result.success(code)
                            } catch (_: Throwable) {
                                // Activity may have gone away while verifying.
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
}
