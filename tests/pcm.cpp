#include "SpatialEngine.h"
#include "ir_data.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <vector>

namespace {
bool spatialOn = true, eqOn = false, boost = false;
unsigned checks = 0;
void Check(bool ok, const char *what) {
    ++checks;
    if (!ok) { std::fprintf(stderr, "FAILED: %s\n", what); std::exit(1); }
}
}
namespace spatial {
// Only the UI preference store is substituted. The PCM adapter, FFT, convolution,
// conversion and biquad under test are the same translation units the dylib uses.
bool EQSettingsStore::IsSpatialEnabled() { return spatialOn; }
bool EQSettingsStore::IsEQEnabled() { return eqOn; }
bool EQSettingsStore::TryReadSnapshot(uint64_t &rev, bool &on, float &pre, float (&g)[kEQBandCount]) {
    rev = boost ? 4 : 2; on = eqOn; pre = 0;
    std::fill_n(g, kEQBandCount, 0.0f);
    if (boost) g[4] = 6.0f;
    return true;
}
}
using namespace spatial;
namespace {
AudioStreamBasicDescription Asbd(double rate, bool floating, bool planar = false, unsigned channels = 2, unsigned bits = 0) {
    AudioStreamBasicDescription a{};
    a.mSampleRate = rate; a.mFormatID = kAudioFormatLinearPCM; a.mChannelsPerFrame = channels;
    a.mFormatFlags = (floating ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger) | kAudioFormatFlagIsPacked;
    if (planar) a.mFormatFlags |= kAudioFormatFlagIsNonInterleaved;
    a.mBitsPerChannel = bits ? bits : (floating ? 32 : 16);
    a.mBytesPerFrame = a.mBytesPerPacket = (a.mBitsPerChannel / 8) * (planar ? 1 : channels);
    a.mFramesPerPacket = 1;
    return a;
}
AudioBufferList Interleaved(void *p, uint32_t bytes) {
    AudioBufferList list{};
    list.mNumberBuffers = 1; list.mBuffers[0] = {2, bytes, p}; return list;
}
struct TwoPlanes {
    uint32_t count = 2;
    AudioBuffer buffers[2]{};
    AudioBufferList *List() { return reinterpret_cast<AudioBufferList *>(this); }
};

void Impulse(double rate) {
    SpatialStreamProcessor dsp;
    const auto a = Asbd(rate, true);
    const unsigned n = SPATIAL_IR_LEN + 221;
    std::vector<float> samples(n * 2, 0);
    samples[0] = 0.45f; samples[1] = -0.19f;
    const unsigned sizes[] = {1, 257, 127, 33, 512, 128};
    unsigned part = 0;
    for (unsigned i = 0; i < n;) {
        const unsigned count = std::min(n - i, sizes[part++ % 6]);
        auto list = Interleaved(samples.data() + 2 * i, count * 8);
        dsp.ProcessAudioBufferList(&list, count, a);
        i += count;
    }
    const bool low = rate == 44100;
    const float *ll = low ? kIR44_LL : kIR48_LL, *rl = low ? kIR44_RL : kIR48_RL;
    const float *lr = low ? kIR44_LR : kIR48_LR, *rr = low ? kIR44_RR : kIR48_RR;
    float error = 0, peak = 0;
    const float gain = std::pow(10.0f, -2.5f / 20);
    for (unsigned i = 0; i < n; ++i) {
        const float l = i < SPATIAL_IR_LEN ? gain * (0.45f * ll[i] - 0.19f * rl[i]) : 0;
        const float r = i < SPATIAL_IR_LEN ? gain * (0.45f * lr[i] - 0.19f * rr[i]) : 0;
        Check(std::isfinite(samples[2*i]) && std::isfinite(samples[2*i+1]), "finite convolution");
        error = std::max({error, std::fabs(samples[2*i] - l), std::fabs(samples[2*i+1] - r)});
        peak = std::max(peak, std::fabs(samples[2*i]));
    }
    Check(peak > 0.01f && error < 2e-6f, "both IR paths, including last partition");
    std::printf("%.0f Hz impulse, maximum error %.3g\n", rate, error);
}

void Transitions() {
    SpatialStreamProcessor shared;
    constexpr unsigned n = 367;
    // Change one property at a time, return to a previous format, then change the route alone.
    const AudioStreamBasicDescription sequence[] = {Asbd(48000,true), Asbd(44100,true), Asbd(44100,false),
        Asbd(44100,false,true), Asbd(48000,false,true), Asbd(48000,true,true), Asbd(48000,true), Asbd(48000,true)};
    unsigned step = 0;
    for (const auto &a : sequence) {
        SpatialStreamProcessor fresh;
        const auto fmt = PcmFormat::From(a);
        const uint64_t epoch = ++step == 8 ? 2 : 1;
        const auto run = [&](auto sample) {
            using T = decltype(sample);
            std::array<T, 2*n> got{}, want{};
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
            apply(fresh, want); apply(shared, got);
            Check(got == want, "format/route change discards old FFT and EQ history");
            Check(std::any_of(got.begin(), got.end(), [](T x){return x != 0;}), "transition produces audio");
        };
        if (fmt.type == SampleType::Float32) run(0.025f);
        else run(int16_t{700});
    }
}

void IntegerReference() {
    SpatialStreamProcessor stream;
    for (auto rate : {48000, 44100, 48000}) {
        const unsigned n = 768;
        std::array<int16_t, n> left{}, right{};
        left[0] = 8192; right[0] = -4096;
        TwoPlanes p;
        p.buffers[0] = {1, sizeof(left), left.data()}; p.buffers[1] = {1, sizeof(right), right.data()};
        stream.ProcessAudioBufferList(p.List(), n, Asbd(rate, false, true));
        const auto *ll = rate == 48000 ? kIR48_LL : kIR44_LL, *lr = rate == 48000 ? kIR48_LR : kIR44_LR;
        const auto *rl = rate == 48000 ? kIR48_RL : kIR44_RL, *rr = rate == 48000 ? kIR48_RR : kIR44_RR;
        const double gain = std::pow(10.0, -2.5 / 20);
        for (unsigned i = 0; i < n; ++i) {
            Check(std::abs(left[i] - std::lround(gain * (8192 * ll[i] - 4096 * rl[i]))) <= 1, "Int16 left within one LSB");
            Check(std::abs(right[i] - std::lround(gain * (8192 * lr[i] - 4096 * rr[i]))) <= 1, "Int16 right within one LSB");
        }
    }
}
void Publication() {
    PublishedFormats store;
    auto a = PcmFormat::From(Asbd(48000,true)), b = PcmFormat::From(Asbd(44100,false));
    store.Publish(store.Requested(), a, b);
    auto pulled = store.Read(true, 10);
    Check(store.Current(pulled, 10) && pulled.pcm == a && store.Read(false, 10).pcm == b, "separate bus scopes");
    Check(!store.Current(pulled, 0) && !store.Current(pulled, 11), "route changed during render");
    store.Invalidate();
    Check(!store.Current(pulled, 10), "invalid while ASBD reloads");
    store.Publish(store.Requested(), b); store.Invalidate(); store.Publish(store.Requested(), a);
    Check(!store.Current(pulled, 10), "A-B-A during render");
}
void Rejections() {
    auto base = Asbd(48000,true);
    auto a = base; a.mFormatID = 0;
    Check(PcmFormat::From(a).type == SampleType::Unsupported, "compressed packet bypass");
    a = base; a.mFormatFlags |= kAudioFormatFlagIsBigEndian;
    Check(PcmFormat::From(a).type == SampleType::Unsupported, "big endian bypass");
    a = base; a.mSampleRate = std::numeric_limits<double>::quiet_NaN();
    Check(PcmFormat::From(a).type == SampleType::Unsupported, "unknown rate bypass");
    a = Asbd(48000,false); a.mBytesPerFrame = a.mBytesPerPacket = 8;
    Check(PcmFormat::From(a).type == SampleType::Unsupported, "padded int16 bypass");
    a = Asbd(48000,false,false,2,32); a.mFormatFlags |= (24u << 7);
    Check(PcmFormat::From(a).type == SampleType::Unsupported, "fixed point bypass");
    SpatialStreamProcessor dsp;
    std::array<float, 32> data{}, before{};
    data.fill(0.25f); before = data;
    auto list = Interleaved(data.data(), sizeof(data) - 1);
    dsp.ProcessAudioBufferList(&list, 16, base);
    Check(data == before, "short interleaved buffer remains intact");
    auto planar = PcmFormat::From(Asbd(44100,true,true));
    TwoPlanes p; p.buffers[0] = {1,64,data.data()}; p.buffers[1] = {1,60,data.data()+16};
    dsp.ProcessAudioBufferList(p.List(),16,planar,1);
    Check(data == before, "short second plane leaves both intact");
    p.buffers[1] = {1,64,data.data()+1};
    Check(!planar.Fits(p.List(),16), "overlapping planes bypass");
    Check(!PcmFormat::From(base).Fits(&list,UINT32_MAX), "oversized frame count bypass");
}
}

int main() {
    Impulse(48000); Impulse(44100); IntegerReference(); Publication();
    eqOn = boost = true; Transitions(); Rejections();
    std::printf("Matrix/Front mode %d: %u checks passed\n", SPATIAL_MODE, checks);
}
