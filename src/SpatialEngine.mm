#include "SpatialEngine.h"

#include <algorithm>
#include <cmath>
#include <limits>
#include <type_traits>

namespace spatial {
namespace {

template<class T> float Decode(T value) {
    if constexpr (std::is_same_v<T, float>) return value;
    return static_cast<float>(std::ldexp(static_cast<double>(value), -std::numeric_limits<T>::digits));
}

template<class T> T Encode(float value) {
    constexpr float threshold = 0.985f;
    if (std::fabs(value) > threshold) {
        const float excess = (std::fabs(value) - threshold) / (1.0f - threshold);
        value = std::copysign(threshold + (1.0f - threshold) * std::tanh(excess), value);
    }
    if constexpr (std::is_same_v<T, float>) {
        return value;
    } else {
        const double scaled = std::nearbyint(std::ldexp(static_cast<double>(value), std::numeric_limits<T>::digits));
        return static_cast<T>(std::clamp(scaled, double(std::numeric_limits<T>::min()), double(std::numeric_limits<T>::max())));
    }
}

} // namespace

SpatialDspParams CurrentDspParamsFromConfig() {
    SpatialDspParams p{};
    p.mode = SpatialConfig::CurrentMode();
    p.mix = SpatialConfig::SpatialMix();
    p.outputGainDb = SpatialConfig::OutputGainDb();
    p.width = SpatialConfig::SpatialWidth();
    return p;
}

void SpatialStreamProcessor::Reset() {
    convolver_.Reset();
    eq_.Reset();
    lastFormat_ = {};
    spatialActive_ = eqActive_ = false;
}

bool SpatialStreamProcessor::NeedsProcessing(bool allowProcess) {
    const bool anyEnabled = allowProcess && (SpatialConfig::IsEnabled() || EQSettingsStore::IsEQEnabled());
    if (!anyEnabled) {
        if (spatialActive_ || eqActive_) {
            Reset();
        }
        return false;
    }
    return true;
}

template<class T>
void SpatialStreamProcessor::Process(T *first,
                                     T *second,
                                     uint32_t frames,
                                     PcmFormat fmt,
                                     uint64_t route,
                                     bool allowProcess,
                                     const SpatialDspParams &params) {
    if (!first || !frames || !(fmt.rate >= 8000 && fmt.rate <= 192000)) return;
    if (!(fmt == lastFormat_) || route != lastRoute_) {
        Reset();
        lastFormat_ = fmt;
        lastRoute_ = route;
    }
    const bool at44100 = std::fabs(fmt.rate - 44100) <= 100;
    const bool spatial = allowProcess && fmt.channels == 2 && (at44100 || std::fabs(fmt.rate - 48000) <= 100)
                         && SpatialConfig::IsEnabled();
    const bool eq = allowProcess && EQSettingsStore::IsEQEnabled();
    if (!spatial && spatialActive_) convolver_.Reset();
    if (!eq && eqActive_) eq_.Reset();
    spatialActive_ = spatial;
    eqActive_ = eq;
    if (!spatial && !eq) return;

    constexpr uint32_t capacity = 256;
    float left[capacity], right[capacity];
    const size_t stride = second ? 1 : fmt.channels;
    T *other = second ? second : (fmt.channels == 2 ? first + 1 : nullptr);
    while (frames) {
        const auto count = std::min(capacity, frames);
        for (uint32_t i = 0; i < count; ++i) {
            left[i] = Decode(first[i * stride]);
            if (other) right[i] = Decode(other[i * stride]);
        }
        if (spatial) convolver_.Process(left, right, count, at44100, params);
        if (eq) eq_.Process(left, other ? right : nullptr, count, fmt.rate);
        for (uint32_t i = 0; i < count; ++i) {
            first[i * stride] = Encode<T>(left[i]);
            if (other) other[i * stride] = Encode<T>(right[i]);
        }
        frames -= count;
        // Interleaved right points one sample past left. Never advance it beyond the array.
        if (frames) { first += count * stride; if (other) other += count * stride; }
    }
}

void SpatialStreamProcessor::ProcessAudioBufferList(AudioBufferList *data, uint32_t frames, PcmFormat fmt, uint64_t route) {
    if (!fmt.Fits(data, frames)) {
        if (lastFormat_.type != SampleType::Unsupported) Reset();
        return;
    }
    const SpatialDspParams params = CurrentDspParamsFromConfig();
    void *left = data->mBuffers[0].mData;
    void *right = fmt.planar && fmt.channels == 2 ? data->mBuffers[1].mData : nullptr;
    switch (fmt.type) {
        case SampleType::Float32: Process(static_cast<float *>(left), static_cast<float *>(right), frames, fmt, route, true, params); break;
        case SampleType::Int16: Process(static_cast<int16_t *>(left), static_cast<int16_t *>(right), frames, fmt, route, true, params); break;
        case SampleType::Int32: Process(static_cast<int32_t *>(left), static_cast<int32_t *>(right), frames, fmt, route, true, params); break;
        case SampleType::Unsupported: break;
    }
}

void SpatialStreamProcessor::ProcessAudioBufferList(AudioBufferList *data, uint32_t frames, const AudioStreamBasicDescription &asbd) {
    ProcessAudioBufferList(data, frames, PcmFormat::From(asbd), 0);
}

void SpatialStreamProcessor::ProcessAudioBufferList(AudioBufferList *data,
                                                    uint32_t frames,
                                                    const AudioStreamBasicDescription &asbd,
                                                    bool allowProcess,
                                                    const SpatialDspParams &params) {
    const PcmFormat fmt = PcmFormat::From(asbd);
    if (!fmt.Fits(data, frames)) {
        if (lastFormat_.type != SampleType::Unsupported) Reset();
        return;
    }
    void *left = data->mBuffers[0].mData;
    void *right = fmt.planar && fmt.channels == 2 ? data->mBuffers[1].mData : nullptr;
    switch (fmt.type) {
        case SampleType::Float32: Process(static_cast<float *>(left), static_cast<float *>(right), frames, fmt, 0, allowProcess, params); break;
        case SampleType::Int16: Process(static_cast<int16_t *>(left), static_cast<int16_t *>(right), frames, fmt, 0, allowProcess, params); break;
        case SampleType::Int32: Process(static_cast<int32_t *>(left), static_cast<int32_t *>(right), frames, fmt, 0, allowProcess, params); break;
        case SampleType::Unsupported: break;
    }
}

void SpatialStreamProcessor::ProcessNonInterleavedFloat32(float *l, float *r, uint32_t frames, double rate) {
    ProcessNonInterleavedFloat32(l, r, frames, rate, true, CurrentDspParamsFromConfig());
}

void SpatialStreamProcessor::ProcessNonInterleavedFloat32(float *l,
                                                          float *r,
                                                          uint32_t frames,
                                                          double rate,
                                                          bool allowProcess,
                                                          const SpatialDspParams &params) {
    if (r) {
        Process(l, r, frames, {static_cast<float>(rate), SampleType::Float32, 2, 1, 0}, 0, allowProcess, params);
    }
}

void SpatialStreamProcessor::ProcessInterleavedFloat32(float *data, uint32_t frames, double rate) {
    Process(data, static_cast<float *>(nullptr), frames, {static_cast<float>(rate), SampleType::Float32, 2, 0, 0}, 0, true, CurrentDspParamsFromConfig());
}

void SpatialStreamProcessor::ProcessInterleavedInt16(int16_t *data, uint32_t frames, double rate) {
    Process(data, static_cast<int16_t *>(nullptr), frames, {static_cast<float>(rate), SampleType::Int16, 2, 0, 0}, 0, true, CurrentDspParamsFromConfig());
}

} // namespace spatial
