#ifndef SPATIAL_EQUALIZER_ENGINE_H
#define SPATIAL_EQUALIZER_ENGINE_H

#include <stdint.h>

namespace spatial {

constexpr int kEQBandCount = 10;
constexpr float kEQMinGainDb = -12.0f;
constexpr float kEQMaxGainDb = 12.0f;
constexpr float kEQDefaultQ  = 1.41421356f;

extern const float kEQBandFrequencies[kEQBandCount];
extern const char * const kEQBandLabels[kEQBandCount];

struct EQPreset {
    const char *name;
    float preampDb;
    float gainsDb[kEQBandCount];
};

int GetEQPresetCount();
const EQPreset *GetEQPresets();

// Thread-safe configuration store:
// - UI/main thread updates settings and persists them to NSUserDefaults.
// - Real-time audio threads read settings lock-free using a non-blocking seqlock.
class EQSettingsStore {
public:
    static void Initialize();

    static bool IsSpatialEnabled();
    static void SetSpatialEnabled(bool enabled);

    static bool IsEQEnabled();
    static void SetEQEnabled(bool enabled);

    static bool IsAutoPreampEnabled();
    static void SetAutoPreampEnabled(bool enabled);

    static float PreampDb();
    static float EffectivePreampDb();
    static void SetPreampDb(float db);

    static float BandGainDb(int bandIndex);
    static void SetBandGainDb(int bandIndex, float db);

    static int CurrentPresetIndex(); // -1 for Custom, >= 0 for built-in preset
    static void ApplyPreset(int presetIndex);
    static void ResetFlat();

    static bool IsFloatingButtonHidden();
    static void SetFloatingButtonHidden(bool hidden);

    static void GetFloatingButtonPosition(float &x, float &y, bool &hasSaved);
    static void SetFloatingButtonPosition(float x, float y);

    // Non-blocking lock-free snapshot for real-time audio threads.
    // Returns true if a consistent snapshot was read; outRevision identifies changes.
    static bool TryReadSnapshot(uint64_t &outRevision,
                                bool &outEqEnabled,
                                float &outPreampDb,
                                float (&outGainsDb)[kEQBandCount]);
};

// Per-stream cascade of double-precision peaking filters.
// Supports Mono (right == nullptr) and Stereo, zero RT heap allocations and zero locks.
class EQStreamProcessor {
public:
    EQStreamProcessor() = default;

    EQStreamProcessor(const EQStreamProcessor&) = delete;
    EQStreamProcessor& operator=(const EQStreamProcessor&) = delete;

    void Reset();
    void Process(float *left, float *right, uint32_t frameCount, double sampleRate);

private:
    void UpdateCoefficients(double sampleRate, float preampDb, const float (&gainsDb)[kEQBandCount]);
    void ProcessChannel(float *samples, double *delay, uint32_t frameCount);

    static constexpr int kDelayLen = 2 * kEQBandCount;

    uint64_t localRevision_ = 0;
    double lastSampleRate_ = 0.0;
    bool wasEnabled_ = false;
    bool eqEnabled_ = true;
    bool anyBandActive_ = false;
    double preampLinear_ = 1.0;

    double coefficients_[kEQBandCount][5]{};
    double delayL_[kDelayLen]{};
    double delayR_[kDelayLen]{};
};

} // namespace spatial

#endif // SPATIAL_EQUALIZER_ENGINE_H
