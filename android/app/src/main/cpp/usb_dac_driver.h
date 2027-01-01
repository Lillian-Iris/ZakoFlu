#ifndef ZAKOFLU_USB_DAC_DRIVER_H
#define ZAKOFLU_USB_DAC_DRIVER_H

#include <jni.h>
#include <cstdint>
#include <cstddef>
#include <string>

/**
 * Bit-perfect USB Audio Class DAC output via libusb.
 *
 * Transport: libusb 1.0.30 (vendored) wrapped around the Android
 * UsbDeviceConnection file descriptor. No root required.
 *
 * Threading:
 *  - ExoPlayer playback thread -> nativeWrite() -> lock-free ring buffer
 *  - libusb event thread (native) -> iso transfer callbacks -> refill from ring
 *
 * JNI methods are exposed on com.meteor.kikoeruflutter.UsbDacNative.
 */
class UsbDacDriver {
public:
    UsbDacDriver();
    ~UsbDacDriver();

    UsbDacDriver(const UsbDacDriver&) = delete;
    UsbDacDriver& operator=(const UsbDacDriver&) = delete;

    /** Open libusb on an Android USB device fd and resolve the audio streaming interface. */
    bool openDevice(int fd);

    /** Configure source format and start (or restart) the isochronous stream. */
    bool start(int sampleRate, int channels, int sourceBits, bool sourceFloat);

    bool isStarted() const;

    /** Pause/resume: while paused, silence is streamed so the DAC keeps its clock. */
    void setPaused(bool paused);

    /** Digital volume applied to PCM before it is sent to the DAC (0..1). */
    void setVolume(float volume);

    /** Stop streaming transfers (keeps the device handle open for the next start). */
    void stop();

    /** Drop buffered PCM (seek/flush/track change). */
    void flush();

    /** Write PCM bytes from ExoPlayer; returns bytes consumed or negative on error. */
    int write(const uint8_t* data, int length);

    /** Stop streaming and release the libusb handle/context (keeps the object usable for re-open). */
    void close();

    /** Human-readable status for logs / UI. */
    std::string status() const;

    bool hasFatalError() const;

    /** Frames (per channel) consumed by the USB host controller so far. */
    uint64_t framesWritten() const;

private:
    struct Impl;
    Impl* impl_;
};

#endif // ZAKOFLU_USB_DAC_DRIVER_H
