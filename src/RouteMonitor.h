#ifndef SPATIAL_ROUTE_MONITOR_H
#define SPATIAL_ROUTE_MONITOR_H

#include <cstdint>

namespace spatial {

// Lock-free AVAudioSession route, mode, and hardware sample-rate monitor.
// Safe to query from real-time audio render callbacks without ObjC calls or locks.
class RouteMonitor {
public:
    static void Initialize();
    static void RefreshNow();
    static bool ShouldProcessAudio();
    // Zero while bypassed or while client formats are being refreshed.
    static uint64_t ProcessingGeneration();
    static double CurrentSampleRate();
    static const char *CurrentRouteLabel();
};

} // namespace spatial

#endif // SPATIAL_ROUTE_MONITOR_H
