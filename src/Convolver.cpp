#include "Convolver.h"
#include "ir_data.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <complex>

#ifndef SPATIAL_HEADROOM_DB
#define SPATIAL_HEADROOM_DB (-2.5f)
#endif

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

    void Build(const float *ir, float gain, const Fft &fft) {
        for (unsigned i = 0; i < block; ++i) head[i] = ir[i] * gain;
        for (unsigned p = 0; p < tails; ++p) {
            Transform v{};
            const unsigned offset = (p + 1) * block;
            for (unsigned i = 0; i < block && offset + i < SPATIAL_IR_LEN; ++i) v[i] = ir[offset + i] * gain;
            fft.Run(v, false);
            std::copy_n(v.begin(), bins, tail[p].begin());
        }
    }
};

struct Filters { Filter ll, lr, rl, rr; };
struct Plans {
    Fft fft;
    Filters at48, at44;

    Plans() {
        const float gain = std::pow(10.0f, static_cast<float>(SPATIAL_HEADROOM_DB) / 20.0f);
        at48.ll.Build(kIR48_LL, gain, fft); at48.lr.Build(kIR48_LR, gain, fft);
        at48.rl.Build(kIR48_RL, gain, fft); at48.rr.Build(kIR48_RR, gain, fft);
        at44.ll.Build(kIR44_LL, gain, fft); at44.lr.Build(kIR44_LR, gain, fft);
        at44.rl.Build(kIR44_RL, gain, fft); at44.rr.Build(kIR44_RR, gain, fft);
    }
};

const Plans &SharedPlans() {
    static const Plans plan;
    return plan;
}
} // namespace

struct StereoConvolver::History {
    struct Channel {
        std::array<float, block> input{}, next{}, overlap{};
        std::array<Spectrum, tails> past{};
    } l, r;
    unsigned pos = 0, newest = 0, valid = 0;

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

void InitializeSharedSpectra() { (void)SharedPlans(); }

StereoConvolver::StereoConvolver() : history_(std::make_unique<History>()) { InitializeSharedSpectra(); }
StereoConvolver::~StereoConvolver() = default;

void StereoConvolver::Reset() {
    auto &s = *history_;
    s.pos = s.newest = s.valid = 0;
    for (auto *ch : {&s.l, &s.r}) {
        ch->input.fill(0); ch->next.fill(0); ch->overlap.fill(0);
    }
}

void StereoConvolver::Process(float *left, float *right, uint32_t frames, bool at44100) {
    auto &s = *history_;
    const auto &plan = SharedPlans();
    const auto &h = at44100 ? plan.at44 : plan.at48;
    for (uint32_t i = 0; i < frames; ++i) {
        s.l.input[s.pos] = left[i];
        s.r.input[s.pos] = right[i];
        float outL = s.l.next[s.pos], outR = s.r.next[s.pos];
        for (unsigned tap = 0; tap < block; ++tap) {
            const unsigned index = (s.pos + block - tap) % block;
            const float a = s.l.input[index], b = s.r.input[index];
            outL += a * h.ll.head[tap] + b * h.rl.head[tap];
            outR += a * h.lr.head[tap] + b * h.rr.head[tap];
        }
        left[i] = outL; right[i] = outR;
        if (++s.pos == block) {
            s.pos = 0;
            s.FinishBlock(h, plan.fft);
        }
    }
}

} // namespace spatial
