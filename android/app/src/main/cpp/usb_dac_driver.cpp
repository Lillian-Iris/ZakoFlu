#include "usb_dac_driver.h"

#include <libusb.h>
#include <android/log.h>

#include <pthread.h>
#include <sys/time.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <iomanip>
#include <memory>
#include <mutex>
#include <sstream>
#include <thread>
#include <vector>

#define TAG "ZakoUsbDac"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)

namespace {

constexpr int kPacketsPerUrb = 8;
constexpr int kHighSpeedUrbs = 24;   // 24 * 8 * 125us = 24ms of buffering
constexpr int kFullSpeedUrbs = 4;    // 4 * 8 * 1ms   = 32ms of buffering
constexpr size_t kRingSize = 1u << 22; // 4 MiB (~0.65s of 768k/32-bit stereo)
constexpr int kEventTimeoutUs = 50000;

inline uint16_t rd16(const uint8_t* p) { return uint16_t(p[0]) | (uint16_t(p[1]) << 8); }

} // namespace

struct UsbDacDriver::Impl {
    // ── libusb ──
    libusb_context* ctx = nullptr;
    libusb_device_handle* handle = nullptr;
    int fd = -1;
    int vendorId = 0;
    int productId = 0;
    bool highSpeed = true;

    // ── resolved USB audio endpoint ──
    int acInterface = -1;
    int streamInterface = -1;
    int claimedAcInterface = -1;
    int claimedStreamInterface = -1;
    int altSetting = -1;
    int epOut = 0;
    int maxPacketSize = 0;
    int dacBits = 16;
    int dacSubslotBytes = 2;
    int dacChannels = 2;
    int uacVersion = 1;
    int clockId = -1;
    int packetsPerSecond = 8000;

    // ── UAC2 asynchronous feedback endpoint ──
    int epFeedback = 0;
    int fbPacketSize = 0;
    int fbIntervalMicroframes = 0;
    std::atomic<bool> hasFeedback{false};
    libusb_transfer* fbTransfer = nullptr;
    std::vector<uint8_t> fbBuffer;
    std::atomic<bool> fbActive{false};
    std::atomic<double> deviceRateHz{48000.0};
    std::atomic<uint64_t> feedbackPackets{0};
    std::atomic<uint64_t> feedbackErrors{0};
    // Only touched on the libusb event thread (and before it starts).
    double packetPhase = 0.0;

    // ── source format ──
    int sampleRate = 48000;
    int srcChannels = 2;
    int srcBits = 16;
    bool srcFloat = false;
    std::atomic<float> volume{1.0f};

    // ── ring buffer (producer: ExoPlayer thread, consumer: USB event thread) ──
    std::vector<uint8_t> ring;
    size_t ringRead = 0;
    size_t ringWrite = 0;
    std::mutex ringMutex;
    std::condition_variable ringSpaceCv;
    std::condition_variable ringDataCv;

    // ── streaming state ──
    struct Transfer {
        libusb_transfer* transfer = nullptr;
        std::vector<uint8_t> buffer;
        std::atomic<bool> active{false};
    };
    std::vector<std::unique_ptr<Transfer>> transfers;
    std::thread eventThread;
    std::atomic<bool> streaming{false};
    std::atomic<bool> paused{false};
    std::atomic<bool> fatal{false};
    std::atomic<bool> stopRequested{false};
    std::atomic<int> activeTransfers{0};
    std::mutex stateMutex;

    // ── stats ──
    std::atomic<uint64_t> packetIndex{0};
    std::atomic<uint64_t> framesWritten{0};
    std::atomic<uint64_t> underruns{0};
    std::atomic<int64_t> lastUnderrunLogMs{0};
    // Only start counting underruns after PCM data has actually been queued
    // since the last stream start / flush. The initial URB priming (and the
    // silence right after a flush) is expected and not an underrun.
    std::atomic<bool> dataSeen{false};
    std::atomic<uint64_t> transferErrors{0};

    // scratch buffer used only by the producer (write)
    std::vector<uint8_t> scratch;

    Impl() : ring(kRingSize) {
        for (auto& c : transfers) { (void)c; }
    }

    ~Impl() { closeLocked(); }

    // ──────────────────────────────────────────────
    // Ring buffer helpers
    // ──────────────────────────────────────────────

    size_t ringUsed() const {
        // called with ringMutex held
        return ringWrite - ringRead;
    }

    size_t ringReadBytes(uint8_t* dst, size_t count) {
        std::lock_guard<std::mutex> lk(ringMutex);
        size_t used = ringWrite - ringRead;
        size_t n = std::min(used, count);
        size_t pos = ringRead & (kRingSize - 1);
        size_t first = std::min(n, kRingSize - pos);
        if (first > 0) std::memcpy(dst, ring.data() + pos, first);
        if (n > first) std::memcpy(dst + first, ring.data(), n - first);
        ringRead += n;
        if (n > 0) ringSpaceCv.notify_all();
        return n;
    }

    size_t ringWriteBytes(const uint8_t* src, size_t count) {
        // caller holds ringMutex
        size_t used = ringWrite - ringRead;
        size_t freeSpace = kRingSize - used;
        size_t n = std::min(freeSpace, count);
        size_t pos = ringWrite & (kRingSize - 1);
        size_t first = std::min(n, kRingSize - pos);
        if (first > 0) std::memcpy(ring.data() + pos, src, first);
        if (n > first) std::memcpy(ring.data(), src + first, n - first);
        ringWrite += n;
        if (n > 0) ringDataCv.notify_all();
        return n;
    }

    void clearRingLocked() {
        std::lock_guard<std::mutex> lk(ringMutex);
        ringRead = 0;
        ringWrite = 0;
        ringSpaceCv.notify_all();
    }

    // ──────────────────────────────────────────────
    // Descriptor parsing
    // ──────────────────────────────────────────────

    struct AltCandidate {
        int interfaceNumber = -1;
        int altSetting = -1;
        int epOut = 0;
        int maxPacket = 0;
        int bits = 0;
        int subslot = 0;
        int channels = 0;
        int epFeedback = 0;
        int fbPacket = 0;
        int fbInterval = 0;
    };

    static void parseAcExtra(const uint8_t* extra, int length, int& version, int& clock) {
        int i = 0;
        while (i + 2 <= length) {
            int len = extra[i];
            if (len < 2 || i + len > length) break;
            uint8_t type = extra[i + 1];
            uint8_t subtype = len >= 3 ? extra[i + 2] : 0;
            if (type == 0x24) {
                if (subtype == 0x01 && len >= 4) {
                    // Header: bcdADC at offset 2 (LE)
                    int bcd = extra[i + 2] | (len >= 5 ? (extra[i + 3] << 8) : 0);
                    // Note: offset 2 is subtype, bcdADC occupies offsets 2..3 after bLength/type?
                    // Real layout: [0]=bLength [1]=0x24 [2]=subtype(0x01) [3..4]=bcdADC.
                    if (len >= 5) bcd = extra[i + 3] | (extra[i + 4] << 8);
                    if (bcd >= 0x0200) version = 2;
                } else if (subtype == 0x0A && len >= 4) {
                    // UAC2 CLOCK_SOURCE: bClockID at offset 3
                    clock = extra[i + 3];
                }
            }
            i += len;
        }
    }

    static void parseAsExtra(const uint8_t* extra, int length, int uacVersion,
                             int& bits, int& subslot, int& channels) {
        int i = 0;
        while (i + 2 <= length) {
            int len = extra[i];
            if (len < 2 || i + len > length) break;
            uint8_t type = extra[i + 1];
            uint8_t subtype = len >= 3 ? extra[i + 2] : 0;
            if (type == 0x24) {
                if (subtype == 0x01) { // AS_GENERAL
                    if (uacVersion >= 2 && len >= 11) {
                        int ch = extra[i + 10];
                        if (ch > 0 && ch <= 8) channels = ch;
                    }
                } else if (subtype == 0x02) { // FORMAT_TYPE
                    if (uacVersion >= 2) {
                        if (len >= 6) {
                            subslot = extra[i + 4];
                            bits = extra[i + 5];
                        }
                    } else {
                        if (len >= 7) {
                            channels = extra[i + 4];
                            subslot = extra[i + 5];
                            bits = extra[i + 6];
                        }
                    }
                    if (subslot <= 0) subslot = (bits + 7) / 8;
                }
            }
            i += len;
        }
    }

    bool resolveAltSetting() {
        if (!handle) return false;
        libusb_device* dev = libusb_get_device(handle);
        if (!dev) return false;

        libusb_config_descriptor* config = nullptr;
        int ret = libusb_get_active_config_descriptor(dev, &config);
        if (ret != LIBUSB_SUCCESS || !config) {
            ret = libusb_get_config_descriptor(dev, 0, &config);
            if (ret != LIBUSB_SUCCESS || !config) {
                LOGE("get config descriptor failed: %s", libusb_error_name(ret));
                return false;
            }
        }

        int uacVer = 1;
        int clock = -1;
        int foundAc = -1;

        // Pass 1: AudioControl info
        for (int i = 0; i < config->bNumInterfaces; i++) {
            const libusb_interface& iface = config->interface[i];
            for (int a = 0; a < iface.num_altsetting; a++) {
                const libusb_interface_descriptor& alt = iface.altsetting[a];
                if (alt.bInterfaceClass == 1 && alt.bInterfaceSubClass == 1) {
                    foundAc = alt.bInterfaceNumber;
                    if (alt.extra && alt.extra_length > 0) {
                        parseAcExtra(alt.extra, alt.extra_length, uacVer, clock);
                    }
                }
            }
        }

        AltCandidate best;
        int bestScore = -1;

        // Pass 2: pick audio streaming alt setting matching source format
        for (int i = 0; i < config->bNumInterfaces; i++) {
            const libusb_interface& iface = config->interface[i];
            for (int a = 0; a < iface.num_altsetting; a++) {
                const libusb_interface_descriptor& alt = iface.altsetting[a];
                if (alt.bInterfaceClass != 1 || alt.bInterfaceSubClass != 2) continue;
                if (alt.bAlternateSetting <= 0) continue;

                const libusb_endpoint_descriptor* isoOut = nullptr;
                const libusb_endpoint_descriptor* isoIn = nullptr;
                for (int e = 0; e < alt.bNumEndpoints; e++) {
                    const libusb_endpoint_descriptor& ep = alt.endpoint[e];
                    bool isOut = (ep.bEndpointAddress & LIBUSB_ENDPOINT_DIR_MASK) == LIBUSB_ENDPOINT_OUT;
                    bool isIso = (ep.bmAttributes & LIBUSB_TRANSFER_TYPE_MASK) ==
                                 LIBUSB_ENDPOINT_TRANSFER_TYPE_ISOCHRONOUS;
                    if (isOut && isIso && !isoOut) { isoOut = &ep; }
                    if (!isOut && isIso && !isoIn) { isoIn = &ep; }
                }
                if (!isoOut) continue;

                int bits = 0, subslot = 0, channels = 0;
                if (alt.extra && alt.extra_length > 0) {
                    parseAsExtra(alt.extra, alt.extra_length, uacVer, bits, subslot, channels);
                }
                if (bits <= 0) {
                    // Fallback: derive from max packet size for 1ms packets
                    int pkt = isoOut->wMaxPacketSize & 0x7FF;
                    int chGuess = channels > 0 ? channels : 2;
                    if (pkt > 0) {
                        bits = 16;
                        subslot = 2;
                        // Heuristic: compare against common bit depths
                        int perMs = std::max(1, sampleRate / 1000);
                        int b16 = chGuess * 2 * perMs;
                        int b24 = chGuess * 3 * perMs;
                        int b32 = chGuess * 4 * perMs;
                        int d16 = std::abs(pkt - b16);
                        int d24 = std::abs(pkt - b24);
                        int d32 = std::abs(pkt - b32);
                        if (d24 <= d16 && d24 <= d32) { bits = 24; subslot = 3; }
                        else if (d32 < d24 && d32 <= d16) { bits = 32; subslot = 4; }
                    }
                }
                if (subslot <= 0) subslot = std::max(1, (bits + 7) / 8);
                if (channels <= 0) channels = srcChannels;
                // Only mono/stereo is handled by the PCM converter.
                if (channels > 2) continue;

                int score = 0;
                if (bits == srcBits) score += 100;
                else score -= std::abs(bits - srcBits);
                if (channels == srcChannels) score += 50;
                else if (srcChannels == 1 && channels == 2) score += 40;
                else if (srcChannels == 2 && channels == 1) score += 10;
                // Slight preference for lower alt index on ties
                score -= alt.bAlternateSetting;

                if (score > bestScore) {
                    bestScore = score;
                    best.interfaceNumber = alt.bInterfaceNumber;
                    best.altSetting = alt.bAlternateSetting;
                    best.epOut = isoOut->bEndpointAddress;
                    best.maxPacket = isoOut->wMaxPacketSize & 0x7FF;
                    best.bits = bits;
                    best.subslot = subslot;
                    best.channels = channels;
                    if (isoIn && isoIn->wMaxPacketSize >= 3 && isoIn->wMaxPacketSize <= 8) {
                        best.epFeedback = isoIn->bEndpointAddress;
                        best.fbPacket = isoIn->wMaxPacketSize;
                        best.fbInterval = isoIn->bInterval;
                    }
                }
            }
        }

        libusb_free_config_descriptor(config);

        if (best.interfaceNumber < 0) {
            LOGE("No USB audio streaming interface with isochronous OUT endpoint found");
            return false;
        }

        uacVersion = uacVer;
        clockId = clock;
        acInterface = foundAc;
        streamInterface = best.interfaceNumber;
        altSetting = best.altSetting;
        epOut = best.epOut;
        maxPacketSize = best.maxPacket;
        dacBits = best.bits;
        dacSubslotBytes = best.subslot;
        dacChannels = best.channels;
        epFeedback = best.epFeedback;
        fbPacketSize = best.fbPacket;
        fbIntervalMicroframes = best.fbInterval;

        if (acInterface < 0) acInterface = streamInterface;
        return true;
    }

    // ──────────────────────────────────────────────
    // UAC control requests
    // ──────────────────────────────────────────────

    bool setAlt(int alt) {
        int ret = libusb_set_interface_alt_setting(handle, streamInterface, alt);
        if (ret != LIBUSB_SUCCESS) {
            LOGW("setAlt(%d) iface=%d failed: %s", alt, streamInterface, libusb_error_name(ret));
            return false;
        }
        return true;
    }

    bool setSampleRate(int rate) {
        if (!handle) return false;
        unsigned char data[4] = {
            static_cast<unsigned char>(rate & 0xFF),
            static_cast<unsigned char>((rate >> 8) & 0xFF),
            static_cast<unsigned char>((rate >> 16) & 0xFF),
            static_cast<unsigned char>((rate >> 24) & 0xFF)
        };

        if (uacVersion >= 2) {
            int clk = clockId > 0 ? clockId : 1;
            uint16_t wIndex = static_cast<uint16_t>((clk << 8) | (acInterface & 0xFF));
            int ret = libusb_control_transfer(
                handle, 0x21 /*host->dev class iface*/, 0x01 /*CS_CUR*/,
                0x0100 /*SAM_FREQ_CONTROL, CN=0*/, wIndex, data, 4, 1000);
            if (ret >= 0) {
                LOGI("sample rate set to %d Hz (UAC2, clock=%d, ac=%d)", rate, clk, acInterface);
                return true;
            }
            LOGW("UAC2 SET_CUR failed: %s (clock=%d, ac=%d)", libusb_error_name(ret), clk, acInterface);
            // Some DACs accept UAC2 SET_CUR on the streaming interface index.
            ret = libusb_control_transfer(
                handle, 0x21, 0x01, 0x0100,
                static_cast<uint16_t>((clk << 8) | (streamInterface & 0xFF)), data, 4, 1000);
            if (ret >= 0) return true;
        }

        // UAC1: endpoint recipient, 3-byte sample rate
        int ret = libusb_control_transfer(
            handle, 0x22 /*host->dev class endpoint*/, 0x01 /*SET_CUR*/,
            0x0100 /*SAMPLING_FREQ_CONTROL*/, static_cast<uint16_t>(epOut), data, 3, 1000);
        if (ret >= 0) {
            LOGI("sample rate set to %d Hz (UAC1, ep=0x%02x)", rate, epOut);
            return true;
        }
        LOGW("UAC1 SET_CUR failed: %s (ep=0x%02x) — continuing without explicit rate",
             libusb_error_name(ret), epOut);
        return false;
    }

    // ──────────────────────────────────────────────
    // PCM conversion
    // ──────────────────────────────────────────────

    inline int32_t sampleToS32(const uint8_t* p) const {
        if (srcFloat) {
            float f;
            std::memcpy(&f, p, 4);
            if (f > 1.0f) f = 1.0f;
            if (f < -1.0f) f = -1.0f;
            double d = static_cast<double>(f) * 2147483648.0;
            if (d > 2147483647.0) d = 2147483647.0;
            if (d < -2147483648.0) d = -2147483648.0;
            return static_cast<int32_t>(d);
        }
        switch (srcBits) {
            case 16: {
                int16_t v;
                std::memcpy(&v, p, 2);
                return static_cast<int32_t>(v) << 16;
            }
            case 24: {
                int32_t v = static_cast<int32_t>(p[0]) |
                            (static_cast<int32_t>(p[1]) << 8) |
                            (static_cast<int32_t>(p[2]) << 16);
                if (v & 0x800000) v |= ~0xFFFFFF;
                return v << 8;
            }
            case 32: {
                int32_t v;
                std::memcpy(&v, p, 4);
                return v;
            }
            default: {
                return 0;
            }
        }
    }

    inline void writeDacSample(uint8_t* dst, int32_t s32) const {
        if (dacSubslotBytes == 2 || dacBits <= 16) {
            int64_t v = (static_cast<int64_t>(s32) + 0x8000) >> 16;
            if (v > 32767) v = 32767;
            if (v < -32768) v = -32768;
            int16_t out = static_cast<int16_t>(v);
            std::memcpy(dst, &out, 2);
        } else if (dacSubslotBytes == 3) {
            int64_t v = (static_cast<int64_t>(s32) + 0x80) >> 8;
            if (v > 8388607) v = 8388607;
            if (v < -8388608) v = -8388608;
            int32_t out = static_cast<int32_t>(v);
            dst[0] = static_cast<uint8_t>(out & 0xFF);
            dst[1] = static_cast<uint8_t>((out >> 8) & 0xFF);
            dst[2] = static_cast<uint8_t>((out >> 16) & 0xFF);
        } else {
            int32_t out = s32;
            std::memcpy(dst, &out, 4);
        }
    }

    inline int32_t applyDigitalVolume(int32_t sample) const {
        const float v = volume.load(std::memory_order_relaxed);
        if (v >= 0.9999f) return sample;
        if (v <= 0.0001f) return 0;
        double scaled = static_cast<double>(sample) * static_cast<double>(v);
        if (scaled > 2147483647.0) scaled = 2147483647.0;
        if (scaled < -2147483648.0) scaled = -2147483648.0;
        return static_cast<int32_t>(scaled);
    }

    size_t convertPcm(const uint8_t* src, size_t srcBytes) {
        const int srcBytesPerSample = srcFloat ? 4 : (srcBits + 7) / 8;
        const int srcFrameBytes = std::max(1, srcBytesPerSample * srcChannels);
        const int outFrameBytes = dacSubslotBytes * dacChannels;
        const size_t frames = srcBytes / static_cast<size_t>(srcFrameBytes);

        const bool unityVolume = volume.load(std::memory_order_relaxed) >= 0.9999f;
        const bool directCopy = unityVolume && !srcFloat && srcBits == dacBits &&
                                srcChannels == dacChannels &&
                                srcBytesPerSample == dacSubslotBytes;

        const size_t outBytes = frames * static_cast<size_t>(outFrameBytes);
        scratch.resize(outBytes);
        if (outBytes == 0) return 0;

        if (directCopy) {
            std::memcpy(scratch.data(), src, outBytes);
            return outBytes;
        }

        uint8_t* out = scratch.data();
        for (size_t f = 0; f < frames; f++) {
            const uint8_t* frame = src + f * static_cast<size_t>(srcFrameBytes);
            int32_t ch[2] = {0, 0};
            if (srcChannels >= 2) {
                ch[0] = applyDigitalVolume(sampleToS32(frame));
                ch[1] = applyDigitalVolume(sampleToS32(frame + srcBytesPerSample));
            } else {
                ch[0] = applyDigitalVolume(sampleToS32(frame));
                ch[1] = ch[0];
            }
            if (dacChannels == 1) {
                int32_t v = ch[0];
                if (srcChannels >= 2) {
                    v = static_cast<int32_t>((static_cast<int64_t>(ch[0]) + ch[1]) / 2);
                }
                writeDacSample(out + f * outFrameBytes, v);
            } else {
                writeDacSample(out + f * outFrameBytes, ch[0]);
                writeDacSample(out + f * outFrameBytes + dacSubslotBytes, ch[1]);
                for (int c = 2; c < dacChannels; c++) {
                    std::memset(out + f * outFrameBytes + c * dacSubslotBytes, 0, dacSubslotBytes);
                }
            }
        }
        return outBytes;
    }

    // ──────────────────────────────────────────────
    // Isochronous streaming
    // ──────────────────────────────────────────────

    size_t maxPacketBytes() const {
        if (maxPacketSize > 0) return static_cast<size_t>(maxPacketSize);
        const uint64_t pps = static_cast<uint64_t>(std::max(1, packetsPerSecond));
        size_t maxFramesPerPacket = static_cast<size_t>((sampleRate + pps - 1) / pps) + 1;
        return maxFramesPerPacket * dacSubslotBytes * dacChannels + 8;
    }

    void fillTransfer(Transfer* tc) {
        if (!tc || !tc->transfer) return;
        libusb_transfer* t = tc->transfer;
        uint8_t* buf = t->buffer;
        size_t total = 0;

        const bool silenceOnly = paused.load(std::memory_order_relaxed) || !streaming.load(std::memory_order_relaxed);
        size_t packetBytes[kPacketsPerUrb];

        const int outFrameBytes = std::max(1, dacSubslotBytes * dacChannels);
        const size_t maxFrames = std::max<size_t>(1, maxPacketBytes() / static_cast<size_t>(outFrameBytes));
        const double nominal = static_cast<double>(std::max(1, sampleRate));
        const double maxRate = std::min(nominal * 1.5,
            static_cast<double>(maxFrames) * static_cast<double>(std::max(1, packetsPerSecond)));
        double rate = deviceRateHz.load(std::memory_order_relaxed);
        if (!(rate > nominal * 0.5) || rate > maxRate) {
            rate = std::clamp(nominal, nominal * 0.5, maxRate);
        }
        const double step = rate / static_cast<double>(std::max(1, packetsPerSecond));

        for (int i = 0; i < kPacketsPerUrb; i++) {
            packetIndex.fetch_add(1, std::memory_order_relaxed);
            packetPhase += step;
            size_t frames = static_cast<size_t>(std::floor(packetPhase));
            packetPhase -= static_cast<double>(frames);
            if (frames > maxFrames) frames = maxFrames;
            const size_t pb = frames * static_cast<size_t>(outFrameBytes);
            packetBytes[i] = pb;
            total += pb;
        }

        // Defensive: buffer must hold total bytes
        if (total > tc->buffer.size()) total = tc->buffer.size();

        if (silenceOnly) {
            std::memset(buf, 0, total);
        } else {
            size_t got = ringReadBytes(buf, total);
            if (got < total) {
                std::memset(buf + got, 0, total - got);
                if (dataSeen.load(std::memory_order_relaxed)) {
                    const uint64_t totalUnderruns =
                        underruns.fetch_add(1, std::memory_order_relaxed) + 1;
                    const int64_t nowMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                        std::chrono::steady_clock::now().time_since_epoch()).count();
                    int64_t lastMs = lastUnderrunLogMs.load(std::memory_order_relaxed);
                    if (nowMs - lastMs >= 1000 &&
                        lastUnderrunLogMs.compare_exchange_strong(
                            lastMs, nowMs, std::memory_order_relaxed)) {
                        LOGW("underrun #%llu: buffered=%zu need=%zu short=%zu "
                             "frames=%llu rate=%.0f src=%dHz/%dbit/%dch",
                             static_cast<unsigned long long>(totalUnderruns),
                             got, total, total - got,
                             static_cast<unsigned long long>(framesWritten.load()),
                             rate, sampleRate, srcBits, srcChannels);
                    }
                }
            }
            // Track frames written (output frame bytes)
            size_t frameBytes = static_cast<size_t>(outFrameBytes);
            if (frameBytes > 0) framesWritten.fetch_add(got / frameBytes, std::memory_order_relaxed);
        }

        size_t offset = 0;
        for (int i = 0; i < kPacketsPerUrb; i++) {
            size_t pb = packetBytes[i];
            if (offset + pb > total) pb = total - offset;
            t->iso_packet_desc[i].length = static_cast<unsigned int>(pb);
            t->iso_packet_desc[i].actual_length = 0;
            t->iso_packet_desc[i].status = LIBUSB_TRANSFER_COMPLETED;
            offset += pb;
        }
        t->length = static_cast<int>(offset);
    }

    // UAC2 async feedback: full speed reports 10.14 samples per 1 ms frame,
    // high speed reports 16.16 samples per 125 us microframe. Every value is
    // normalized to an average sample rate and smoothed before it drives the
    // per-packet frame count above.
    void handleFeedback(const uint8_t* data, int len) {
        if (!data || len < (uacVersion >= 2 ? 4 : 3)) {
            feedbackErrors.fetch_add(1, std::memory_order_relaxed);
            return;
        }
        double reported;
        if (uacVersion >= 2) {
            uint32_t raw = static_cast<uint32_t>(data[0]) |
                           (static_cast<uint32_t>(data[1]) << 8) |
                           (static_cast<uint32_t>(data[2]) << 16) |
                           (static_cast<uint32_t>(data[3]) << 24);
            reported = static_cast<double>(raw) / 65536.0
                       * static_cast<double>(packetsPerSecond);
        } else {
            uint32_t raw = static_cast<uint32_t>(data[0]) |
                           (static_cast<uint32_t>(data[1]) << 8) |
                           (static_cast<uint32_t>(data[2]) << 16);
            reported = static_cast<double>(raw) / 16384.0
                       * static_cast<double>(packetsPerSecond);
        }
        const double nominal = static_cast<double>(std::max(1, sampleRate));
        if (!(reported >= nominal * 0.5 && reported <= nominal * 1.5)) {
            feedbackErrors.fetch_add(1, std::memory_order_relaxed);
            return;
        }
        double prev = deviceRateHz.load(std::memory_order_relaxed);
        if (!(prev >= nominal * 0.5 && prev <= nominal * 1.5)) prev = nominal;
        deviceRateHz.store(prev + 0.1 * (reported - prev), std::memory_order_relaxed);
        feedbackPackets.fetch_add(1, std::memory_order_relaxed);
    }

    static void LIBUSB_CALL fbCallback(libusb_transfer* t) {
        if (!t) return;
        auto* self = static_cast<Impl*>(t->user_data);
        if (!self) return;
        if (t->status == LIBUSB_TRANSFER_COMPLETED) {
            const int len = t->iso_packet_desc[0].actual_length;
            self->handleFeedback(t->buffer, len);
        } else if (t->status != LIBUSB_TRANSFER_CANCELLED) {
            self->feedbackErrors.fetch_add(1, std::memory_order_relaxed);
            LOGW("feedback transfer status=%d — resubmitting", static_cast<int>(t->status));
        }
        if (self->streaming.load(std::memory_order_acquire) &&
            self->fbActive.load(std::memory_order_relaxed)) {
            int ret = libusb_submit_transfer(t);
            if (ret == LIBUSB_SUCCESS) return;
            LOGW("resubmit feedback failed: %s", libusb_error_name(ret));
            self->feedbackErrors.fetch_add(1, std::memory_order_relaxed);
        }
        self->fbActive.store(false, std::memory_order_release);
        self->activeTransfers.fetch_sub(1, std::memory_order_relaxed);
    }

    static void LIBUSB_CALL isoCallback(libusb_transfer* t) {
        if (!t) return;
        auto* self = static_cast<Impl*>(t->user_data);
        if (!self) return;
        if (!self->streaming.load(std::memory_order_acquire)) {
            self->activeTransfers.fetch_sub(1, std::memory_order_relaxed);
            return;
        }

        if (t->status != LIBUSB_TRANSFER_COMPLETED) {
            self->transferErrors.fetch_add(1, std::memory_order_relaxed);
            if (t->status == LIBUSB_TRANSFER_NO_DEVICE ||
                t->status == LIBUSB_TRANSFER_CANCELLED) {
                LOGW("iso transfer status=%d — stopping stream", static_cast<int>(t->status));
                self->fatal.store(true, std::memory_order_release);
                self->streaming.store(false, std::memory_order_release);
                self->activeTransfers.fetch_sub(1, std::memory_order_relaxed);
                return;
            }
            LOGW("iso transfer error status=%d — resubmitting", static_cast<int>(t->status));
        }

        // Find our Transfer wrapper via buffer pointer
        Transfer* wrapper = nullptr;
        for (auto& ptr : self->transfers) {
            if (ptr->transfer == t) { wrapper = ptr.get(); break; }
        }
        if (!wrapper) return;

        self->fillTransfer(wrapper);
        int ret = libusb_submit_transfer(t);
        if (ret != 0) {
            LOGW("resubmit iso failed: %s", libusb_error_name(ret));
            wrapper->active.store(false, std::memory_order_relaxed);
            self->transferErrors.fetch_add(1, std::memory_order_relaxed);
            self->activeTransfers.fetch_sub(1, std::memory_order_relaxed);
            if (ret == LIBUSB_ERROR_NO_DEVICE) {
                self->fatal.store(true, std::memory_order_release);
                self->streaming.store(false, std::memory_order_release);
            }
        }
    }

    void eventLoop() {
        pthread_setname_np(pthread_self(), "zako_usb_evt");
        while (!stopRequested.load(std::memory_order_acquire) ||
               activeTransfers.load(std::memory_order_acquire) > 0) {
            timeval tv{0, kEventTimeoutUs};
            int ret = libusb_handle_events_timeout_completed(ctx, &tv, nullptr);
            if (ret != LIBUSB_SUCCESS && ret != LIBUSB_ERROR_INTERRUPTED) {
                if (!stopRequested.load()) {
                    LOGE("libusb_handle_events error: %s", libusb_error_name(ret));
                    transferErrors.fetch_add(1, std::memory_order_relaxed);
                    if (ret == LIBUSB_ERROR_NO_DEVICE) {
                        fatal.store(true, std::memory_order_release);
                        streaming.store(false, std::memory_order_release);
                    }
                }
            }
        }
    }

    void freeTransfersLocked() {
        for (auto& tc : transfers) {
            if (tc && tc->transfer) {
                if (tc->active.load()) {
                    libusb_cancel_transfer(tc->transfer);
                }
            }
        }
        if (eventThread.joinable()) {
            eventThread.join();
        }
        for (auto& tc : transfers) {
            if (tc && tc->transfer) {
                libusb_free_transfer(tc->transfer);
                tc->transfer = nullptr;
            }
        }
        transfers.clear();
        activeTransfers.store(0);
    }

    void stopStreamingLocked() {
        streaming.store(false, std::memory_order_release);
        stopRequested.store(true, std::memory_order_release);
        for (auto& tc : transfers) {
            if (tc && tc->transfer && tc->active.load()) {
                int ret = libusb_cancel_transfer(tc->transfer);
                if (ret != LIBUSB_SUCCESS && ret != LIBUSB_ERROR_NOT_FOUND) {
                    // Ignore; event loop timeout will clear state
                }
            }
        }
        if (fbTransfer && fbActive.load()) {
            int ret = libusb_cancel_transfer(fbTransfer);
            if (ret != LIBUSB_SUCCESS && ret != LIBUSB_ERROR_NOT_FOUND) {
                LOGW("cancel feedback transfer failed: %s", libusb_error_name(ret));
            }
        }
        if (eventThread.joinable()) {
            eventThread.join();
        }
        for (auto& tc : transfers) {
            if (tc && tc->transfer) {
                libusb_free_transfer(tc->transfer);
                tc->transfer = nullptr;
            }
        }
        transfers.clear();
        if (fbTransfer) {
            libusb_free_transfer(fbTransfer);
            fbTransfer = nullptr;
        }
        fbBuffer.clear();
        fbActive.store(false, std::memory_order_release);
        hasFeedback = false;
        activeTransfers.store(0);
        {
            std::lock_guard<std::mutex> lk(ringMutex);
            ringRead = 0;
            ringWrite = 0;
        }
        dataSeen.store(false, std::memory_order_relaxed);
        paused.store(false);
        ringSpaceCv.notify_all();
        ringDataCv.notify_all();
        if (handle) {
            // Release isochronous bandwidth while idle
            setAlt(0);
        }
    }

    bool startStreamingLocked() {
        if (!handle) return false;

        // Order matters: alt 0 -> SET_CUR -> alt N (many DACs reject SET_CUR while streaming)
        setAlt(0);
        const bool rateAccepted = setSampleRate(sampleRate);
        if (uacVersion >= 2 && !rateAccepted) {
            LOGE("UAC2 sample rate %d was rejected — refusing to stream", sampleRate);
            return false;
        }

        if (packetsPerSecond <= 0) packetsPerSecond = highSpeed ? 8000 : 1000;

        int ret = libusb_set_interface_alt_setting(handle, streamInterface, altSetting);
        if (ret != LIBUSB_SUCCESS) {
            LOGE("setAlt(%d) failed: %s", altSetting, libusb_error_name(ret));
            return false;
        }

        // Prepare ring and stats
        {
            std::lock_guard<std::mutex> lk(ringMutex);
            ringRead = 0;
            ringWrite = 0;
        }
        packetIndex.store(0);
        framesWritten.store(0);
        underruns.store(0);
        lastUnderrunLogMs.store(0, std::memory_order_relaxed);
        dataSeen.store(false, std::memory_order_relaxed);
        transferErrors.store(0);
        fatal.store(false);
        stopRequested.store(false);
        paused.store(false);
        deviceRateHz.store(static_cast<double>(std::max(1, sampleRate)),
                           std::memory_order_relaxed);
        packetPhase = 0.0;
        feedbackPackets.store(0);
        feedbackErrors.store(0);
        fbTransfer = nullptr;
        fbActive.store(false, std::memory_order_release);

        const int numUrbs = highSpeed ? kHighSpeedUrbs : kFullSpeedUrbs;
        const size_t maxPkt = maxPacketBytes();
        const size_t bufSize = maxPkt * kPacketsPerUrb;
        transfers.clear();
        activeTransfers.store(0);

        streaming.store(true, std::memory_order_release);

        for (int i = 0; i < numUrbs; i++) {
            auto tc = std::make_unique<Transfer>();
            tc->transfer = libusb_alloc_transfer(kPacketsPerUrb);
            if (!tc->transfer) {
                LOGE("libusb_alloc_transfer failed");
                streaming.store(false);
                freeTransfersLocked();
                return false;
            }
            tc->buffer.assign(bufSize, 0);
            libusb_fill_iso_transfer(
                tc->transfer, handle, static_cast<unsigned char>(epOut),
                tc->buffer.data(), static_cast<int>(bufSize), kPacketsPerUrb,
                &Impl::isoCallback, this, 0);
            fillTransfer(tc.get());
            transfers.push_back(std::move(tc));
        }

        // Submit all transfers; on failure, cancel and abort
        int submitted = 0;
        for (auto& tc : transfers) {
            int r = libusb_submit_transfer(tc->transfer);
            if (r != LIBUSB_SUCCESS) {
                LOGE("libusb_submit_transfer failed: %s", libusb_error_name(r));
                break;
            }
            tc->active.store(true, std::memory_order_relaxed);
            activeTransfers.fetch_add(1, std::memory_order_relaxed);
            submitted++;
        }
        if (submitted == 0) {
            streaming.store(false);
            stopRequested.store(true);
            freeTransfersLocked();
            setAlt(0);
            return false;
        }

        // Explicit asynchronous feedback (UAC2) tells us how fast the DAC is
        // actually consuming frames, so the host can track its clock instead
        // of drifting into underruns / ring-buffer overruns.
        if (epFeedback != 0 && fbPacketSize >= 3) {
            fbBuffer.assign(static_cast<size_t>(fbPacketSize), 0);
            fbTransfer = libusb_alloc_transfer(1);
            if (fbTransfer) {
                libusb_fill_iso_transfer(
                    fbTransfer, handle, static_cast<unsigned char>(epFeedback),
                    fbBuffer.data(), fbPacketSize, 1, &Impl::fbCallback, this, 0);
                fbTransfer->iso_packet_desc[0].length = static_cast<unsigned int>(fbPacketSize);
                int r = libusb_submit_transfer(fbTransfer);
                if (r == LIBUSB_SUCCESS) {
                    fbActive.store(true, std::memory_order_release);
                    activeTransfers.fetch_add(1, std::memory_order_relaxed);
                    hasFeedback = true;
                } else {
                    LOGW("feedback transfer submit failed: %s", libusb_error_name(r));
                    libusb_free_transfer(fbTransfer);
                    fbTransfer = nullptr;
                    hasFeedback = false;
                }
            } else {
                hasFeedback = false;
            }
        } else {
            hasFeedback = false;
        }

        eventThread = std::thread([this] { eventLoop(); });
        LOGI("USB DAC stream started: %d Hz, %d ch src, %d bit src%s -> alt=%d %d bit %d ch, "
             "ep=0x%02x, %d URBs x %d pkts @ %d pps, feedback=%s",
             sampleRate, srcChannels, srcBits, srcFloat ? " (float)" : "",
             altSetting, dacBits, dacChannels, epOut, numUrbs, kPacketsPerUrb, packetsPerSecond,
             hasFeedback.load() ? "yes" : "no");
        return true;
    }

    // ──────────────────────────────────────────────
    // Interface ownership
    // ──────────────────────────────────────────────

    // libusb is the single owner of the USB audio interface claims. Kotlin
    // only opens the UsbDeviceConnection and passes its fd. Claiming in Java
    // first makes libusb's auto-detach claim fail with EBUSY (the interface is
    // already owned by usbfs), which leaves libusb's claimed_interfaces bit
    // unset and makes every libusb_set_interface_alt_setting() fail with
    // LIBUSB_ERROR_NOT_FOUND.
    bool ensureInterfacesClaimed() {
        if (!handle) return false;

        // A format change may select a different streaming interface; drop
        // stale claims before claiming the newly resolved interfaces.
        if (claimedStreamInterface >= 0 && claimedStreamInterface != streamInterface) {
            int r = libusb_release_interface(handle, claimedStreamInterface);
            if (r != LIBUSB_SUCCESS) {
                LOGW("release_interface(stream=%d) failed: %s",
                     claimedStreamInterface, libusb_error_name(r));
            }
            claimedStreamInterface = -1;
        }
        if (claimedAcInterface >= 0 && claimedAcInterface != acInterface) {
            int r = libusb_release_interface(handle, claimedAcInterface);
            if (r != LIBUSB_SUCCESS) {
                LOGW("release_interface(ac=%d) failed: %s",
                     claimedAcInterface, libusb_error_name(r));
            }
            claimedAcInterface = -1;
        }

        // UAC2 sample-frequency control is an interface request addressed to
        // the AudioControl interface. Linux usbfs rejects it with EBUSY unless
        // this file descriptor also owns that interface.
        if (acInterface >= 0 && acInterface != streamInterface &&
            claimedAcInterface != acInterface) {
            int r = libusb_claim_interface(handle, acInterface);
            if (r == LIBUSB_SUCCESS) {
                claimedAcInterface = acInterface;
                LOGI("claimed AudioControl iface=%d", acInterface);
            } else if (uacVersion >= 2) {
                LOGE("claim_interface(ac=%d) failed: %s",
                     acInterface, libusb_error_name(r));
                return false;
            } else {
                LOGW("claim_interface(ac=%d) failed: %s; UAC1 may still work",
                     acInterface, libusb_error_name(r));
            }
        }

        if (claimedStreamInterface != streamInterface) {
            int r = libusb_claim_interface(handle, streamInterface);
            if (r != LIBUSB_SUCCESS) {
                LOGE("claim_interface(stream=%d) failed: %s",
                     streamInterface, libusb_error_name(r));
                return false;
            }
            claimedStreamInterface = streamInterface;
            LOGI("claimed AudioStreaming iface=%d", streamInterface);
        }
        return true;
    }

    void releaseClaimedInterfaces() {
        if (!handle) {
            claimedAcInterface = -1;
            claimedStreamInterface = -1;
            return;
        }
        // Release AudioControl first so the kernel audio driver can bind the
        // control interface before the streaming interface is handed back.
        if (claimedAcInterface >= 0) {
            int r = libusb_release_interface(handle, claimedAcInterface);
            if (r != LIBUSB_SUCCESS) {
                LOGW("release_interface(ac=%d) failed: %s",
                     claimedAcInterface, libusb_error_name(r));
            }
            claimedAcInterface = -1;
        }
        if (claimedStreamInterface >= 0) {
            int r = libusb_release_interface(handle, claimedStreamInterface);
            if (r != LIBUSB_SUCCESS) {
                LOGW("release_interface(stream=%d) failed: %s",
                     claimedStreamInterface, libusb_error_name(r));
            }
            claimedStreamInterface = -1;
        }
    }

    // ──────────────────────────────────────────────
    // Open / close
    // ──────────────────────────────────────────────

    bool openDevice(int deviceFd) {
        std::lock_guard<std::mutex> lock(stateMutex);
        if (handle) return true;
        fd = deviceFd;

        libusb_init_option options[] = {
            { .option = LIBUSB_OPTION_NO_DEVICE_DISCOVERY, .value = { .ival = 0 } },
            { .option = LIBUSB_OPTION_LOG_LEVEL, .value = { .ival = LIBUSB_LOG_LEVEL_WARNING } }
        };
        int ret = libusb_init_context(&ctx, options, 2);
        if (ret != LIBUSB_SUCCESS) {
            LOGE("libusb_init_context failed: %s", libusb_error_name(ret));
            ctx = nullptr;
            return false;
        }

        ret = libusb_wrap_sys_device(ctx, static_cast<intptr_t>(fd), &handle);
        if (ret != LIBUSB_SUCCESS || !handle) {
            LOGE("libusb_wrap_sys_device(fd=%d) failed: %s", fd, libusb_error_name(ret));
            if (ctx) { libusb_exit(ctx); ctx = nullptr; }
            handle = nullptr;
            return false;
        }

        libusb_set_auto_detach_kernel_driver(handle, 1);

        struct libusb_device_descriptor desc;
        if (libusb_get_device_descriptor(libusb_get_device(handle), &desc) == LIBUSB_SUCCESS) {
            vendorId = desc.idVendor;
            productId = desc.idProduct;
        }
        int speed = libusb_get_device_speed(libusb_get_device(handle));
        highSpeed = speed >= LIBUSB_SPEED_HIGH;
        packetsPerSecond = highSpeed ? 8000 : 1000;

        if (!resolveAltSetting()) {
            closeNoLock();
            return false;
        }

        // Keep the audio interfaces with the kernel driver while idle so other
        // apps / system audio can keep using the DAC. The interfaces are
        // claimed in start() only when this app actually begins USB playback.
        framesWritten.store(0);
        underruns.store(0);
        lastUnderrunLogMs.store(0, std::memory_order_relaxed);
        dataSeen.store(false, std::memory_order_relaxed);
        transferErrors.store(0);
        fatal.store(false);
        LOGI("USB DAC opened: %04x:%04x uac=%d iface=%d alt=%d ep=0x%02x maxPkt=%d dac=%dbit/%dch "
             "clock=%d speed=%s",
             vendorId, productId, uacVersion, streamInterface, altSetting, epOut, maxPacketSize,
             dacBits, dacChannels, clockId, highSpeed ? "high" : "full");
        return true;
    }

    // Caller must hold stateMutex (or be the only thread).
    void closeNoLock() {
        if (streaming.load() || !transfers.empty()) {
            stopStreamingLocked();
        }
        releaseClaimedInterfaces();
        if (handle) {
            libusb_close(handle);
            handle = nullptr;
        }
        if (ctx) {
            libusb_exit(ctx);
            ctx = nullptr;
        }
        fd = -1;
    }

    void closeLocked() {
        std::lock_guard<std::mutex> lock(stateMutex);
        closeNoLock();
    }

    bool start(int rate, int channels, int bits, bool isFloat) {
        std::lock_guard<std::mutex> lock(stateMutex);
        if (!handle) return false;

        if (streaming.load(std::memory_order_acquire) &&
            sampleRate == rate && srcChannels == channels &&
            srcBits == bits && srcFloat == isFloat) {
            // Same format: keep the running stream
            paused.store(false);
            return true;
        }

        if (streaming.load()) stopStreamingLocked();

        sampleRate = std::max(8000, rate);
        srcChannels = std::clamp(channels, 1, 8);
        srcBits = (bits == 24 || bits == 32 || bits == 16) ? bits : 16;
        srcFloat = isFloat;

        // Re-resolve alt setting in case the source bit depth changed
        if (!resolveAltSetting()) {
            releaseClaimedInterfaces();
            return false;
        }

        if (!ensureInterfacesClaimed() || !startStreamingLocked()) {
            releaseClaimedInterfaces();
            return false;
        }
        return true;
    }

    int write(const uint8_t* data, int length) {
        if (!data || length <= 0) return 0;
        if (!streaming.load(std::memory_order_acquire) || fatal.load(std::memory_order_acquire)) {
            return -1;
        }

        const int srcBytesPerSample = srcFloat ? 4 : (srcBits + 7) / 8;
        const int srcFrameBytes = std::max(1, srcBytesPerSample * srcChannels);
        const size_t frames = static_cast<size_t>(length) / static_cast<size_t>(srcFrameBytes);
        if (frames == 0) return length;

        const size_t outBytes = convertPcm(data, static_cast<size_t>(length));
        const size_t outFrameBytes = static_cast<size_t>(dacSubslotBytes * dacChannels);
        if (outBytes == 0 || outFrameBytes == 0) return length;

        // Non-blocking, partial write: ExoPlayer keeps pre-buffering while the
        // sink is paused, and a blocking write that timed out used to be
        // mistaken for a USB failure. Return the number of source bytes that
        // fit into the ring so handleBuffer() can tell ExoPlayer to retry the
        // rest later.
        std::lock_guard<std::mutex> lk(ringMutex);
        const size_t used = ringWrite - ringRead;
        if (used >= kRingSize) return 0;
        const size_t freeFrames = (kRingSize - used) / outFrameBytes;
        const size_t framesToWrite =
            std::min(frames, std::min(outBytes / outFrameBytes, freeFrames));
        if (framesToWrite == 0) return 0;

        ringWriteBytes(scratch.data(), framesToWrite * outFrameBytes);
        dataSeen.store(true, std::memory_order_relaxed);
        return static_cast<int>(framesToWrite * static_cast<size_t>(srcFrameBytes));
    }

    std::string status() {
        std::ostringstream oss;
        size_t ringBytes;
        {
            std::lock_guard<std::mutex> lk(ringMutex);
            ringBytes = ringUsed();
        }
        oss << "usb=" << std::hex << std::setw(4) << std::setfill('0') << vendorId
            << ":" << std::setw(4) << productId << std::dec
            << " uac" << uacVersion
            << " alt=" << altSetting
            << " dac=" << dacBits << "bit/" << dacChannels << "ch"
            << " src=" << sampleRate << "Hz/" << srcBits << "bit/" << srcChannels << "ch"
            << (srcFloat ? "(f)" : "")
            << " streaming=" << (streaming.load() ? 1 : 0)
            << " paused=" << (paused.load() ? 1 : 0)
            << " fatal=" << (fatal.load() ? 1 : 0)
            << " underruns=" << underruns.load()
            << " errors=" << transferErrors.load()
            << " frames=" << framesWritten.load()
            << " ring=" << ringBytes << "/" << kRingSize
            << " dataSeen=" << (dataSeen.load() ? 1 : 0)
            << " fb=" << (hasFeedback.load() ? 1 : 0)
            << " fbrate=" << static_cast<long long>(deviceRateHz.load())
            << " fbpkts=" << feedbackPackets.load()
            << " fberr=" << feedbackErrors.load();
        return oss.str();
    }
};

// ──────────────────────────────────────────────
// UsbDacDriver public facade
// ──────────────────────────────────────────────

UsbDacDriver::UsbDacDriver() : impl_(new Impl()) {}
UsbDacDriver::~UsbDacDriver() { delete impl_; }

bool UsbDacDriver::openDevice(int fd) { return impl_->openDevice(fd); }

bool UsbDacDriver::start(int rate, int channels, int bits, bool isFloat) {
    return impl_->start(rate, channels, bits, isFloat);
}

bool UsbDacDriver::isStarted() const {
    return impl_->streaming.load(std::memory_order_acquire);
}

void UsbDacDriver::setPaused(bool paused) {
    impl_->paused.store(paused, std::memory_order_release);
}

void UsbDacDriver::setVolume(float volume) {
    impl_->volume.store(std::clamp(volume, 0.0f, 1.0f), std::memory_order_relaxed);
}

void UsbDacDriver::stop() {
    std::lock_guard<std::mutex> lock(impl_->stateMutex);
    if (impl_->streaming.load() || !impl_->transfers.empty()) {
        impl_->stopStreamingLocked();
    }
    impl_->releaseClaimedInterfaces();
}

void UsbDacDriver::flush() {
    std::lock_guard<std::mutex> lk(impl_->ringMutex);
    impl_->ringRead = 0;
    impl_->ringWrite = 0;
    impl_->dataSeen.store(false, std::memory_order_relaxed);
    impl_->lastUnderrunLogMs.store(0, std::memory_order_relaxed);
    impl_->ringSpaceCv.notify_all();
}

int UsbDacDriver::write(const uint8_t* data, int length) {
    return impl_->write(data, length);
}

void UsbDacDriver::close() {
    impl_->closeLocked();
}

std::string UsbDacDriver::status() const {
    return impl_->status();
}

bool UsbDacDriver::hasFatalError() const {
    return impl_->fatal.load(std::memory_order_acquire);
}

uint64_t UsbDacDriver::framesWritten() const {
    return impl_->framesWritten.load(std::memory_order_relaxed);
}

// ──────────────────────────────────────────────
// JNI
// Class: com.meteor.kikoeruflutter.UsbDacNative
// ──────────────────────────────────────────────

static inline UsbDacDriver* asDriver(jlong ptr) {
    return reinterpret_cast<UsbDacDriver*>(ptr);
}

extern "C" {

JNIEXPORT jlong JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeCreate(JNIEnv*, jobject) {
    return reinterpret_cast<jlong>(new UsbDacDriver());
}

JNIEXPORT jboolean JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeOpen(JNIEnv*, jobject, jlong ptr, jint fd) {
    auto* d = asDriver(ptr);
    if (!d) return JNI_FALSE;
    return d->openDevice(fd) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeStart(
    JNIEnv*, jobject, jlong ptr, jint sampleRate, jint channels, jint bits, jboolean isFloat) {
    auto* d = asDriver(ptr);
    if (!d) return JNI_FALSE;
    return d->start(sampleRate, channels, bits, isFloat == JNI_TRUE) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeSetPaused(JNIEnv*, jobject, jlong ptr, jboolean paused) {
    auto* d = asDriver(ptr);
    if (d) d->setPaused(paused == JNI_TRUE);
}

JNIEXPORT void JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeSetVolume(JNIEnv*, jobject, jlong ptr, jfloat volume) {
    auto* d = asDriver(ptr);
    if (d) d->setVolume(static_cast<float>(volume));
}

JNIEXPORT void JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeFlush(JNIEnv*, jobject, jlong ptr) {
    auto* d = asDriver(ptr);
    if (d) d->flush();
}

JNIEXPORT jint JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeWrite(
    JNIEnv* env, jobject, jlong ptr, jobject buffer, jint length) {
    auto* d = asDriver(ptr);
    if (!d || !buffer || length <= 0) return -1;
    auto* data = static_cast<uint8_t*>(env->GetDirectBufferAddress(buffer));
    if (!data) {
        LOGE("nativeWrite requires a direct ByteBuffer");
        return -1;
    }
    return d->write(data, static_cast<int>(length));
}

JNIEXPORT void JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeClose(JNIEnv*, jobject, jlong ptr) {
    auto* d = asDriver(ptr);
    if (d) d->close();
}

JNIEXPORT void JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeDestroy(JNIEnv*, jobject, jlong ptr) {
    auto* d = asDriver(ptr);
    delete d;
}

JNIEXPORT jstring JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeStatus(JNIEnv* env, jobject, jlong ptr) {
    auto* d = asDriver(ptr);
    std::string s = d ? d->status() : std::string("native=null");
    return env->NewStringUTF(s.c_str());
}

JNIEXPORT jboolean JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeHasFatalError(JNIEnv*, jobject, jlong ptr) {
    auto* d = asDriver(ptr);
    return (d && d->hasFatalError()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeStop(JNIEnv*, jobject, jlong ptr) {
    auto* d = asDriver(ptr);
    if (d) d->stop();
}

JNIEXPORT jlong JNICALL
Java_com_meteor_kikoeruflutter_UsbDacNative_nativeGetFramesWritten(JNIEnv*, jobject, jlong ptr) {
    auto* d = asDriver(ptr);
    return d ? static_cast<jlong>(d->framesWritten()) : 0L;
}

} // extern "C"
