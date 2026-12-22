#include <jni.h>

#include <android/log.h>
#include <FLAC/stream_decoder.h>
#include <FLAC/stream_encoder.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <sys/types.h>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#define TAG "ZakoFlac"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)

namespace {

// 0 = success, 1 = unsupported input (caller should fall back), 2 = encode/IO error.
constexpr int kResultOk = 0;
constexpr int kResultUnsupported = 1;
constexpr int kResultEncodeFailed = 2;
constexpr int kResultCancelled = 3;
constexpr int kMaxThreads = 8;
constexpr size_t kChunkFrames = 16384;

// Per-encode progress tracked by input frames consumed. Tokens are generated
// by Dart, so concurrent encodes (for example automatic transcoding after a
// download while a manual batch runs) never share progress.
struct EncodeProgress {
    std::atomic<uint64_t> processedFrames{0};
    std::atomic<uint64_t> totalFrames{0};
    std::atomic<bool> cancelled{false};
};

std::mutex g_progressMutex;
std::unordered_map<jlong, std::shared_ptr<EncodeProgress>> g_progressRegistry;
// Cancels that arrive before the native encode registered its token.
std::unordered_set<jlong> g_cancelRequestedTokens;

std::shared_ptr<EncodeProgress> registerProgress(jlong token) {
    if (token == 0) return nullptr;
    auto progress = std::make_shared<EncodeProgress>();
    std::lock_guard<std::mutex> lock(g_progressMutex);
    if (g_cancelRequestedTokens.erase(token) > 0) {
        progress->cancelled.store(true);
    }
    g_progressRegistry[token] = progress;
    return progress;
}

void unregisterProgress(jlong token) {
    if (token == 0) return;
    std::lock_guard<std::mutex> lock(g_progressMutex);
    g_progressRegistry.erase(token);
    g_cancelRequestedTokens.erase(token);
}

void cancelProgress(jlong token) {
    if (token == 0) return;
    std::lock_guard<std::mutex> lock(g_progressMutex);
    const auto it = g_progressRegistry.find(token);
    if (it != g_progressRegistry.end()) {
        it->second->cancelled.store(true);
    } else {
        g_cancelRequestedTokens.insert(token);
    }
}

double lookupProgress(jlong token) {
    std::lock_guard<std::mutex> lock(g_progressMutex);
    const auto it = g_progressRegistry.find(token);
    if (it == g_progressRegistry.end()) return -1.0;
    const auto& progress = it->second;
    const uint64_t total = progress->totalFrames.load();
    if (total == 0) return 0.0;
    const uint64_t processed = progress->processedFrames.load();
    return std::clamp(
        static_cast<double>(processed) / static_cast<double>(total),
        0.0, 1.0);
}

inline uint16_t rd16(const uint8_t* p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

inline uint32_t rd32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

struct WavInfo {
    int channels = 0;
    int sampleRate = 0;
    int bitsPerSample = 0;
    int blockAlign = 0;
    uint64_t dataOffset = 0;
    uint64_t dataBytes = 0;
};

// Parses a PCM RIFF/WAVE header. Returns false for anything that is not a
// plain PCM WAV (including AAC/MP4/FLAC files that merely have a .wav suffix),
// so the Dart layer can fall back to ffmpeg.
bool parseWavPcmHeader(const char* path, WavInfo& info) {
    FILE* file = fopen(path, "rb");
    if (!file) return false;

    auto closeAndFail = [&]() -> bool {
        fclose(file);
        return false;
    };

    if (fseeko(file, 0, SEEK_END) != 0) return closeAndFail();
    const off_t endOffset = ftello(file);
    if (endOffset < 12) return closeAndFail();
    const uint64_t fileSize = static_cast<uint64_t>(endOffset);
    if (fseeko(file, 0, SEEK_SET) != 0) return closeAndFail();

    uint8_t riff[12];
    if (fread(riff, 1, sizeof(riff), file) != sizeof(riff)) return closeAndFail();
    if (std::memcmp(riff, "RIFF", 4) != 0 ||
        std::memcmp(riff + 8, "WAVE", 4) != 0) {
        return closeAndFail();
    }

    bool haveFmt = false;
    bool haveData = false;
    uint16_t formatTag = 0;
    int channels = 0;
    int sampleRate = 0;
    int blockAlign = 0;
    int bitsPerSample = 0;
    int validBits = 0;
    uint64_t dataOffset = 0;
    uint64_t dataBytes = 0;

    uint64_t pos = 12;
    while (pos + 8 <= fileSize) {
        if (fseeko(file, static_cast<off_t>(pos), SEEK_SET) != 0) return closeAndFail();
        uint8_t header[8];
        if (fread(header, 1, sizeof(header), file) != sizeof(header)) return closeAndFail();
        const uint32_t chunkSize = rd32(header + 4);
        const uint64_t payload = pos + 8;

        if (std::memcmp(header, "fmt ", 4) == 0) {
            if (chunkSize < 16) return closeAndFail();
            uint8_t fmt[40];
            std::memset(fmt, 0, sizeof(fmt));
            const size_t toRead = std::min<size_t>(chunkSize, sizeof(fmt));
            if (fseeko(file, static_cast<off_t>(payload), SEEK_SET) != 0) return closeAndFail();
            if (fread(fmt, 1, toRead, file) != toRead) return closeAndFail();

            formatTag = rd16(fmt);
            channels = rd16(fmt + 2);
            sampleRate = static_cast<int>(rd32(fmt + 4));
            blockAlign = rd16(fmt + 12);
            bitsPerSample = rd16(fmt + 14);
            validBits = bitsPerSample;

            if (formatTag == 0xFFFE) {  // WAVE_FORMAT_EXTENSIBLE
                if (chunkSize < 40 || toRead < 40) return closeAndFail();
                validBits = rd16(fmt + 18);
                const uint16_t subFormat = rd16(fmt + 24);
                formatTag = subFormat;
            }
            haveFmt = true;
        } else if (std::memcmp(header, "data", 4) == 0) {
            const uint64_t available = fileSize > payload ? fileSize - payload : 0;
            dataOffset = payload;
            dataBytes = chunkSize == 0xFFFFFFFFu
                            ? available
                            : std::min<uint64_t>(chunkSize, available);
            haveData = true;
            if (haveFmt) break;
        }

        const uint64_t next = payload + static_cast<uint64_t>(chunkSize) +
                              (chunkSize & 1u);
        if (next <= pos) break;
        pos = next;
    }

    fclose(file);

    if (!haveFmt || !haveData) return false;
    if (formatTag != 1) return false;  // PCM only; float/ADPCM/AAC fall back to ffmpeg
    if (channels < 1 || channels > 8) return false;
    if (sampleRate <= 0 || sampleRate > 655350) return false;
    if (bitsPerSample != 8 && bitsPerSample != 16 &&
        bitsPerSample != 24 && bitsPerSample != 32) {
        return false;
    }
    if (validBits != 0 && validBits != bitsPerSample) return false;
    const int bytesPerSample = bitsPerSample / 8;
    if (blockAlign != channels * bytesPerSample) return false;
    if (dataBytes < static_cast<uint64_t>(blockAlign)) return false;

    info.channels = channels;
    info.sampleRate = sampleRate;
    info.bitsPerSample = bitsPerSample;
    info.blockAlign = blockAlign;
    info.dataOffset = dataOffset;
    info.dataBytes = dataBytes;
    return true;
}

inline int32_t decodeSample(const uint8_t* p, int bitsPerSample) {
    switch (bitsPerSample) {
        case 8:
            return static_cast<int32_t>(*p) - 128;
        case 16: {
            const int16_t v = static_cast<int16_t>(rd16(p));
            return static_cast<int32_t>(v);
        }
        case 24: {
            int32_t v = static_cast<int32_t>(p[0]) |
                        (static_cast<int32_t>(p[1]) << 8) |
                        (static_cast<int32_t>(p[2]) << 16);
            if (v & 0x800000) v |= ~0xFFFFFF;
            return v;
        }
        case 32: {
            int32_t v;
            std::memcpy(&v, p, sizeof(v));
            return v;
        }
        default:
            return 0;
    }
}

struct FlacVerifyContext {
    int errors = 0;
};

FLAC__StreamDecoderWriteStatus verifyWriteCallback(
    const FLAC__StreamDecoder* /*decoder*/,
    const FLAC__Frame* /*frame*/,
    const FLAC__int32* const /*buffer*/[],
    void* /*client_data*/) {
    return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
}

void verifyMetadataCallback(const FLAC__StreamDecoder* /*decoder*/,
                            const FLAC__StreamMetadata* /*metadata*/,
                            void* /*client_data*/) {}

void verifyErrorCallback(const FLAC__StreamDecoder* /*decoder*/,
                         FLAC__StreamDecoderErrorStatus /*status*/,
                         void* client_data) {
    auto* context = static_cast<FlacVerifyContext*>(client_data);
    if (context) context->errors++;
}

// Full FLAC decode + STREAMINFO MD5 verification.
// 0 = valid, 1 = not a native FLAC stream (caller may fall back), 2 = corrupt.
int verifyFlacFile(const char* path) {
    FILE* file = fopen(path, "rb");
    if (!file) {
        LOGE("verify: cannot open %s", path);
        return kResultEncodeFailed;
    }
    uint8_t magic[4] = {0, 0, 0, 0};
    const size_t read = fread(magic, 1, sizeof(magic), file);
    fclose(file);
    if (read != sizeof(magic) || std::memcmp(magic, "fLaC", 4) != 0) {
        LOGW("verify: not a native FLAC stream: %s", path);
        return kResultUnsupported;
    }

    FLAC__StreamDecoder* decoder = FLAC__stream_decoder_new();
    if (!decoder) {
        LOGE("verify: FLAC__stream_decoder_new failed");
        return kResultEncodeFailed;
    }
    FLAC__stream_decoder_set_md5_checking(decoder, true);
    FlacVerifyContext context;
    const FLAC__StreamDecoderInitStatus initStatus =
        FLAC__stream_decoder_init_file(
            decoder, path, verifyWriteCallback, verifyMetadataCallback,
            verifyErrorCallback, &context);
    if (initStatus != FLAC__STREAM_DECODER_INIT_STATUS_OK) {
        LOGE("verify: libFLAC decoder init failed: %d",
             static_cast<int>(initStatus));
        FLAC__stream_decoder_delete(decoder);
        return kResultEncodeFailed;
    }

    const FLAC__bool decoded =
        FLAC__stream_decoder_process_until_end_of_stream(decoder);
    const FLAC__StreamDecoderState state =
        FLAC__stream_decoder_get_state(decoder);
    const FLAC__bool finished = FLAC__stream_decoder_finish(decoder);
    FLAC__stream_decoder_delete(decoder);

    if (!decoded || !finished || context.errors > 0) {
        LOGE("verify: libFLAC decode/MD5 failed (decoded=%d finished=%d "
             "errors=%d state=%d): %s",
             decoded ? 1 : 0, finished ? 1 : 0, context.errors,
             static_cast<int>(state), path);
        return kResultEncodeFailed;
    }
    LOGI("libFLAC verify ok: %s", path);
    return kResultOk;
}

int encodeWavToFlac(const char* inputPath,
                    const char* outputPath,
                    int compressionLevel,
                    int requestedThreads,
                    const std::shared_ptr<EncodeProgress>& progress) {
    WavInfo info;
    if (!parseWavPcmHeader(inputPath, info)) {
        LOGW("unsupported/ non-PCM WAV input, falling back: %s", inputPath);
        return kResultUnsupported;
    }

    FILE* input = fopen(inputPath, "rb");
    if (!input) {
        LOGE("cannot open input: %s", inputPath);
        return kResultEncodeFailed;
    }
    if (fseeko(input, static_cast<off_t>(info.dataOffset), SEEK_SET) != 0) {
        fclose(input);
        LOGE("cannot seek to WAV data: %s", inputPath);
        return kResultEncodeFailed;
    }

    FILE* output = fopen(outputPath, "wb");
    if (!output) {
        fclose(input);
        LOGE("cannot open output: %s", outputPath);
        return kResultEncodeFailed;
    }

    FLAC__StreamEncoder* encoder = FLAC__stream_encoder_new();
    if (!encoder) {
        fclose(input);
        fclose(output);
        std::remove(outputPath);
        LOGE("FLAC__stream_encoder_new failed");
        return kResultEncodeFailed;
    }

    const int bits = info.bitsPerSample;
    const int channels = info.channels;
    const uint64_t totalFrames = info.dataBytes / static_cast<uint64_t>(info.blockAlign);
    if (progress) progress->totalFrames.store(totalFrames);
    const int level = std::clamp(compressionLevel, 0, 12);
    const uint32_t threads = static_cast<uint32_t>(
        std::clamp(requestedThreads, 1, kMaxThreads));

    bool ok =
        FLAC__stream_encoder_set_compression_level(encoder, static_cast<uint32_t>(level)) &&
        FLAC__stream_encoder_set_channels(encoder, static_cast<uint32_t>(channels)) &&
        FLAC__stream_encoder_set_bits_per_sample(encoder, static_cast<uint32_t>(bits)) &&
        FLAC__stream_encoder_set_sample_rate(encoder, static_cast<uint32_t>(info.sampleRate)) &&
        FLAC__stream_encoder_set_total_samples_estimate(encoder, totalFrames);
    if (!ok) {
        LOGE("failed to configure libFLAC encoder");
        FLAC__stream_encoder_delete(encoder);
        fclose(input);
        fclose(output);
        std::remove(outputPath);
        return kResultEncodeFailed;
    }

    if (threads > 1) {
        const uint32_t result = FLAC__stream_encoder_set_num_threads(encoder, threads);
        if (result != FLAC__STREAM_ENCODER_SET_NUM_THREADS_OK) {
            LOGW("libFLAC multithreading unavailable (code=%u); encoding single-threaded",
                 result);
        }
    }

    const FLAC__StreamEncoderInitStatus initStatus =
        FLAC__stream_encoder_init_FILE(encoder, output, nullptr, nullptr);
    if (initStatus != FLAC__STREAM_ENCODER_INIT_STATUS_OK) {
        LOGE("libFLAC init failed: %d", static_cast<int>(initStatus));
        FLAC__stream_encoder_delete(encoder);
        fclose(input);
        fclose(output);
        std::remove(outputPath);
        return kResultEncodeFailed;
    }

    std::vector<uint8_t> raw(kChunkFrames * static_cast<size_t>(info.blockAlign));
    std::vector<FLAC__int32> pcm(kChunkFrames * static_cast<size_t>(channels));
    uint64_t framesRemaining = totalFrames;
    bool encoded = true;
    bool cancelled = false;

    while (framesRemaining > 0 && encoded) {
        if (progress && progress->cancelled.load()) {
            cancelled = true;
            break;
        }
        const size_t frames =
            static_cast<size_t>(std::min<uint64_t>(kChunkFrames, framesRemaining));
        const size_t bytes = frames * static_cast<size_t>(info.blockAlign);
        if (fread(raw.data(), 1, bytes, input) != bytes) {
            LOGE("unexpected EOF while reading WAV data: %s", inputPath);
            encoded = false;
            break;
        }
        const size_t sampleCount = frames * static_cast<size_t>(channels);
        for (size_t i = 0; i < sampleCount; ++i) {
            pcm[i] = decodeSample(raw.data() + i * static_cast<size_t>(bits / 8), bits);
        }
        if (!FLAC__stream_encoder_process_interleaved(
                encoder, pcm.data(), static_cast<uint32_t>(frames))) {
            LOGE("libFLAC process failed: state=%d",
                 static_cast<int>(FLAC__stream_encoder_get_state(encoder)));
            encoded = false;
            break;
        }
        framesRemaining -= frames;
        if (progress) progress->processedFrames.fetch_add(frames);
    }

    const bool finished = FLAC__stream_encoder_finish(encoder);
    FLAC__stream_encoder_delete(encoder);
    fclose(input);
    // FLAC__stream_encoder_finish() owns and closes the FILE* passed to
    // FLAC__stream_encoder_init_FILE(); closing it here again fails with EBADF.
    if (cancelled) {
        std::remove(outputPath);
        LOGI("libFLAC encode cancelled: %s", outputPath);
        return kResultCancelled;
    }
    if (!encoded || !finished) {
        std::remove(outputPath);
        LOGE("libFLAC encode failed (encoded=%d finished=%d)",
             encoded ? 1 : 0, finished ? 1 : 0);
        return kResultEncodeFailed;
    }

    LOGI("libFLAC ok: %d Hz, %d ch, %d bit, %llu frames, level=%d threads=%u",
         info.sampleRate, channels, bits,
         static_cast<unsigned long long>(totalFrames), level, threads);
    return kResultOk;
}

std::string jstringToUtf8(JNIEnv* env, jstring value) {
    if (value == nullptr) return {};
    const char* chars = env->GetStringUTFChars(value, nullptr);
    if (!chars) return {};
    std::string out(chars);
    env->ReleaseStringUTFChars(value, chars);
    return out;
}

}  // namespace

extern "C" {

JNIEXPORT jint JNICALL
Java_com_meteor_kikoeruflutter_FlacEncoder_nativeEncodeWavToFlac(
    JNIEnv* env,
    jobject /*thiz*/,
    jstring inputPath,
    jstring outputPath,
    jint compressionLevel,
    jint threads,
    jlong progressToken) {
    const std::string input = jstringToUtf8(env, inputPath);
    const std::string output = jstringToUtf8(env, outputPath);
    if (input.empty() || output.empty()) return kResultEncodeFailed;
    const auto progress = registerProgress(progressToken);
    const int result = encodeWavToFlac(input.c_str(), output.c_str(),
                                       static_cast<int>(compressionLevel),
                                       static_cast<int>(threads), progress);
    unregisterProgress(progressToken);
    return result;
}

JNIEXPORT jdouble JNICALL
Java_com_meteor_kikoeruflutter_FlacEncoder_nativeGetEncodeProgress(
    JNIEnv* /*env*/,
    jobject /*thiz*/,
    jlong progressToken) {
    return static_cast<jdouble>(lookupProgress(progressToken));
}

JNIEXPORT void JNICALL
Java_com_meteor_kikoeruflutter_FlacEncoder_nativeCancelEncode(
    JNIEnv* /*env*/,
    jobject /*thiz*/,
    jlong progressToken) {
    cancelProgress(progressToken);
}

JNIEXPORT jint JNICALL
Java_com_meteor_kikoeruflutter_FlacEncoder_nativeVerifyFlac(
    JNIEnv* env,
    jobject /*thiz*/,
    jstring path) {
    const std::string input = jstringToUtf8(env, path);
    if (input.empty()) return kResultEncodeFailed;
    return verifyFlacFile(input.c_str());
}

}  // extern "C"
