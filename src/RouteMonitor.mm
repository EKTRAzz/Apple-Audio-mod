#include "RouteMonitor.h"
#include "AudioDiagnostics.h"
#include "EqualizerEngine.h"
#include "SpatialConfig.h"

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <mutex>

namespace spatial {

NSString * const kRouteMonitorDidUpdateNotification = @"SpatialAudioMultiHookRouteDidUpdate";

void RefreshAudioUnitFormats();
void RefreshAudioQueueFormats();

namespace {
std::atomic<uint64_t> gProcessingGeneration{0};
std::atomic<double> gSessionSampleRate{0.0};
std::atomic<const char *> gRouteLabel{"Unknown"};
std::mutex gSnapshotMutex;
RouteSnapshot gSnapshot{};
id gRouteObserver = nil;
id gInterruptionObserver = nil;
id gMediaResetObserver = nil;
std::atomic<uint64_t> gPendingRefreshSeq{0};

void CopyStr(char *dst, size_t dstSize, const char *src) {
    if (!dst || dstSize == 0) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    std::snprintf(dst, dstSize, "%s", src);
}

void StoreSnapshot(bool eligible, BypassReason reason, const char *label, NSString *portName, double sr) {
    gRouteLabel.store(label ? label : "Unknown", std::memory_order_relaxed);
    RouteSnapshot snap{};
    snap.routeEligible = eligible;
    snap.bypassReason = reason;
    snap.sampleRate = sr;
    CopyStr(snap.routeLabel, sizeof(snap.routeLabel), label ? label : "Unknown");
    const char *portUtf8 = (portName && portName.length > 0) ? [portName UTF8String] : "";
    CopyStr(snap.portName, sizeof(snap.portName), portUtf8);

    std::lock_guard<std::mutex> lock(gSnapshotMutex);
    gSnapshot = snap;
}

void PostRouteUpdatedOnMain() {
    auto post = ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:kRouteMonitorDidUpdateNotification object:nil];
    };
    if ([NSThread isMainThread]) {
        post();
    } else {
        dispatch_async(dispatch_get_main_queue(), post);
    }
}

bool EvaluateCurrentRoute() {
    @autoreleasepool {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        if (!session) {
            StoreSnapshot(false, BypassReason::NoOutputRoute, "No Session", nil, 0.0);
            return false;
        }

        const double sr = session.sampleRate;
        gSessionSampleRate.store(sr, std::memory_order_relaxed);

        // Bypass during voice/video calls to avoid distorting voice communication.
        AVAudioSessionMode mode = session.mode;
        if ([mode isEqualToString:AVAudioSessionModeVoiceChat] ||
            [mode isEqualToString:AVAudioSessionModeVideoChat] ||
            [mode isEqualToString:AVAudioSessionModeVoicePrompt]) {
            StoreSnapshot(false, BypassReason::VoiceOrVideoCall, "Call Mode (Bypassed)", nil, sr);
            return false;
        }

        AVAudioSessionRouteDescription *route = session.currentRoute;
        if (!route || route.outputs.count == 0) {
            StoreSnapshot(false, BypassReason::NoOutputRoute, "No Output", nil, sr);
            return false;
        }

        bool hasHeadphoneOutput = false;
        const char *matchedLabel = "Unsupported Output";
        NSString *matchedPortName = route.outputs.firstObject.portName;

        for (AVAudioSessionPortDescription *port in route.outputs) {
            AVAudioSessionPort type = port.portType;

            // Explicitly bypass speakers, receiver, CarPlay, AirPlay, HDMI, and HFP voice hands-free.
            if ([type isEqualToString:AVAudioSessionPortBuiltInSpeaker]) {
                StoreSnapshot(false, BypassReason::BuiltInSpeaker, "Speaker (Bypassed)", port.portName, sr);
                return false;
            }
            if ([type isEqualToString:AVAudioSessionPortBuiltInReceiver]) {
                StoreSnapshot(false, BypassReason::BuiltInReceiver, "Receiver (Bypassed)", port.portName, sr);
                return false;
            }
            if ([type isEqualToString:AVAudioSessionPortCarAudio]) {
                StoreSnapshot(false, BypassReason::CarPlay, "CarPlay (Bypassed)", port.portName, sr);
                return false;
            }
            if ([type isEqualToString:AVAudioSessionPortAirPlay]) {
                StoreSnapshot(false, BypassReason::AirPlay, "AirPlay (Bypassed)", port.portName, sr);
                return false;
            }
            if ([type isEqualToString:AVAudioSessionPortHDMI]) {
                StoreSnapshot(false, BypassReason::HDMI, "HDMI (Bypassed)", port.portName, sr);
                return false;
            }
            if ([type isEqualToString:AVAudioSessionPortBluetoothHFP]) {
                StoreSnapshot(false, BypassReason::BluetoothHFP, "BT Hands-Free (Bypassed)", port.portName, sr);
                return false;
            }

            // Enable on wired headphones, Bluetooth A2DP/LE, and USB DAC/headphones.
            if ([type isEqualToString:AVAudioSessionPortHeadphones]) {
                hasHeadphoneOutput = true;
                matchedLabel = "Wired Headphones";
                matchedPortName = port.portName;
            } else if ([type isEqualToString:AVAudioSessionPortBluetoothA2DP]) {
                hasHeadphoneOutput = true;
                matchedLabel = "Bluetooth A2DP";
                matchedPortName = port.portName;
            } else if ([type isEqualToString:AVAudioSessionPortUSBAudio]) {
                hasHeadphoneOutput = true;
                matchedLabel = "USB Audio";
                matchedPortName = port.portName;
            } else if (@available(iOS 16.0, *)) {
                if ([type isEqualToString:AVAudioSessionPortBluetoothLE]) {
                    hasHeadphoneOutput = true;
                    matchedLabel = "Bluetooth LE";
                    matchedPortName = port.portName;
                }
            }
        }

        StoreSnapshot(hasHeadphoneOutput,
                      hasHeadphoneOutput ? BypassReason::None : BypassReason::UnsupportedOutput,
                      matchedLabel,
                      matchedPortName,
                      sr);
        return hasHeadphoneOutput;
    }
}

void ScheduleDelayedRefresh() {
    const uint64_t seq = gPendingRefreshSeq.fetch_add(1, std::memory_order_relaxed) + 1;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(150 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        if (gPendingRefreshSeq.load(std::memory_order_relaxed) == seq) {
            RouteMonitor::RefreshNow();
        }
    });
}
} // namespace

void RouteMonitor::Initialize() {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        RefreshNow();

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        gRouteObserver = [nc addObserverForName:AVAudioSessionRouteChangeNotification
                                         object:nil
                                          queue:nil
                                     usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            RefreshNow();
            ScheduleDelayedRefresh();
        }];

        gInterruptionObserver = [nc addObserverForName:AVAudioSessionInterruptionNotification
                                                object:nil
                                                 queue:nil
                                            usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            RefreshNow();
        }];

        gMediaResetObserver = [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                                              object:nil
                                               queue:nil
                                          usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            RefreshNow();
            ScheduleDelayedRefresh();
        }];
    });
}

void RouteMonitor::RefreshNow() {
    static std::mutex refreshMutex;
    static uint64_t generation = 0;
    std::lock_guard<std::mutex> lock(refreshMutex);
    gProcessingGeneration.store(0, std::memory_order_release);
    const bool enabled = EvaluateCurrentRoute();
    RefreshAudioUnitFormats();
    RefreshAudioQueueFormats();
    ++generation;
    gProcessingGeneration.store(enabled ? generation : 0, std::memory_order_release);
    Trace(AudioEvent::RouteRefresh);
    PostRouteUpdatedOnMain();
}

bool RouteMonitor::IsRouteEligible() {
    return ProcessingGeneration() != 0;
}

bool RouteMonitor::ShouldProcessAudio() {
    return IsRouteEligible() && (SpatialConfig::IsEnabled() || EQSettingsStore::IsEQEnabled());
}

uint64_t RouteMonitor::ProcessingGeneration() {
    return gProcessingGeneration.load(std::memory_order_acquire);
}

double RouteMonitor::CurrentSampleRate() {
    return gSessionSampleRate.load(std::memory_order_relaxed);
}

const char *RouteMonitor::CurrentRouteLabel() {
    return gRouteLabel.load(std::memory_order_relaxed);
}

RouteSnapshot RouteMonitor::GetSnapshot() {
    std::lock_guard<std::mutex> lock(gSnapshotMutex);
    return gSnapshot;
}

} // namespace spatial
