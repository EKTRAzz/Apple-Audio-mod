#include "AudioDiagnostics.h"
#include "EqualizerEngine.h"
#include "OverlayUI.h"
#include "RouteMonitor.h"
#include "SpatialConfig.h"
#include "SpatialEngine.h"
#include "SymbolHook.h"

#import <Foundation/Foundation.h>
#include <string>

#ifndef ENABLE_HOOK_AUDIOUNIT
#define ENABLE_HOOK_AUDIOUNIT 1
#endif

#ifndef ENABLE_HOOK_AUDIOQUEUE
#define ENABLE_HOOK_AUDIOQUEUE 1
#endif

#ifndef ENABLE_HOOK_AVPLAYER
#define ENABLE_HOOK_AVPLAYER 1
#endif

#ifndef ENABLE_HOOK_SAMPLEBUFFER
#define ENABLE_HOOK_SAMPLEBUFFER 1
#endif

#ifndef ENABLE_OVERLAY_UI
#ifdef ENABLE_EQ_UI
#define ENABLE_OVERLAY_UI ENABLE_EQ_UI
#else
#define ENABLE_OVERLAY_UI 1
#endif
#endif

namespace spatial {
void InstallAudioUnitHook();
void InstallAudioQueueHook();
void InstallAVPlayerHook();
void InstallSampleBufferRendererHook();
} // namespace spatial

__attribute__((constructor))
static void SpatialAudioMultiHookInit() {
    spatial::StartAudioDiagnostics();

    // 1. Load saved Spatial + EQ preferences before any audio stream starts.
    spatial::SpatialConfig::Initialize();
    spatial::EQSettingsStore::Initialize();

    // 2. Pre-compute 48 kHz & 44.1 kHz True-Stereo HRIR FFT spectra (Matrix + Front).
    spatial::InitializeSharedSpectra();

    // 3. Restore previously imported custom WAV HRIR profile if selected.
    @autoreleasepool {
        if (spatial::SpatialConfig::ActiveHrirSource() == spatial::HrirSource::CustomWav) {
            NSString *savedPath = spatial::SpatialConfig::CustomWavStoragePath();
            if (savedPath && [[NSFileManager defaultManager] fileExistsAtPath:savedPath]) {
                std::string err;
                if (!spatial::LoadCustomWavProfile([savedPath fileSystemRepresentation], err)) {
                    spatial::UseBuiltInProfile();
                    spatial::SpatialConfig::SetActiveHrirSource(spatial::HrirSource::BuiltIn);
                }
            } else {
                spatial::UseBuiltInProfile();
                spatial::SpatialConfig::SetActiveHrirSource(spatial::HrirSource::BuiltIn);
            }
        }
    }

    // 4. Start lock-free AVAudioSession route & mode observer.
    spatial::RouteMonitor::Initialize();

    // 5. Install multi-pipeline hooks (coordinated by Single-Winner Exclusive Lock).
#if ENABLE_HOOK_AUDIOUNIT
    spatial::InstallAudioUnitHook();
#endif
#if ENABLE_HOOK_AUDIOQUEUE
    spatial::InstallAudioQueueHook();
#endif
#if ENABLE_HOOK_AVPLAYER
    spatial::InstallAVPlayerHook();
#endif
#if ENABLE_HOOK_SAMPLEBUFFER
    spatial::InstallSampleBufferRendererHook();
#endif

    spatial::SymbolHook::ObserveImages();

    // 6. Install unified in-app Spatial + 10-Band EQ floating overlay & 3-finger tap UI.
#if ENABLE_OVERLAY_UI
    spatial::InstallOverlayUI();
#endif
}
