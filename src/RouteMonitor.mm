#include "RouteMonitor.h"
#include "AudioDiagnostics.h"
#include <mutex>

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#include <atomic>

namespace spatial {

void RefreshAudioUnitFormats();
void RefreshAudioQueueFormats();

namespace {
std::atomic<uint64_t> gProcessingGeneration{0};
std::atomic<double> gSessionSampleRate{0.0};
std::atomic<const char *> gRouteLabel{"Unknown"};
id gRouteObserver = nil;
id gInterruptionObserver = nil;
id gMediaResetObserver = nil;
std::atomic<uint64_t> gPendingRefreshSeq{0};

bool EvaluateCurrentRoute() {
    @autoreleasepool {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        if (!session) {
            gRouteLabel.store("No Session", std::memory_order_relaxed);
            return false;
        }

        double sr = session.sampleRate;
        gSessionSampleRate.store(sr, std::memory_order_relaxed);

        // Bypass during voice/video calls to avoid distorting voice communication.
        AVAudioSessionMode mode = session.mode;
        if ([mode isEqualToString:AVAudioSessionModeVoiceChat] ||
            [mode isEqualToString:AVAudioSessionModeVideoChat] ||
            [mode isEqualToString:AVAudioSessionModeVoicePrompt]) {
            gRouteLabel.store("Call Mode (Bypassed)", std::memory_order_relaxed);
            return false;
        }

        AVAudioSessionRouteDescription *route = session.currentRoute;
        if (!route || route.outputs.count == 0) {
            gRouteLabel.store("No Output", std::memory_order_relaxed);
            return false;
        }

        bool hasHeadphoneOutput = false;
        const char *matchedLabel = "Unsupported Output";
        for (AVAudioSessionPortDescription *port in route.outputs) {
            AVAudioSessionPort type = port.portType;

            // Explicitly bypass speakers, receiver, CarPlay, AirPlay, HDMI, and HFP voice hands-free.
            if ([type isEqualToString:AVAudioSessionPortBuiltInSpeaker]) {
                gRouteLabel.store("Speaker (Bypassed)", std::memory_order_relaxed);
                return false;
            }
            if ([type isEqualToString:AVAudioSessionPortBuiltInReceiver]) {
                gRouteLabel.store("Receiver (Bypassed)", std::memory_order_relaxed);
                return false;
            }
            if ([type isEqualToString:AVAudioSessionPortCarAudio]) {
                gRouteLabel.store("CarPlay (Bypassed)", std::memory_order_relaxed);
                return false;
            }
            if ([type isEqualToString:AVAudioSessionPortAirPlay]) {
                gRouteLabel.store("AirPlay (Bypassed)", std::memory_order_relaxed);
                return false;
            }
            if ([type isEqualToString:AVAudioSessionPortHDMI]) {
                gRouteLabel.store("HDMI (Bypassed)", std::memory_order_relaxed);
                return false;
            }
            if ([type isEqualToString:AVAudioSessionPortBluetoothHFP]) {
                gRouteLabel.store("BT Hands-Free (Bypassed)", std::memory_order_relaxed);
                return false;
            }

            // Enable on wired headphones, Bluetooth A2DP/LE, and USB DAC/headphones.
            if ([type isEqualToString:AVAudioSessionPortHeadphones]) {
                hasHeadphoneOutput = true;
                matchedLabel = "Wired Headphones";
            } else if ([type isEqualToString:AVAudioSessionPortBluetoothA2DP]) {
                hasHeadphoneOutput = true;
                matchedLabel = "Bluetooth A2DP";
            } else if ([type isEqualToString:AVAudioSessionPortUSBAudio]) {
                hasHeadphoneOutput = true;
                matchedLabel = "USB Audio";
            } else if (@available(iOS 16.0, *)) {
                if ([type isEqualToString:AVAudioSessionPortBluetoothLE]) {
                    hasHeadphoneOutput = true;
                    matchedLabel = "Bluetooth LE";
                }
            }
        }
        gRouteLabel.store(matchedLabel, std::memory_order_relaxed);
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
}

bool RouteMonitor::ShouldProcessAudio() {
    return ProcessingGeneration() != 0;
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

} // namespace spatial
