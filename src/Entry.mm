#include "EQUIOverlay.h"
#include "SymbolHook.h"
#include "AudioDiagnostics.h"
#include "EqualizerEngine.h"
#include "RouteMonitor.h"
#include "SpatialEngine.h"

#ifndef ENABLE_HOOK_AUDIOUNIT
#define ENABLE_HOOK_AUDIOUNIT 1
#endif

#ifndef ENABLE_HOOK_AUDIOQUEUE
#define ENABLE_HOOK_AUDIOQUEUE 1
#endif

#ifndef ENABLE_HOOK_AVPLAYER
#define ENABLE_HOOK_AVPLAYER 1
#endif

#ifndef ENABLE_EQ_UI
#define ENABLE_EQ_UI 1
#endif

namespace spatial {
void InstallAudioUnitHook();
void InstallAudioQueueHook();
void InstallAVPlayerHook();
} // namespace spatial

__attribute__((constructor))
static void SpatialAudioMultiHookInit() {
    spatial::StartAudioDiagnostics();
    // 1. Load saved Spatial + EQ preferences before any audio stream starts.
    spatial::EQSettingsStore::Initialize();

    // 2. Pre-compute 48 kHz & 44.1 kHz True-Stereo HRIR FFT spectra.
    spatial::InitializeSharedSpectra();

    // 3. Start lock-free AVAudioSession route & mode observer.
    spatial::RouteMonitor::Initialize();

    // 4. Install multi-pipeline hooks (coordinated by Single-Winner Exclusive Lock).
#if ENABLE_HOOK_AUDIOUNIT
    spatial::InstallAudioUnitHook();
#endif
#if ENABLE_HOOK_AUDIOQUEUE
    spatial::InstallAudioQueueHook();
#endif
#if ENABLE_HOOK_AVPLAYER
    spatial::InstallAVPlayerHook();
#endif

    spatial::SymbolHook::ObserveImages();

    // 5. Install in-app EQ floating button & 3-finger tap overlay UI.
#if ENABLE_EQ_UI
    spatial::EQUIOverlay::Initialize();
#endif
}
