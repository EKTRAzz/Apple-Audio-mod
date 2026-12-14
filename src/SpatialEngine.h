#pragma once

#include "Convolver.h"
#include "EqualizerEngine.h"
#include "PcmFormat.h"
#include "SpatialConfig.h"

namespace spatial {

SpatialDspParams CurrentDspParamsFromConfig();

class SpatialStreamProcessor {
public:
    void Reset();
    bool NeedsProcessing(bool allowProcess);

    void ProcessAudioBufferList(AudioBufferList *data, uint32_t frames, PcmFormat format, uint64_t route);
    void ProcessAudioBufferList(AudioBufferList *data, uint32_t frames, const AudioStreamBasicDescription &asbd);
    void ProcessAudioBufferList(AudioBufferList *data,
                                uint32_t frames,
                                const AudioStreamBasicDescription &asbd,
                                bool allowProcess,
                                const SpatialDspParams &params);

    void ProcessNonInterleavedFloat32(float *left, float *right, uint32_t frames, double rate);
    void ProcessNonInterleavedFloat32(float *left,
                                      float *right,
                                      uint32_t frames,
                                      double rate,
                                      bool allowProcess,
                                      const SpatialDspParams &params);

    void ProcessInterleavedFloat32(float *samples, uint32_t frames, double rate);
    void ProcessInterleavedInt16(int16_t *samples, uint32_t frames, double rate);

private:
    template<class T>
    void Process(T *first,
                 T *second,
                 uint32_t frames,
                 PcmFormat format,
                 uint64_t route,
                 bool allowProcess,
                 const SpatialDspParams &params);

    StereoConvolver convolver_;
    EQStreamProcessor eq_;
    PcmFormat lastFormat_{};
    uint64_t lastRoute_ = 0;
    bool spatialActive_ = false;
    bool eqActive_ = false;
};

} // namespace spatial
