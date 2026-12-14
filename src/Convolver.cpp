#include "Convolver.h"
#include "WavLoader.h"
#include "ir_data.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <complex>
#include <mutex>
#include <thread>
#include <vector>

namespace spatial {
namespace {

// The first block of the impulse is evaluated directly. Every remaining partition
// starts at least one block later, so its FFT result is ready before it is needed.
constexpr unsigned block = 128;
constexpr unsigned fftSize = 2 * block;
constexpr unsigned bins = block + 1;
constexpr unsigned tails = (SPATIAL_IR_LEN - 1) / block;
using Complex = std::complex<float>;
using Transform = std::array<Complex, fftSize>;
using Spectrum = std::array<Complex, bins>;

struct Fft {
    std::array<Complex, block> roots{};
    std::array<unsigned, fftSize> reversed{};

    Fft() {
        for (unsigned k = 0; k < block; ++k) {
            const double angle = -6.2831853071795864769 * k / fftSize;
            roots[k] = {static_cast<float>(std::cos(angle)), static_cast<float>(std::sin(angle))};
        }
        for (unsigned k = 1; k < fftSize; ++k)
            reversed[k] = (reversed[k / 2] / 2) + (k & 1) * block;
    }

    void Run(Transform &v, bool inverse) const {
        for (unsigned i = 0; i < fftSize; ++i)
            if (i < reversed[i]) std::swap(v[i], v[reversed[i]]);
        for (unsigned width = 2; width <= fftSize; width *= 2) {
            const unsigned half = width / 2;
            for (unsigned start = 0; start < fftSize; start += width) {
                for (unsigned j = 0; j < half; ++j) {
                    const Complex root = roots[j * (fftSize / width)];
                    const Complex even = v[start + j];
                    const Complex odd = v[start + j + half] * (inverse ? std::conj(root) : root);
                    v[start + j] = even + odd;
                    v[start + j + half] = even - odd;
                }
            }
        }
        if (inverse) for (auto &x : v) x *= 1.0f / fftSize;
    }
};

struct Filter {
    std::array<float, block> head{};
    std::array<Spectrum, tails> tail{};

    void Build(const float *ir, const Fft &fft) {
        for (unsigned i = 0; i < block; ++i) head[i] = ir[i];
        for (unsigned p = 0; p < tails; ++p) {
            Transform v{};
            const unsigned offset = (p + 1) * block;
            for (unsigned i = 0; i < block && offset + i < SPATIAL_IR_LEN; ++i) v[i] = ir[offset + i];
            fft.Run(v, false);
            std::copy_n(v.begin(), bins, tail[p].begin());
        }
    }
};

struct Filters {
    Filter ll, lr, rl, rr;

    void Build(const float *llIr, const float *lrIr, const float *rlIr, const float *rrIr, const Fft &fft) {
        ll.Build(llIr, fft);
        lr.Build(lrIr, fft);
        rl.Build(rlIr, fft);
        rr.Build(rrIr, fft);
    }
};

struct HrirProfile {
    uint64_t id = 0;
    Filters matrix48, matrix44;
    Filters front48, front44;
};

const Fft &SharedFft() {
    static const Fft fft;
    return fft;
}

const HrirProfile &BuiltInProfile() {
    static const HrirProfile profile = []() {
        HrirProfile p{};
        p.id = 1;
        const Fft &fft = SharedFft();
        p.matrix48.Build(kIR48_Matrix_LL, kIR48_Matrix_LR, kIR48_Matrix_RL, kIR48_Matrix_RR, fft);
        p.matrix44.Build(kIR44_Matrix_LL, kIR44_Matrix_LR, kIR44_Matrix_RL, kIR44_Matrix_RR, fft);
        p.front48.Build(kIR48_Front_LL, kIR48_Front_LR, kIR48_Front_RL, kIR48_Front_RR, fft);
        p.front44.Build(kIR44_Front_LL, kIR44_Front_LR, kIR44_Front_RL, kIR44_Front_RR, fft);
        return p;
    }();
    return profile;
}

// Lock-free reader / quiescent writer reclamation for hot-swapping custom HRIR profiles.
std::mutex gProfileWriteMutex;
std::atomic<uint32_t> gActiveReaders{0};
std::atomic<const HrirProfile *> gActiveProfile{nullptr};
std::atomic<const HrirProfile *> gCustomProfile{nullptr};
uint64_t gNextProfileId = 1;
std::vector<const HrirProfile *> gRetiredProfiles;

struct ScopedProfileRead {
    const HrirProfile *profile;

    ScopedProfileRead() {
        gActiveReaders.fetch_add(1, std::memory_order_seq_cst);
        const HrirProfile *p = gActiveProfile.load(std::memory_order_acquire);
        profile = p ? p : &BuiltInProfile();
    }

    ~ScopedProfileRead() {
        gActiveReaders.fetch_sub(1, std::memory_order_release);
    }

    ScopedProfileRead(const ScopedProfileRead &) = delete;
    ScopedProfileRead &operator=(const ScopedProfileRead &) = delete;
};

void TryReclaimRetiredLocked() {
    if (gRetiredProfiles.empty()) return;
    for (int attempt = 0; attempt < 40; ++attempt) {
        if (gActiveReaders.load(std::memory_order_seq_cst) == 0) {
            for (const HrirProfile *old : gRetiredProfiles) {
                delete old;
            }
            gRetiredProfiles.clear();
            return;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
}

inline float Clamp(float v, float lo, float hi) {
    if (!std::isfinite(v)) return lo;
    return std::max(lo, std::min(hi, v));
}

} // namespace

struct StereoConvolver::History {
    struct Channel {
        std::array<float, block> input{}, next{}, overlap{};
        std::array<Spectrum, tails> past{};
    } l, r;
    unsigned pos = 0, newest = 0, valid = 0;

    uint64_t lastProfileId = 0;
    SpatialMode lastMode = SpatialMode::Matrix;
    bool lastAt44100 = false;

    bool paramsInitialized = false;
    float smoothMix = 1.0f;
    float smoothWidth = 1.0f;
    float smoothGain = 1.0f;

    void ResetConvolution() {
        pos = newest = valid = 0;
        for (auto *ch : {&l, &r}) {
            ch->input.fill(0);
            ch->next.fill(0);
            ch->overlap.fill(0);
        }
    }

    void FinishBlock(const Filters &h, const Fft &fft) {
        Transform left{}, right{};
        std::copy(l.input.begin(), l.input.end(), left.begin());
        std::copy(r.input.begin(), r.input.end(), right.begin());
        fft.Run(left, false); fft.Run(right, false);
        std::copy_n(left.begin(), bins, l.past[newest].begin());
        std::copy_n(right.begin(), bins, r.past[newest].begin());
        left.fill({}); right.fill({});
        valid = std::min(valid + 1, tails);
        unsigned index = newest;
        for (unsigned p = 0; p < valid; ++p) {
            for (unsigned k = 0; k < bins; ++k) {
                const Complex a = l.past[index][k], b = r.past[index][k];
                left[k] += a * h.ll.tail[p][k] + b * h.rl.tail[p][k];
                right[k] += a * h.lr.tail[p][k] + b * h.rr.tail[p][k];
            }
            index = index == 0 ? tails - 1 : index - 1;
        }
        for (unsigned k = 1; k < block; ++k) {
            left[fftSize - k] = std::conj(left[k]);
            right[fftSize - k] = std::conj(right[k]);
        }
        fft.Run(left, true); fft.Run(right, true);
        for (unsigned i = 0; i < block; ++i) {
            l.next[i] = l.overlap[i] + left[i].real();
            r.next[i] = r.overlap[i] + right[i].real();
            l.overlap[i] = left[i + block].real();
            r.overlap[i] = right[i + block].real();
        }
        newest = (newest + 1) % tails;
    }
};

void InitializeSharedSpectra() {
    (void)SharedFft();
    const HrirProfile &builtIn = BuiltInProfile();
    const HrirProfile *expected = nullptr;
    gActiveProfile.compare_exchange_strong(expected, &builtIn, std::memory_order_release);
}

bool LoadCustomWavProfile(const char *path, std::string &outError) {
    InitializeSharedSpectra();
    LoadedHrirSet set;
    if (!LoadHrirWavFile(path, SPATIAL_IR_LEN, set, outError)) {
        return false;
    }

    auto *profile = new HrirProfile();
    const Fft &fft = SharedFft();
    profile->matrix48.Build(set.matrix48[0].data(), set.matrix48[1].data(),
                            set.matrix48[2].data(), set.matrix48[3].data(), fft);
    profile->matrix44.Build(set.matrix44[0].data(), set.matrix44[1].data(),
                            set.matrix44[2].data(), set.matrix44[3].data(), fft);
    profile->front48.Build(set.front48[0].data(), set.front48[1].data(),
                           set.front48[2].data(), set.front48[3].data(), fft);
    profile->front44.Build(set.front44[0].data(), set.front44[1].data(),
                           set.front44[2].data(), set.front44[3].data(), fft);

    std::lock_guard<std::mutex> lock(gProfileWriteMutex);
    profile->id = ++gNextProfileId;
    const HrirProfile *previousCustom = gCustomProfile.exchange(profile, std::memory_order_acq_rel);
    gActiveProfile.store(profile, std::memory_order_seq_cst);
    if (previousCustom) {
        gRetiredProfiles.push_back(previousCustom);
        TryReclaimRetiredLocked();
    }
    return true;
}

bool HasLoadedCustomProfile() {
    return gCustomProfile.load(std::memory_order_acquire) != nullptr;
}

bool UseCustomProfile() {
    InitializeSharedSpectra();
    const HrirProfile *custom = gCustomProfile.load(std::memory_order_acquire);
    if (!custom) return false;
    gActiveProfile.store(custom, std::memory_order_seq_cst);
    return true;
}

void UseBuiltInProfile() {
    InitializeSharedSpectra();
    gActiveProfile.store(&BuiltInProfile(), std::memory_order_seq_cst);
}

StereoConvolver::StereoConvolver() : history_(std::make_unique<History>()) {
    InitializeSharedSpectra();
}

StereoConvolver::~StereoConvolver() = default;

void StereoConvolver::Reset() {
    auto &s = *history_;
    s.ResetConvolution();
    s.lastProfileId = 0;
    s.paramsInitialized = false;
}

void StereoConvolver::Process(float *left, float *right, uint32_t frames, bool at44100) {
    SpatialDspParams defaults{};
    Process(left, right, frames, at44100, defaults);
}

void StereoConvolver::Process(float *left, float *right, uint32_t frames, bool at44100, const SpatialDspParams &params) {
    if (!left || !right || frames == 0) return;

    auto &s = *history_;
    const Fft &fft = SharedFft();
    ScopedProfileRead guard;
    const HrirProfile *profile = guard.profile;

    const SpatialMode mode = (params.mode == SpatialMode::Front) ? SpatialMode::Front : SpatialMode::Matrix;
    if (s.lastProfileId != profile->id || s.lastMode != mode || s.lastAt44100 != at44100) {
        if (s.lastProfileId != 0) {
            s.ResetConvolution();
        }
        s.lastProfileId = profile->id;
        s.lastMode = mode;
        s.lastAt44100 = at44100;
    }

    const Filters &h = (mode == SpatialMode::Front)
        ? (at44100 ? profile->front44 : profile->front48)
        : (at44100 ? profile->matrix44 : profile->matrix48);

    const float targetMix = Clamp(params.mix, 0.0f, 1.0f);
    const float targetWidth = Clamp(params.width, 0.5f, 1.8f);
    const float targetGainDb = Clamp(params.outputGainDb, -6.0f, 4.0f);
    const float targetGain = std::pow(10.0f, targetGainDb / 20.0f);

    if (!s.paramsInitialized) {
        s.smoothMix = targetMix;
        s.smoothWidth = targetWidth;
        s.smoothGain = targetGain;
        s.paramsInitialized = true;
    }

    const float alpha = at44100 ? (1.0f / 352.0f) : (1.0f / 384.0f); // ~8 ms one-pole smoother

    for (uint32_t i = 0; i < frames; ++i) {
        if (std::fabs(targetMix - s.smoothMix) > 1e-6f) {
            s.smoothMix += alpha * (targetMix - s.smoothMix);
        } else {
            s.smoothMix = targetMix;
        }
        if (std::fabs(targetWidth - s.smoothWidth) > 1e-6f) {
            s.smoothWidth += alpha * (targetWidth - s.smoothWidth);
        } else {
            s.smoothWidth = targetWidth;
        }
        if (std::fabs(targetGain - s.smoothGain) > 1e-6f) {
            s.smoothGain += alpha * (targetGain - s.smoothGain);
        } else {
            s.smoothGain = targetGain;
        }

        const float dryL = left[i];
        const float dryR = right[i];
        s.l.input[s.pos] = dryL;
        s.r.input[s.pos] = dryR;

        float wetL = s.l.next[s.pos];
        float wetR = s.r.next[s.pos];
        for (unsigned tap = 0; tap < block; ++tap) {
            const unsigned index = (s.pos + block - tap) % block;
            const float a = s.l.input[index], b = s.r.input[index];
            wetL += a * h.ll.head[tap] + b * h.rl.head[tap];
            wetR += a * h.lr.head[tap] + b * h.rr.head[tap];
        }

        if (std::fabs(s.smoothWidth - 1.0f) > 1e-6f) {
            const float mid = 0.5f * (wetL + wetR);
            const float side = 0.5f * (wetL - wetR) * s.smoothWidth;
            wetL = mid + side;
            wetR = mid - side;
        }

        wetL *= s.smoothGain;
        wetR *= s.smoothGain;

        const float mix = s.smoothMix;
        const float dry = 1.0f - mix;
        left[i] = dryL * dry + wetL * mix;
        right[i] = dryR * dry + wetR * mix;

        if (++s.pos == block) {
            s.pos = 0;
            s.FinishBlock(h, fft);
        }
    }
}

} // namespace spatial
