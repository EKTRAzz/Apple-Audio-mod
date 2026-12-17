#include "BridgeTimedQueue.h"
#include "PipelineCoordinator.h"
#include "SpatialEngine.h"
#include "ir_data.h"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <string>
#include <thread>
#include <type_traits>
#include <vector>

namespace {
bool spatialOn = true, eqOn = false, boost = false;
spatial::SpatialMode spatialMode = spatial::SpatialMode::Matrix;
float spatialMix = 1.0f;
float spatialGainDb = -2.5f;
float spatialWidth = 1.0f;
spatial::HookSelectionMode hookMode = spatial::HookSelectionMode::Auto;
bool allowedPipes[6] = {false, true, true, true, true, true};
unsigned checks = 0;

void Check(bool ok, const char *what) {
    ++checks;
    if (!ok) {
        std::fprintf(stderr, "FAILED: %s\n", what);
        std::exit(1);
    }
}
} // namespace

namespace spatial {
// Only the UI preference stores are substituted. The PCM adapter, FFT, convolution,
// WAV loader, conversion, biquad, coordinator, and timed queue under test are the
// exact translation units the dylib uses.
bool SpatialConfig::IsEnabled() { return spatialOn; }
SpatialMode SpatialConfig::CurrentMode() { return spatialMode; }
float SpatialConfig::SpatialMix() { return spatialMix; }
float SpatialConfig::OutputGainDb() { return spatialGainDb; }
float SpatialConfig::SpatialWidth() { return spatialWidth; }
HookSelectionMode SpatialConfig::HookMode() { return hookMode; }
bool SpatialConfig::IsPipelineAllowed(int kind) {
    return (kind >= 1 && kind <= 5) ? allowedPipes[kind] : false;
}

bool EQSettingsStore::IsEQEnabled() { return eqOn; }
bool EQSettingsStore::TryReadSnapshot(uint64_t &rev, bool &on, float &pre, float (&g)[kEQBandCount]) {
    rev = boost ? 4 : 2;
    on = eqOn;
    pre = 0;
    std::fill_n(g, kEQBandCount, 0.0f);
    if (boost) g[4] = 6.0f;
    return true;
}
} // namespace spatial

using namespace spatial;
namespace {

AudioStreamBasicDescription Asbd(double rate, bool floating, bool planar = false, unsigned channels = 2, unsigned bits = 0) {
    AudioStreamBasicDescription a{};
    a.mSampleRate = rate;
    a.mFormatID = kAudioFormatLinearPCM;
    a.mChannelsPerFrame = channels;
    a.mFormatFlags = (floating ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger) | kAudioFormatFlagIsPacked;
    if (planar) a.mFormatFlags |= kAudioFormatFlagIsNonInterleaved;
    a.mBitsPerChannel = bits ? bits : (floating ? 32 : 16);
    a.mBytesPerFrame = a.mBytesPerPacket = (a.mBitsPerChannel / 8) * (planar ? 1 : channels);
    a.mFramesPerPacket = 1;
    return a;
}

AudioBufferList Interleaved(void *p, uint32_t bytes, unsigned channels = 2) {
    AudioBufferList list{};
    list.mNumberBuffers = 1;
    list.mBuffers[0] = {channels, bytes, p};
    return list;
}

struct TwoPlanes {
    uint32_t count = 2;
    AudioBuffer buffers[2]{};
    AudioBufferList *List() { return reinterpret_cast<AudioBufferList *>(this); }
};

void SelectBuiltInIr(SpatialMode mode, bool low,
                     const float *&ll, const float *&lr, const float *&rl, const float *&rr) {
    if (mode == SpatialMode::Front) {
        ll = low ? kIR44_Front_LL : kIR48_Front_LL;
        lr = low ? kIR44_Front_LR : kIR48_Front_LR;
        rl = low ? kIR44_Front_RL : kIR48_Front_RL;
        rr = low ? kIR44_Front_RR : kIR48_Front_RR;
    } else {
        ll = low ? kIR44_Matrix_LL : kIR48_Matrix_LL;
        lr = low ? kIR44_Matrix_LR : kIR48_Matrix_LR;
        rl = low ? kIR44_Matrix_RL : kIR48_Matrix_RL;
        rr = low ? kIR44_Matrix_RR : kIR48_Matrix_RR;
    }
}

void ResetDefaults() {
    spatialOn = true;
    eqOn = false;
    boost = false;
    spatialMode = SpatialMode::Matrix;
    spatialMix = 1.0f;
    spatialGainDb = -2.5f;
    spatialWidth = 1.0f;
    hookMode = HookSelectionMode::Auto;
    for (int i = 1; i <= 5; ++i) allowedPipes[i] = true;
    UseBuiltInProfile();
}

void Impulse(SpatialMode mode, double rate) {
    ResetDefaults();
    spatialMode = mode;

    SpatialStreamProcessor dsp;
    const auto a = Asbd(rate, true);
    const unsigned n = SPATIAL_IR_LEN + 221;
    std::vector<float> samples(n * 2, 0);
    samples[0] = 0.45f;
    samples[1] = -0.19f;
    const unsigned sizes[] = {1, 257, 127, 33, 512, 128};
    unsigned part = 0;
    for (unsigned i = 0; i < n;) {
        const unsigned count = std::min(n - i, sizes[part++ % 6]);
        auto list = Interleaved(samples.data() + 2 * i, count * 8);
        dsp.ProcessAudioBufferList(&list, count, a);
        i += count;
    }
    const bool low = rate == 44100;
    const float *ll = nullptr, *lr = nullptr, *rl = nullptr, *rr = nullptr;
    SelectBuiltInIr(mode, low, ll, lr, rl, rr);
    float error = 0, peak = 0;
    const float gain = std::pow(10.0f, -2.5f / 20);
    for (unsigned i = 0; i < n; ++i) {
        const float l = i < SPATIAL_IR_LEN ? gain * (0.45f * ll[i] - 0.19f * rl[i]) : 0;
        const float r = i < SPATIAL_IR_LEN ? gain * (0.45f * lr[i] - 0.19f * rr[i]) : 0;
        Check(std::isfinite(samples[2 * i]) && std::isfinite(samples[2 * i + 1]), "finite convolution");
        error = std::max({error, std::fabs(samples[2 * i] - l), std::fabs(samples[2 * i + 1] - r)});
        peak = std::max(peak, std::fabs(samples[2 * i]));
    }
    Check(peak > 0.01f && error < 2e-6f, "both IR paths, including last partition");
    std::printf("Mode %d @ %.0f Hz impulse, maximum error %.3g\n", static_cast<int>(mode), rate, error);
}

void Transitions() {
    SpatialStreamProcessor shared;
    constexpr unsigned n = 367;
    // Change one property at a time, return to a previous format, then change the route alone.
    const AudioStreamBasicDescription sequence[] = {
        Asbd(48000, true), Asbd(44100, true), Asbd(44100, false),
        Asbd(44100, false, true), Asbd(48000, false, true), Asbd(48000, false, false, 2, 32),
        Asbd(44100, false, true, 2, 32), Asbd(48000, true, true), Asbd(48000, true), Asbd(48000, true)
    };
    unsigned step = 0;
    for (const auto &a : sequence) {
        SpatialStreamProcessor fresh;
        const auto fmt = PcmFormat::From(a);
        const uint64_t epoch = ++step == 10 ? 2 : 1;
        const auto run = [&](auto sample) {
            using T = decltype(sample);
            std::array<T, 2 * n> got{}, want{};
            for (unsigned i = 0; i < got.size(); ++i)
                got[i] = static_cast<T>(static_cast<int>(i % 19) - 9) * sample;
            want = got;
            auto apply = [&](SpatialStreamProcessor &dsp, auto &data) {
                if (fmt.planar) {
                    TwoPlanes p;
                    p.buffers[0] = {1, n * sizeof(T), data.data()};
                    p.buffers[1] = {1, n * sizeof(T), data.data() + n};
                    dsp.ProcessAudioBufferList(p.List(), n, fmt, epoch);
                } else {
                    auto list = Interleaved(data.data(), sizeof(data));
                    dsp.ProcessAudioBufferList(&list, n, fmt, epoch);
                }
            };
            apply(fresh, want);
            apply(shared, got);
            Check(got == want, "format/route change discards old FFT and EQ history");
            Check(std::any_of(got.begin(), got.end(), [](T x) { return x != 0; }), "transition produces audio");
        };
        if (fmt.type == SampleType::Float32) run(0.025f);
        else if (fmt.type == SampleType::Int16) run(int16_t{700});
        else run(int32_t{2000000});
    }
}

void Int32Reference(SpatialMode mode) {
    ResetDefaults();
    spatialMode = mode;

    SpatialStreamProcessor stream;
    const double gain = std::pow(10.0, -2.5 / 20);
    constexpr unsigned n = 768;
    constexpr int32_t impL = 1 << 28;
    constexpr int32_t impR = -(1 << 27);
    {
        const float *ll = nullptr, *lr = nullptr, *rl = nullptr, *rr = nullptr;
        SelectBuiltInIr(mode, false, ll, lr, rl, rr);
        std::array<int32_t, 2 * n> samples{};
        samples[0] = impL;
        samples[1] = impR;
        auto list = Interleaved(samples.data(), sizeof(samples));
        stream.ProcessAudioBufferList(&list, n, Asbd(48000, false, false, 2, 32));
        for (unsigned i = 0; i < n; ++i) {
            const long long wantL = std::llround(gain * (double(impL) * ll[i] + double(impR) * rl[i]));
            const long long wantR = std::llround(gain * (double(impL) * lr[i] + double(impR) * rr[i]));
            Check(std::llabs(static_cast<long long>(samples[2 * i]) - wantL) <= 8192, "Int32 interleaved left");
            Check(std::llabs(static_cast<long long>(samples[2 * i + 1]) - wantR) <= 8192, "Int32 interleaved right");
        }
    }
    {
        const float *ll = nullptr, *lr = nullptr, *rl = nullptr, *rr = nullptr;
        SelectBuiltInIr(mode, true, ll, lr, rl, rr);
        std::array<int32_t, n> left{}, right{};
        left[0] = impL;
        right[0] = impR;
        TwoPlanes p;
        p.buffers[0] = {1, sizeof(left), left.data()};
        p.buffers[1] = {1, sizeof(right), right.data()};
        stream.ProcessAudioBufferList(p.List(), n, Asbd(44100, false, true, 2, 32));
        for (unsigned i = 0; i < n; ++i) {
            const long long wantL = std::llround(gain * (double(impL) * ll[i] + double(impR) * rl[i]));
            const long long wantR = std::llround(gain * (double(impL) * lr[i] + double(impR) * rr[i]));
            Check(std::llabs(static_cast<long long>(left[i]) - wantL) <= 8192, "Int32 planar left");
            Check(std::llabs(static_cast<long long>(right[i]) - wantR) <= 8192, "Int32 planar right");
        }
    }
}

void MonoAndRates() {
    constexpr unsigned n = 320;
    const double eqRates[] = {16000.0, 24000.0, 96000.0, 192000.0};
    ResetDefaults();
    spatialOn = true;
    eqOn = false;
    boost = false;
    for (double rate : eqRates) {
        SpatialStreamProcessor dsp;
        std::array<float, 2 * n> samples{}, orig{};
        for (unsigned i = 0; i < samples.size(); ++i)
            samples[i] = 0.1f * std::sin(0.05f * static_cast<float>(i));
        orig = samples;
        auto list = Interleaved(samples.data(), sizeof(samples));
        dsp.ProcessAudioBufferList(&list, n, PcmFormat::From(Asbd(rate, true)), 1);
        Check(samples == orig, "non-44.1/48k bypasses spatial when EQ is off");
    }

    spatialOn = true;
    eqOn = true;
    boost = true;
    for (double rate : {16000.0, 24000.0, 44100.0, 48000.0, 96000.0, 192000.0}) {
        SpatialStreamProcessor monoDsp;
        std::array<float, n> mono{}, origMono{};
        for (unsigned i = 0; i < n; ++i) mono[i] = 0.15f * std::sin(0.07f * static_cast<float>(i));
        origMono = mono;
        auto mlist = Interleaved(mono.data(), sizeof(mono), 1);
        monoDsp.ProcessAudioBufferList(&mlist, n, PcmFormat::From(Asbd(rate, true, false, 1)), 1);
        Check(std::all_of(mono.begin(), mono.end(), [](float v) { return std::isfinite(v); }), "mono EQ finite");
        Check(mono != origMono, "mono EQ modifies signal");
    }

    SpatialStreamProcessor shared;
    const AudioStreamBasicDescription chSeq[] = {
        Asbd(48000, true, false, 1), Asbd(48000, true, false, 2),
        Asbd(44100, false, false, 1, 16), Asbd(44100, false, false, 2, 32),
        Asbd(96000, true, false, 2), Asbd(192000, true, true, 2)
    };
    for (const auto &a : chSeq) {
        SpatialStreamProcessor fresh;
        const auto fmt = PcmFormat::From(a);
        const auto runCh = [&](auto sample) {
            using T = decltype(sample);
            std::vector<T> got(n * fmt.channels), want;
            for (size_t i = 0; i < got.size(); ++i)
                got[i] = static_cast<T>(static_cast<int>(i % 13) - 6) * sample;
            want = got;
            auto apply = [&](SpatialStreamProcessor &dsp, std::vector<T> &buf) {
                if (fmt.planar && fmt.channels == 2) {
                    TwoPlanes p;
                    p.buffers[0] = {1, n * static_cast<uint32_t>(sizeof(T)), buf.data()};
                    p.buffers[1] = {1, n * static_cast<uint32_t>(sizeof(T)), buf.data() + n};
                    dsp.ProcessAudioBufferList(p.List(), n, fmt, 1);
                } else {
                    auto list = Interleaved(buf.data(), static_cast<uint32_t>(buf.size() * sizeof(T)), fmt.channels);
                    dsp.ProcessAudioBufferList(&list, n, fmt, 1);
                }
            };
            apply(fresh, want);
            apply(shared, got);
            Check(got == want, "mono/stereo and EQ-rate transitions match fresh processor");
        };
        if (fmt.type == SampleType::Float32) runCh(0.02f);
        else if (fmt.type == SampleType::Int16) runCh(int16_t{500});
        else runCh(int32_t{1500000});
    }
}

void MultiBlockContinuity() {
    SpatialStreamProcessor shared;
    const unsigned blockSizes[] = {300, 512, 384};
    struct Phase { AudioStreamBasicDescription asbd; uint64_t route; };
    const Phase phases[] = {
        {Asbd(48000, true), 1},
        {Asbd(44100, false), 1},
        {Asbd(48000, false, false, 2, 32), 2},
        {Asbd(48000, true, true), 3}
    };
    for (const auto &ph : phases) {
        SpatialStreamProcessor fresh;
        const auto fmt = PcmFormat::From(ph.asbd);
        for (unsigned blk : blockSizes) {
            const auto runBlk = [&](auto sample) {
                using T = decltype(sample);
                std::vector<T> got(blk * 2), want;
                for (size_t i = 0; i < got.size(); ++i)
                    got[i] = static_cast<T>(static_cast<int>(i % 17) - 8) * sample;
                want = got;
                auto apply = [&](SpatialStreamProcessor &dsp, std::vector<T> &buf) {
                    if (fmt.planar) {
                        TwoPlanes p;
                        p.buffers[0] = {1, blk * static_cast<uint32_t>(sizeof(T)), buf.data()};
                        p.buffers[1] = {1, blk * static_cast<uint32_t>(sizeof(T)), buf.data() + blk};
                        dsp.ProcessAudioBufferList(p.List(), blk, fmt, ph.route);
                    } else {
                        auto list = Interleaved(buf.data(), static_cast<uint32_t>(buf.size() * sizeof(T)));
                        dsp.ProcessAudioBufferList(&list, blk, fmt, ph.route);
                    }
                };
                apply(fresh, want);
                apply(shared, got);
                Check(got == want, "multi-block (>256) continuity matches fresh phase processor");
                Check(std::any_of(got.begin(), got.end(), [](T v) { return v != 0; }), "multi-block output non-silent");
                if constexpr (std::is_same_v<T, float>) {
                    Check(std::all_of(got.begin(), got.end(), [](float v) { return std::isfinite(v); }), "multi-block float finite");
                }
            };
            if (fmt.type == SampleType::Float32) runBlk(0.03f);
            else if (fmt.type == SampleType::Int16) runBlk(int16_t{650});
            else runBlk(int32_t{2200000});
        }
    }
}

void TuningAndCustomProfileTests() {
    ResetDefaults();

    // 1. Mix = 0.0 preserves unity dry passthrough regardless of OutputGainDb.
    {
        spatialMix = 0.0f;
        spatialGainDb = -6.0f;
        SpatialStreamProcessor dsp;
        std::array<float, 256> l{}, r{}, origL{}, origR{};
        for (size_t i = 0; i < l.size(); ++i) {
            l[i] = 0.25f * std::sin(0.08f * static_cast<float>(i));
            r[i] = -0.18f * std::cos(0.05f * static_cast<float>(i));
        }
        origL = l;
        origR = r;
        dsp.ProcessNonInterleavedFloat32(l.data(), r.data(), 256, 48000.0, true, CurrentDspParamsFromConfig());
        float maxDiff = 0.0f;
        for (size_t i = 0; i < l.size(); ++i) {
            maxDiff = std::max({maxDiff, std::fabs(l[i] - origL[i]), std::fabs(r[i] - origR[i])});
        }
        Check(maxDiff < 1e-6f, "mix=0 preserves unity dry signal");
    }

    // 2. Width scaling modifies Side energy while keeping Mid invariant.
    {
        ResetDefaults();
        SpatialStreamProcessor dsp1, dspWide;
        std::array<float, 256> l1{}, r1{}, lW{}, rW{};
        l1[0] = 0.4f;
        r1[0] = -0.2f;
        lW = l1;
        rW = r1;

        SpatialDspParams pNorm = CurrentDspParamsFromConfig();
        SpatialDspParams pWide = pNorm;
        pWide.width = 1.6f;

        dsp1.ProcessNonInterleavedFloat32(l1.data(), r1.data(), 256, 48000.0, true, pNorm);
        dspWide.ProcessNonInterleavedFloat32(lW.data(), rW.data(), 256, 48000.0, true, pWide);

        float maxMidErr = 0.0f, maxSideErr = 0.0f;
        for (size_t i = 0; i < 256; ++i) {
            const float mid1 = 0.5f * (l1[i] + r1[i]);
            const float midW = 0.5f * (lW[i] + rW[i]);
            const float side1 = 0.5f * (l1[i] - r1[i]);
            const float sideW = 0.5f * (lW[i] - rW[i]);
            maxMidErr = std::max(maxMidErr, std::fabs(mid1 - midW));
            maxSideErr = std::max(maxSideErr, std::fabs(sideW - side1 * 1.6f));
        }
        Check(maxMidErr < 1e-5f && maxSideErr < 1e-5f, "Spatial Width scales Side and preserves Mid");
    }

    // 3. NeedsProcessing respects EQ-only mode when Spatial is OFF.
    {
        ResetDefaults();
        SpatialStreamProcessor dsp;
        spatialOn = false;
        eqOn = true;
        boost = true;
        Check(dsp.NeedsProcessing(true), "NeedsProcessing true when Spatial OFF and EQ ON");
        Check(!dsp.NeedsProcessing(false), "NeedsProcessing false when route/pipeline disallowed");

        std::array<float, 256> l{}, r{}, origL{};
        for (size_t i = 0; i < 256; ++i) l[i] = r[i] = 0.1f * std::sin(0.06f * static_cast<float>(i));
        origL = l;
        dsp.ProcessNonInterleavedFloat32(l.data(), r.data(), 256, 48000.0, true, CurrentDspParamsFromConfig());
        Check(l != origL, "6-arg ProcessNonInterleavedFloat32 runs EQ when Spatial is OFF");

        eqOn = false;
        Check(!dsp.NeedsProcessing(true), "NeedsProcessing false when both Spatial and EQ are OFF");
    }

    // 4. Custom WAV HRIR loading via WavLoader + Convolver hot-swap matches built-in Matrix 48k.
    {
        ResetDefaults();
        Check(!HasLoadedCustomProfile(), "initially no custom HRIR loaded");
        std::string err;
        Check(LoadCustomWavProfile("assets/Apple_Pro2_Stereo.wav", err), "load 14-ch Apple_Pro2_Stereo.wav custom profile");
        Check(HasLoadedCustomProfile(), "HasLoadedCustomProfile true after load");
        Check(UseCustomProfile(), "UseCustomProfile activates loaded custom HRIR");

        SpatialStreamProcessor customDsp, builtInDsp;
        std::array<float, 512> cL{}, cR{}, bL{}, bR{};
        cL[0] = bL[0] = 0.45f;
        cR[0] = bR[0] = -0.19f;
        customDsp.ProcessNonInterleavedFloat32(cL.data(), cR.data(), 512, 48000.0);

        UseBuiltInProfile();
        builtInDsp.ProcessNonInterleavedFloat32(bL.data(), bR.data(), 512, 48000.0);

        float maxDiff = 0.0f;
        for (size_t i = 0; i < 512; ++i) {
            maxDiff = std::max({maxDiff, std::fabs(cL[i] - bL[i]), std::fabs(cR[i] - bR[i])});
        }
        Check(maxDiff < 5e-5f, "custom WAV 14-ch HeSuVi matches built-in Matrix 48k");
    }
}

void BridgeTimedQueueTests() {
    BridgeTimedQueue q;
    Check(!q.HasQueuedAudio() && q.BufferedFrames() == 0, "BridgeTimedQueue starts empty");

    std::array<float, 256> inL{}, inR{};
    for (size_t i = 0; i < 256; ++i) {
        inL[i] = 0.001f * static_cast<float>(i + 1);
        inR[i] = -0.001f * static_cast<float>(i + 1);
    }
    q.Push(1.0, 48000.0, inL.data(), inR.data(), 256);
    Check(q.HasQueuedAudio() && q.BufferedFrames() == 256, "BridgeTimedQueue tracks pushed frames");

    // Future PTS (>80ms ahead) waits silently.
    std::array<float, 128> outL{}, outR{};
    bool hadAudio = true;
    q.PullFrames(0.5, 1.0, outL.data(), outR.data(), 128, 48000.0, &hadAudio);
    Check(!hadAudio && q.BufferedFrames() == 256, "BridgeTimedQueue holds future chunks");

    // Aligned direct pull returns exact samples.
    q.PullFrames(1.0, 1.0, outL.data(), outR.data(), 128, 48000.0, &hadAudio);
    Check(hadAudio && std::fabs(outL[0] - inL[0]) < 1e-6f && std::fabs(outR[127] - inR[127]) < 1e-6f,
          "BridgeTimedQueue direct copy aligns samples");
    Check(q.BufferedFrames() == 128, "BridgeTimedQueue decrements buffered frames");

    // Partial FlushFromTime trims tail cleanly.
    q.Push(1.0 + 256.0 / 48000.0, 48000.0, inL.data(), inR.data(), 256);
    q.FlushFromTime(1.0 + 256.0 / 48000.0);
    Check(q.BufferedFrames() == 128, "BridgeTimedQueue FlushFromTime drops later chunks");

    q.FlushAll();
    Check(!q.HasQueuedAudio() && q.BufferedFrames() == 0, "BridgeTimedQueue FlushAll clears queue");
}

void PipelineCoordinatorTests() {
    ResetDefaults();
    AudioPipelineKind kind = AudioPipelineKind::AudioUnit;
    bool streaming = true;
    PipelineCoordinator::GetStatus(&kind, &streaming);
    Check(kind == AudioPipelineKind::None && !streaming, "initial pipeline status None/Idle");

    PipelineCoordinator::RegisterStream(AudioPipelineKind::AudioUnit);
    Check(PipelineCoordinator::TryAcquire(AudioPipelineKind::AudioUnit), "AudioUnit acquires lock");
    PipelineCoordinator::GetStatus(&kind, &streaming);
    Check(kind == AudioPipelineKind::AudioUnit && streaming, "GetStatus reports AudioUnit Streaming");
    Check(!PipelineCoordinator::TryAcquire(AudioPipelineKind::AVPlayer), "AVPlayer blocked while AudioUnit active");

    {
        ScopedDspGuard outer;
        Check(outer.entered, "outer ScopedDspGuard enters");
        {
            ScopedDspGuard inner;
            Check(!inner.entered, "nested ScopedDspGuard re-entrancy blocked");
        }
        Check(outer.entered, "outer guard still active");
    }
    {
        ScopedDspGuard after;
        Check(after.entered, "ScopedDspGuard re-arms after exit");
    }

    // Disallowing active owner lets another allowed pipeline (SampleBufferRenderer) take over immediately.
    allowedPipes[static_cast<int>(AudioPipelineKind::AudioUnit)] = false;
    PipelineCoordinator::RegisterStream(AudioPipelineKind::SampleBufferRenderer);
    Check(PipelineCoordinator::TryAcquire(AudioPipelineKind::SampleBufferRenderer),
          "SampleBufferRenderer takes over immediately when AudioUnit disallowed");
    Check(PipelineCoordinator::ActivePipeline() == AudioPipelineKind::SampleBufferRenderer,
          "ActivePipeline is SampleBufferRenderer");

    // Unregistering SampleBufferRenderer frees AudioUnitBridge immediately.
    PipelineCoordinator::UnregisterStream(AudioPipelineKind::SampleBufferRenderer);
    Check(PipelineCoordinator::ActivePipeline() == AudioPipelineKind::None, "UnregisterStream releases SBR lock");

    PipelineCoordinator::RegisterStream(AudioPipelineKind::AudioUnitBridge);
    Check(PipelineCoordinator::TryAcquire(AudioPipelineKind::AudioUnitBridge), "AudioUnitBridge acquires lock");
    Check(PipelineCoordinator::ActivePipeline() == AudioPipelineKind::AudioUnitBridge, "ActivePipeline is AudioUnitBridge");
    PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioUnitBridge);
    Check(PipelineCoordinator::ActivePipeline() == AudioPipelineKind::None, "UnregisterStream releases Bridge lock");

    allowedPipes[static_cast<int>(AudioPipelineKind::AudioUnit)] = true;
    PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioUnit);

    PipelineCoordinator::RegisterStream(AudioPipelineKind::AVPlayer);
    Check(PipelineCoordinator::TryAcquire(AudioPipelineKind::AVPlayer), "AVPlayer acquires after unregister");
    std::this_thread::sleep_for(std::chrono::milliseconds(1650));
    PipelineCoordinator::RegisterStream(AudioPipelineKind::AudioQueue);
    Check(PipelineCoordinator::TryAcquire(AudioPipelineKind::AudioQueue), "AudioQueue takes over after 1.5s idle");
    Check(PipelineCoordinator::ActivePipeline() == AudioPipelineKind::AudioQueue, "ActivePipeline is AudioQueue");

    PipelineCoordinator::UnregisterStream(AudioPipelineKind::AVPlayer);
    PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioQueue);
    Check(PipelineCoordinator::ActivePipeline() == AudioPipelineKind::None, "cleanup resets ActivePipeline to None");

    // Burst-queued SampleBufferRenderer lease holds streaming status & lock across >1.5s burst gaps,
    // and ClearLease releases the extended lease so idle/takeover resumes cleanly.
    PipelineCoordinator::RegisterStream(AudioPipelineKind::SampleBufferRenderer);
    PipelineCoordinator::RegisterStream(AudioPipelineKind::AudioQueue);
    Check(PipelineCoordinator::TryAcquire(AudioPipelineKind::SampleBufferRenderer),
          "SampleBufferRenderer acquires for lease test");
    PipelineCoordinator::ExtendLease(AudioPipelineKind::SampleBufferRenderer, 3000000000ULL);
    std::this_thread::sleep_for(std::chrono::milliseconds(1650));
    PipelineCoordinator::GetStatus(&kind, &streaming);
    Check(kind == AudioPipelineKind::SampleBufferRenderer && streaming,
          "ExtendLease keeps SampleBufferRenderer streaming past 1.5s");
    Check(!PipelineCoordinator::TryAcquire(AudioPipelineKind::AudioQueue),
          "AudioQueue blocked while SampleBufferRenderer lease active");

    PipelineCoordinator::ClearLease(AudioPipelineKind::SampleBufferRenderer);
    PipelineCoordinator::GetStatus(&kind, &streaming);
    Check(kind == AudioPipelineKind::SampleBufferRenderer && !streaming,
          "ClearLease expires burst lease immediately when >1.5s since last audio");
    Check(PipelineCoordinator::TryAcquire(AudioPipelineKind::AudioQueue),
          "AudioQueue takes over after ClearLease");
    PipelineCoordinator::UnregisterStream(AudioPipelineKind::SampleBufferRenderer);
    PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioQueue);
    Check(PipelineCoordinator::ActivePipeline() == AudioPipelineKind::None, "lease test cleanup resets None");

    // Switching Auto -> ForceBridge mid-song: ClearLease enables immediate 0ms handoff to AudioUnitBridge.
    PipelineCoordinator::RegisterStream(AudioPipelineKind::SampleBufferRenderer);
    PipelineCoordinator::RegisterStream(AudioPipelineKind::AudioUnitBridge);
    Check(PipelineCoordinator::TryAcquire(AudioPipelineKind::SampleBufferRenderer), "SBR acquires before bridge switch");
    PipelineCoordinator::ExtendLease(AudioPipelineKind::SampleBufferRenderer, 6000000000ULL);
    PipelineCoordinator::ClearLease(AudioPipelineKind::SampleBufferRenderer);
    Check(PipelineCoordinator::TryAcquire(AudioPipelineKind::AudioUnitBridge),
          "AudioUnitBridge takes over immediately after ClearLease");
    PipelineCoordinator::UnregisterStream(AudioPipelineKind::SampleBufferRenderer);
    PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioUnitBridge);
    Check(PipelineCoordinator::ActivePipeline() == AudioPipelineKind::None, "bridge handoff cleanup resets None");
}

void IntegerReference(SpatialMode mode) {
    ResetDefaults();
    spatialMode = mode;

    SpatialStreamProcessor stream;
    for (auto rate : {48000, 44100, 48000}) {
        const unsigned n = 768;
        std::array<int16_t, n> left{}, right{};
        left[0] = 8192;
        right[0] = -4096;
        TwoPlanes p;
        p.buffers[0] = {1, sizeof(left), left.data()};
        p.buffers[1] = {1, sizeof(right), right.data()};
        stream.ProcessAudioBufferList(p.List(), n, Asbd(rate, false, true));
        const float *ll = nullptr, *lr = nullptr, *rl = nullptr, *rr = nullptr;
        SelectBuiltInIr(mode, rate == 44100, ll, lr, rl, rr);
        const double gain = std::pow(10.0, -2.5 / 20);
        for (unsigned i = 0; i < n; ++i) {
            Check(std::abs(left[i] - std::lround(gain * (8192 * ll[i] - 4096 * rl[i]))) <= 1, "Int16 left within one LSB");
            Check(std::abs(right[i] - std::lround(gain * (8192 * lr[i] - 4096 * rr[i]))) <= 1, "Int16 right within one LSB");
        }
    }
}

void Publication() {
    PublishedFormats store;
    auto a = PcmFormat::From(Asbd(48000, true)), b = PcmFormat::From(Asbd(44100, false));
    store.Publish(store.Requested(), a, b);
    auto pulled = store.Read(true, 10);
    Check(store.Current(pulled, 10) && pulled.pcm == a && store.Read(false, 10).pcm == b, "separate bus scopes");
    Check(!store.Current(pulled, 0) && !store.Current(pulled, 11), "route changed during render");
    store.Invalidate();
    Check(!store.Current(pulled, 10), "invalid while ASBD reloads");
    store.Publish(store.Requested(), b);
    store.Invalidate();
    store.Publish(store.Requested(), a);
    Check(!store.Current(pulled, 10), "A-B-A during render");
}

void Rejections() {
    ResetDefaults();
    auto base = Asbd(48000, true);
    auto a = base;
    a.mFormatID = 0;
    Check(PcmFormat::From(a).type == SampleType::Unsupported, "compressed packet bypass");
    a = base;
    a.mFormatFlags |= kAudioFormatFlagIsBigEndian;
    Check(PcmFormat::From(a).type == SampleType::Unsupported, "big endian bypass");
    a = base;
    a.mSampleRate = std::numeric_limits<double>::quiet_NaN();
    Check(PcmFormat::From(a).type == SampleType::Unsupported, "unknown rate bypass");
    a = Asbd(48000, false);
    a.mBytesPerFrame = a.mBytesPerPacket = 8;
    Check(PcmFormat::From(a).type == SampleType::Unsupported, "padded int16 bypass");
    a = Asbd(48000, false, false, 2, 32);
    a.mFormatFlags |= (24u << 7);
    Check(PcmFormat::From(a).type == SampleType::Unsupported, "fixed point bypass");
    SpatialStreamProcessor dsp;
    std::array<float, 32> data{}, before{};
    data.fill(0.25f);
    before = data;
    auto list = Interleaved(data.data(), sizeof(data) - 1);
    dsp.ProcessAudioBufferList(&list, 16, base);
    Check(data == before, "short interleaved buffer remains intact");
    auto planar = PcmFormat::From(Asbd(44100, true, true));
    TwoPlanes p;
    p.buffers[0] = {1, 64, data.data()};
    p.buffers[1] = {1, 60, data.data() + 16};
    dsp.ProcessAudioBufferList(p.List(), 16, planar, 1);
    Check(data == before, "short second plane leaves both intact");
    p.buffers[1] = {1, 64, data.data() + 1};
    Check(!planar.Fits(p.List(), 16), "overlapping planes bypass");
    Check(!PcmFormat::From(base).Fits(&list, UINT32_MAX), "oversized frame count bypass");
}

} // namespace

int main() {
    for (SpatialMode mode : {SpatialMode::Matrix, SpatialMode::Front}) {
        Impulse(mode, 48000);
        Impulse(mode, 44100);
        IntegerReference(mode);
        Int32Reference(mode);
    }
    Publication();
    ResetDefaults();
    eqOn = boost = true;
    Transitions();
    MonoAndRates();
    MultiBlockContinuity();
    Rejections();
    TuningAndCustomProfileTests();
    BridgeTimedQueueTests();
    PipelineCoordinatorTests();
    std::printf("Unified Matrix+Front DSP suite: %u checks passed\n", checks);
}
