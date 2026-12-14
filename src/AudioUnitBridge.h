#ifndef SPATIAL_AUDIO_UNIT_BRIDGE_H
#define SPATIAL_AUDIO_UNIT_BRIDGE_H

#include "BridgeTimedQueue.h"

#include <CoreMedia/CoreMedia.h>
#include <stdint.h>

namespace spatial {

// Singleton RemoteIO AudioUnit bridge for low-latency playback of SampleBufferRenderer streams.
class AudioUnitBridge {
public:
    static AudioUnitBridge &Shared();

    void SetSynchronizerTimebase(CMTimebaseRef timebase);
    void ClearSynchronizerTimebase(CMTimebaseRef expectedTimebase);

    void SetVolume(float volume);
    void SetMuted(bool muted);

    void PushAudio(double startPtsSec,
                   double sampleRate,
                   const float *left,
                   const float *right,
                   uint32_t frameCount);

    void FlushAll();
    void FlushFromTime(double fromPtsSec);
    void Stop();

    bool IsActive() const;
    bool HasQueuedAudio() const;
    double OutputSampleRate() const;
};

} // namespace spatial

#endif // SPATIAL_AUDIO_UNIT_BRIDGE_H
