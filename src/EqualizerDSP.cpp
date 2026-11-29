#include "EqualizerEngine.h"

#include <cmath>
#include <cstring>

namespace spatial {
namespace { constexpr double kPi = 3.14159265358979323846; }

const float kEQBandFrequencies[kEQBandCount] = {
    31.25f, 62.5f, 125.0f, 250.0f, 500.0f,
    1000.0f, 2000.0f, 4000.0f, 8000.0f, 16000.0f
};

void EQStreamProcessor::Reset() {
    std::memset(delayL_, 0, sizeof(delayL_));
    std::memset(delayR_, 0, sizeof(delayR_));
}

void EQStreamProcessor::UpdateCoefficients(double sampleRate,
                                           float preampDb,
                                           const float (&gainsDb)[kEQBandCount]) {
    preampLinear_ = std::pow(10.0, static_cast<double>(preampDb) / 20.0);
    anyBandActive_ = false;

    const double maxCenterFreq = sampleRate * 0.45;

    for (int i = 0; i < kEQBandCount; ++i) {
        double *c = coefficients_[i];
        const double gainDb = static_cast<double>(gainsDb[i]);
        const double freq = static_cast<double>(kEQBandFrequencies[i]);

        if (std::fabs(gainDb) < 0.01 || freq >= maxCenterFreq) {
            // Unity pass-through section
            c[0] = 1.0;
            c[1] = 0.0;
            c[2] = 0.0;
            c[3] = 0.0;
            c[4] = 0.0;
            continue;
        }

        // Normalized peaking filter coefficients {b0, b1, b2, a1, a2}.
        const double A = std::pow(10.0, gainDb / 40.0);
        const double omega = (2.0 * kPi * freq) / sampleRate;
        const double sinW = std::sin(omega);
        const double cosW = std::cos(omega);
        const double alpha = sinW / (2.0 * static_cast<double>(kEQDefaultQ));

        const double a0 = 1.0 + alpha / A;
        const double invA0 = 1.0 / a0;

        c[0] = (1.0 + alpha * A) * invA0;
        c[1] = (-2.0 * cosW) * invA0;
        c[2] = (1.0 - alpha * A) * invA0;
        c[3] = (-2.0 * cosW) * invA0;
        c[4] = (1.0 - alpha / A) * invA0;
        anyBandActive_ = true;
    }

}


void EQStreamProcessor::ProcessChannel(float *samples, double *delay, uint32_t frames) {
    for (uint32_t i = 0; i < frames; ++i) {
        double x = samples[i] * preampLinear_;
        if (anyBandActive_) {
            for (int band = 0; band < kEQBandCount; ++band) {
                const double *c = coefficients_[band];
                double *z = delay + 2 * band;
                const double y = c[0] * x + z[0];
                z[0] = c[1] * x - c[3] * y + z[1];
                z[1] = c[2] * x - c[4] * y;
                x = y;
            }
        }
        samples[i] = static_cast<float>(x);
    }
    for (int i = 0; i < kDelayLen; ++i) if (std::fabs(delay[i]) < 1e-18) delay[i] = 0.0;
}

void EQStreamProcessor::Process(float *left, float *right, uint32_t frameCount, double sampleRate) {
    if (!left || frameCount == 0 || sampleRate < 8000.0 || sampleRate > 192000.0) {
        return;
    }

    const bool sampleRateChanged = sampleRate != lastSampleRate_;
    if (sampleRateChanged) {
        Reset();
    }

    uint64_t rev = 0;
    bool enabled = eqEnabled_;
    float preampDb = 0.0f;
    float gainsDb[kEQBandCount]{};
    if (EQSettingsStore::TryReadSnapshot(rev, enabled, preampDb, gainsDb)) {
        if (rev != localRevision_ || sampleRateChanged) {
            eqEnabled_ = enabled;
            UpdateCoefficients(sampleRate, preampDb, gainsDb);
            localRevision_ = rev;
            lastSampleRate_ = sampleRate;
        }
    } else if (sampleRateChanged) {
        return;
    }

    if (!eqEnabled_) {
        if (wasEnabled_) {
            Reset();
            wasEnabled_ = false;
        }
        return;
    }
    wasEnabled_ = true;

    const bool preampActive = std::fabs(preampLinear_ - 1.0) > 1e-4;
    if (!anyBandActive_ && !preampActive) {
        return;
    }

    ProcessChannel(left, delayL_, frameCount);
    if (right) {
        ProcessChannel(right, delayR_, frameCount);
    }
}

} // namespace spatial
