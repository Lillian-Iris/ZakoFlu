package com.meteor.kikoeruflutter

import java.nio.ByteBuffer

/**
 * JNI bridge to the native libusb-based USB Audio Class driver.
 * Native library: libusb 1.0.30 (vendored) + usb_dac_driver.cpp.
 */
class UsbDacNative {
    init {
        System.loadLibrary("usb_dac_driver")
    }

    external fun nativeCreate(): Long
    external fun nativeOpen(ptr: Long, fd: Int): Boolean
    external fun nativeStart(
        ptr: Long,
        sampleRate: Int,
        channels: Int,
        bits: Int,
        isFloat: Boolean,
    ): Boolean

    external fun nativeSetPaused(ptr: Long, paused: Boolean)
    external fun nativeSetVolume(ptr: Long, volume: Float)
    external fun nativeFlush(ptr: Long)
    external fun nativeWrite(ptr: Long, buffer: ByteBuffer, length: Int): Int
    external fun nativeStop(ptr: Long)
    external fun nativeClose(ptr: Long)
    external fun nativeDestroy(ptr: Long)
    external fun nativeStatus(ptr: Long): String
    external fun nativeHasFatalError(ptr: Long): Boolean
    external fun nativeGetFramesWritten(ptr: Long): Long
}
