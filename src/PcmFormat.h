#pragma once

#include <CoreAudioTypes/CoreAudioTypes.h>
#include <atomic>
#include <cstdint>

// The render thread reads one complete, validated client format in a single load.
namespace spatial {

enum class SampleType : uint8_t { Unsupported, Float32, Int16, Int32 };

struct PcmFormat {
    float rate{};
    SampleType type{};
    uint8_t channels{};
    uint8_t planar{};
    uint8_t reserved{};

    static PcmFormat From(const AudioStreamBasicDescription &a) {
        const auto flags = a.mFormatFlags;
        if (a.mFormatID != kAudioFormatLinearPCM ||
            !(a.mSampleRate >= 8000 && a.mSampleRate <= 192000) ||
            (a.mChannelsPerFrame != 1 && a.mChannelsPerFrame != 2) ||
            (flags & (kAudioFormatFlagIsBigEndian | kLinearPCMFormatFlagsSampleFractionMask))) return {};

        const auto numericFlags = flags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger);
        SampleType type = SampleType::Unsupported;
        if (numericFlags == kAudioFormatFlagIsFloat && a.mBitsPerChannel == 32) type = SampleType::Float32;
        if (numericFlags == kAudioFormatFlagIsSignedInteger && a.mBitsPerChannel == 16) type = SampleType::Int16;
        if (numericFlags == kAudioFormatFlagIsSignedInteger && a.mBitsPerChannel == 32) type = SampleType::Int32;
        if (type == SampleType::Unsupported) return {};

        const bool planar = (flags & kAudioFormatFlagIsNonInterleaved) != 0;
        const auto stride = (a.mBitsPerChannel / 8) * (planar ? 1 : a.mChannelsPerFrame);
        if (a.mBytesPerFrame != stride || a.mFramesPerPacket != 1 || a.mBytesPerPacket != stride) return {};
        return {static_cast<float>(a.mSampleRate), type, static_cast<uint8_t>(a.mChannelsPerFrame),
                static_cast<uint8_t>(planar), 0};
    }

    unsigned BytesPerFrame() const {
        return (type == SampleType::Int16 ? 2u : 4u) * (planar ? 1u : channels);
    }

    bool Fits(const AudioBufferList *list, uint32_t frames) const {
        if (!list || !frames || type == SampleType::Unsupported) return false;
        const unsigned planes = planar ? channels : 1;
        const unsigned perPlane = planar ? 1 : channels;
        const auto bytes = static_cast<uint64_t>(frames) * BytesPerFrame();
        if (list->mNumberBuffers != planes) return false;
        for (unsigned i = 0; i < planes; ++i) {
            const auto &b = list->mBuffers[i];
            const auto alignment = type == SampleType::Int16 ? alignof(int16_t) : alignof(int32_t);
            if (!b.mData || reinterpret_cast<uintptr_t>(b.mData) % alignment ||
                b.mNumberChannels != perPlane || b.mDataByteSize < bytes) return false;
        }
        if (planes == 2) {
            const auto left = reinterpret_cast<uintptr_t>(list->mBuffers[0].mData);
            const auto right = reinterpret_cast<uintptr_t>(list->mBuffers[1].mData);
            if ((left > right ? left - right : right - left) < bytes) return false;
        }
        return true;
    }

    bool operator==(const PcmFormat &other) const {
        return rate == other.rate && type == other.type && channels == other.channels && planar == other.planar;
    }
};
static_assert(sizeof(PcmFormat) == 8 && std::atomic<PcmFormat>::is_always_lock_free);

// Readers obtain the negotiated format before the host fills a buffer and validate
// its version afterwards. An A -> B -> A renegotiation also invalidates that buffer.
struct RenderFormat {
    PcmFormat pcm{};
    uint64_t version{}, route{};
};
class PublishedFormats {
public:
    void Invalidate() { requested_.fetch_add(1); }
    uint64_t Requested() const { return requested_.load(); }
    // Control-side callers serialize queries and publication.
    void Publish(uint64_t version, PcmFormat input, PcmFormat output = {}) {
        input_.store(input); output_.store(output); published_.store(version);
    }
    RenderFormat Read(bool input, uint64_t route) const {
        const auto version = published_.load();
        return {input ? input_.load() : output_.load(), version, route};
    }
    bool Current(const RenderFormat &s, uint64_t route) const {
        return route && route == s.route && s.version && s.version == requested_.load() && s.version == published_.load();
    }
private:
    std::atomic<uint64_t> requested_{1}, published_{0};
    std::atomic<PcmFormat> input_{PcmFormat{}}, output_{PcmFormat{}};
};

} // namespace spatial
