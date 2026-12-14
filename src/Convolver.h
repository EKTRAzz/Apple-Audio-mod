#pragma once

#include "SpatialConfig.h"

#include <cstdint>
#include <memory>
#include <string>

#ifndef SPATIAL_HEADROOM_DB
#define SPATIAL_HEADROOM_DB (-2.5f)
#endif

namespace spatial {

struct SpatialDspParams {
    SpatialMode mode = SpatialMode::Matrix;
    float mix = 1.0f;
    float outputGainDb = static_cast<float>(SPATIAL_HEADROOM_DB);
    float width = 1.0f;
};

void InitializeSharedSpectra();

// Runtime custom HRIR profile management (safe to call off real-time audio threads).
bool LoadCustomWavProfile(const char *path, std::string &outError);
bool HasLoadedCustomProfile();
bool UseCustomProfile();
void UseBuiltInProfile();

class StereoConvolver {
public:
    StereoConvolver();
    ~StereoConvolver();
    void Reset();
    void Process(float *left, float *right, uint32_t frames, bool at44100);
    void Process(float *left, float *right, uint32_t frames, bool at44100, const SpatialDspParams &params);

private:
    struct History;
    std::unique_ptr<History> history_;
};

} // namespace spatial
