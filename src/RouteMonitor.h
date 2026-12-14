#ifndef SPATIAL_ROUTE_MONITOR_H
#define SPATIAL_ROUTE_MONITOR_H

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#endif
#include <cstdint>

namespace spatial {

#ifdef __OBJC__
extern NSString * const kRouteMonitorDidUpdateNotification;
#endif

enum class BypassReason : int {
    None              = 0,
    VoiceOrVideoCall  = 1,
    BuiltInSpeaker    = 2,
    BuiltInReceiver   = 3,
    CarPlay           = 4,
    AirPlay           = 5,
    HDMI              = 6,
    BluetoothHFP      = 7,
    NoOutputRoute     = 8,
    UnsupportedOutput = 9,
};

struct RouteSnapshot {
    bool routeEligible = false;
    BypassReason bypassReason = BypassReason::NoOutputRoute;
    char routeLabel[64] = "Unknown";
    char portName[96] = "";
    double sampleRate = 0.0;
};

// Lock-free AVAudioSession route, mode, and hardware sample-rate monitor.
// Safe to query from real-time audio render callbacks without ObjC calls or locks.
class RouteMonitor {
public:
    static void Initialize();
    static void RefreshNow();
    // True when current output route & session mode allow DSP (wired/BT A2DP/LE/USB, not call/speaker).
    static bool IsRouteEligible();
    // True when route is eligible AND at least one DSP stage (Spatial or EQ) is enabled.
    static bool ShouldProcessAudio();
    // Zero while route is bypassed or while client formats are being refreshed.
    static uint64_t ProcessingGeneration();
    static double CurrentSampleRate();
    static const char *CurrentRouteLabel();
    // UI-thread snapshot (takes a short non-RT mutex).
    static RouteSnapshot GetSnapshot();
};

} // namespace spatial

#endif // SPATIAL_ROUTE_MONITOR_H
