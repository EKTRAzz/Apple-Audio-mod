#include "AudioUnitBridge.h"
#include "PipelineCoordinator.h"
#include "RouteMonitor.h"
#include "SpatialConfig.h"
#include "SpatialEngine.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>
#include <time.h>

namespace spatial {

// Implemented in HookAudioUnit.mm so our bridge's RemoteIO unit is never double-hooked.
void RegisterBridgeAudioUnit(AudioUnit unit);
void UnregisterBridgeAudioUnit(AudioUnit unit);

namespace {

#ifndef CA_REALTIME_API
#define CA_REALTIME_API
#endif

struct BridgeState {
    BridgeTimedQueue queue;
    std::unique_ptr<SpatialStreamProcessor> dsp;
    std::atomic<bool> dspResetPending{false};

    std::mutex unitMutex;
    AudioUnit remoteIO = nullptr;
    bool initialized = false;
    std::atomic<bool> running{false};
    std::atomic<double> unitSampleRate{48000.0};

    std::mutex tbMutex;
    CMTimebaseRef timebase = nullptr;

    std::atomic<float> volume{1.0f};
    std::atomic<bool> muted{false};
    std::atomic<uint64_t> lastAudioNs{0};

    id interruptionObserver = nil;
    id mediaResetObserver = nil;
    bool observersInstalled = false;

    BridgeState() : dsp(std::make_unique<SpatialStreamProcessor>()) {}
};

BridgeState &State() {
    static BridgeState s;
    return s;
}

inline uint64_t NowNs() {
#if defined(CLOCK_UPTIME_RAW)
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<uint64_t>(ts.tv_sec) * 1000000000ULL + static_cast<uint64_t>(ts.tv_nsec);
#endif
}

OSStatus BridgeRenderCallback(void *inRefCon,
                              AudioUnitRenderActionFlags *ioActionFlags,
                              const AudioTimeStamp *inTimeStamp,
                              UInt32 inBusNumber,
                              UInt32 inNumberFrames,
                              AudioBufferList *ioData) noexcept CA_REALTIME_API {
    (void)inRefCon;
    (void)inTimeStamp;
    (void)inBusNumber;

    if (!ioData || ioData->mNumberBuffers < 2 || inNumberFrames == 0) {
        return noErr;
    }

    float *outL = static_cast<float *>(ioData->mBuffers[0].mData);
    float *outR = static_cast<float *>(ioData->mBuffers[1].mData);
    if (!outL || !outR) return noErr;

    BridgeState &s = State();

    double syncTimeSec = 0.0;
    double rate = 0.0;
    bool haveClock = false;
    {
        std::unique_lock<std::mutex> lk(s.tbMutex, std::try_to_lock);
        if (lk.owns_lock() && s.timebase) {
            rate = CMTimebaseGetRate(s.timebase);
            syncTimeSec = CMTimeGetSeconds(CMTimebaseGetTime(s.timebase));
            haveClock = std::isfinite(syncTimeSec);
        }
    }

    if (!haveClock) {
        std::memset(outL, 0, inNumberFrames * sizeof(float));
        std::memset(outR, 0, inNumberFrames * sizeof(float));
        if (ioActionFlags) *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }

    const double unitSr = s.unitSampleRate.load(std::memory_order_relaxed);
    bool hadAudio = false;
    s.queue.PullFrames(syncTimeSec, rate, outL, outR, inNumberFrames, unitSr, &hadAudio);

    if (!hadAudio) {
        if (ioActionFlags) *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }

    s.lastAudioNs.store(NowNs(), std::memory_order_relaxed);

    const bool isMuted = s.muted.load(std::memory_order_relaxed);
    const float vol = isMuted ? 0.0f : s.volume.load(std::memory_order_relaxed);
    if (isMuted) {
        std::memset(outL, 0, inNumberFrames * sizeof(float));
        std::memset(outR, 0, inNumberFrames * sizeof(float));
        if (ioActionFlags) *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }
    if (std::fabs(vol - 1.0f) > 1e-4f) {
        for (UInt32 i = 0; i < inNumberFrames; ++i) {
            outL[i] *= vol;
            outR[i] *= vol;
        }
    }

    const HookSelectionMode hmode = SpatialConfig::HookMode();
    const bool allowBridgeDsp = (hmode == HookSelectionMode::ForceBridge) ||
                                (hmode == HookSelectionMode::Auto) ||
                                SpatialConfig::IsPipelineAllowed(static_cast<int>(AudioPipelineKind::SampleBufferRenderer));
    const bool allowProcess = RouteMonitor::IsRouteEligible() && allowBridgeDsp;

    if (s.dsp && s.dspResetPending.exchange(false, std::memory_order_acq_rel)) {
        s.dsp->Reset();
    }

    if (s.dsp && s.dsp->NeedsProcessing(allowProcess)) {
        ScopedDspGuard guard;
        if (guard.entered && PipelineCoordinator::TryAcquire(AudioPipelineKind::AudioUnitBridge)) {
            s.dsp->ProcessNonInterleavedFloat32(outL,
                                                outR,
                                                inNumberFrames,
                                                unitSr,
                                                allowProcess,
                                                CurrentDspParamsFromConfig());
        }
    }

    return noErr;
}

bool EnsureAudioUnitLocked(BridgeState &s, double desiredSr) {
    if (!s.observersInstalled) {
        s.observersInstalled = true;
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        s.interruptionObserver = [nc addObserverForName:AVAudioSessionInterruptionNotification
                                                 object:nil
                                                  queue:nil
                                             usingBlock:^(NSNotification * _Nonnull note) {
            NSNumber *typeVal = note.userInfo[AVAudioSessionInterruptionTypeKey];
            if (typeVal && typeVal.unsignedIntegerValue == AVAudioSessionInterruptionTypeBegan) {
                AudioUnitBridge::Shared().Stop();
            } else if (typeVal && typeVal.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
                if (State().queue.HasQueuedAudio()) {
                    std::lock_guard<std::mutex> lk(State().unitMutex);
                    if (State().remoteIO && State().initialized && !State().running.load()) {
                        if (AudioOutputUnitStart(State().remoteIO) == noErr) {
                            State().running.store(true, std::memory_order_release);
                        }
                    }
                }
            }
        }];
        s.mediaResetObserver = [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                                               object:nil
                                                queue:nil
                                           usingBlock:^(__unused NSNotification * _Nonnull note) {
            std::lock_guard<std::mutex> lk(State().unitMutex);
            if (State().remoteIO) {
                UnregisterBridgeAudioUnit(State().remoteIO);
                AudioComponentInstanceDispose(State().remoteIO);
                State().remoteIO = nullptr;
                PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioUnitBridge);
            }
            State().dspResetPending.store(true, std::memory_order_release);
            State().initialized = false;
            State().running.store(false, std::memory_order_release);
        }];
    }

    double hwSr = RouteMonitor::CurrentSampleRate();
    if (hwSr < 44000.0 || hwSr > 48100.0) {
        hwSr = (desiredSr >= 44000.0 && desiredSr <= 48100.0) ? desiredSr : 48000.0;
    }

    if (s.remoteIO && s.initialized) {
        return true;
    }

    AudioComponentDescription desc{};
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_RemoteIO;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = AudioComponentFindNext(nullptr, &desc);
    if (!comp) return false;

    AudioUnit unit = nullptr;
    if (AudioComponentInstanceNew(comp, &unit) != noErr || !unit) {
        return false;
    }

    // Mark as our bridge unit before setting properties / initializing so HookAudioUnit ignores it.
    RegisterBridgeAudioUnit(unit);

    UInt32 enableOut = 1;
    AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enableOut, sizeof(enableOut));

    AudioStreamBasicDescription asbd{};
    asbd.mSampleRate = hwSr;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    asbd.mBytesPerPacket = sizeof(float);
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = sizeof(float);
    asbd.mChannelsPerFrame = 2;
    asbd.mBitsPerChannel = 32;

    if (AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, sizeof(asbd)) != noErr) {
        UnregisterBridgeAudioUnit(unit);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    AURenderCallbackStruct cb{};
    cb.inputProc = BridgeRenderCallback;
    cb.inputProcRefCon = &s;
    if (AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb)) != noErr) {
        UnregisterBridgeAudioUnit(unit);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    if (AudioUnitInitialize(unit) != noErr) {
        UnregisterBridgeAudioUnit(unit);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    s.remoteIO = unit;
    s.unitSampleRate.store(hwSr, std::memory_order_release);
    s.initialized = true;
    PipelineCoordinator::RegisterStream(AudioPipelineKind::AudioUnitBridge);
    return true;
}

} // namespace

AudioUnitBridge &AudioUnitBridge::Shared() {
    static AudioUnitBridge instance;
    return instance;
}

void AudioUnitBridge::SetSynchronizerTimebase(CMTimebaseRef timebase) {
    if (!timebase) return;
    BridgeState &s = State();
    std::lock_guard<std::mutex> lock(s.tbMutex);
    if (s.timebase == timebase) return;
    if (s.timebase) {
        CFRelease(s.timebase);
    }
    s.timebase = static_cast<CMTimebaseRef>(const_cast<void *>(CFRetain(timebase)));
}

void AudioUnitBridge::ClearSynchronizerTimebase(CMTimebaseRef expectedTimebase) {
    BridgeState &s = State();
    std::lock_guard<std::mutex> lock(s.tbMutex);
    if (!expectedTimebase || s.timebase == expectedTimebase) {
        if (s.timebase) {
            CFRelease(s.timebase);
            s.timebase = nullptr;
        }
    }
}

void AudioUnitBridge::SetVolume(float volume) {
    State().volume.store(std::max(0.0f, std::min(1.0f, volume)), std::memory_order_relaxed);
}

void AudioUnitBridge::SetMuted(bool muted) {
    State().muted.store(muted, std::memory_order_relaxed);
}

void AudioUnitBridge::PushAudio(double startPtsSec,
                                double sampleRate,
                                const float *left,
                                const float *right,
                                uint32_t frameCount) {
    BridgeState &s = State();
    s.queue.Push(startPtsSec, sampleRate, left, right, frameCount);

    std::lock_guard<std::mutex> lock(s.unitMutex);
    if (EnsureAudioUnitLocked(s, sampleRate) && !s.running.load(std::memory_order_acquire)) {
        if (AudioOutputUnitStart(s.remoteIO) == noErr) {
            s.running.store(true, std::memory_order_release);
        }
    }
}

void AudioUnitBridge::FlushAll() {
    BridgeState &s = State();
    s.queue.FlushAll();
    s.dspResetPending.store(true, std::memory_order_release);
}

void AudioUnitBridge::FlushFromTime(double fromPtsSec) {
    BridgeState &s = State();
    s.queue.FlushFromTime(fromPtsSec);
    s.dspResetPending.store(true, std::memory_order_release);
}

void AudioUnitBridge::Stop() {
    BridgeState &s = State();
    std::lock_guard<std::mutex> lock(s.unitMutex);
    if (s.remoteIO && s.running.load(std::memory_order_acquire)) {
        AudioOutputUnitStop(s.remoteIO);
        s.running.store(false, std::memory_order_release);
    }
}

bool AudioUnitBridge::IsActive() const {
    return State().running.load(std::memory_order_acquire);
}

bool AudioUnitBridge::HasQueuedAudio() const {
    return State().queue.HasQueuedAudio();
}

double AudioUnitBridge::OutputSampleRate() const {
    return State().unitSampleRate.load(std::memory_order_relaxed);
}

} // namespace spatial
