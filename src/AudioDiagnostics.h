#pragma once

#ifndef ENABLE_AUDIO_DIAGNOSTICS
#define ENABLE_AUDIO_DIAGNOSTICS 0
#endif

namespace spatial {

// Keep the list next to the printable API names so a counter cannot be mislabeled.
#define SPATIAL_AUDIO_EVENTS(X) \
    X(AudioUnitSetProperty) X(AudioUnitSetRenderCallback) X(AudioUnitSetStreamFormat) \
    X(AudioUnitRender) X(AudioUnitAddRenderNotify) X(AudioUnitInitialize) \
    X(AudioUnitReset) X(AudioComponentInstanceNew) X(AUGraphSetNodeInputCallback) \
    X(AudioComponentInstanceDispose) X(RenderCallback) X(PostRender) \
    X(AudioUnitFallbackRender) X(AudioQueueNewOutput) X(AudioQueueNewOutputWithDispatchQueue) \
    X(AudioQueueEnqueueBuffer) X(AudioQueueEnqueueBufferWithParameters) X(AudioQueueDispose) \
    X(AudioQueueAllocateBuffer) X(AudioQueueAllocateBufferWithPacketDescriptions) \
    X(AudioQueueReset) X(AudioQueueStop) X(AudioQueueBufferOversized) \
    X(TapAttached) X(TapPrepared) X(TapProcess) X(TapSourceError) X(TapFallbackCleared) \
    X(ProtectedItem) X(DRMDetected) X(UnknownProtection) X(UnsupportedItem) X(HLSAssetSeen) \
    X(SampleBufferEnqueue) X(SampleBufferProcessed) X(SampleBufferBridgePush) \
    X(SampleBufferConverterFail) X(AudioEngineAttached) \
    X(RouteRefresh) X(FormatReadFailed) X(ImageVisited) X(ImportRebound) X(ImportReadOnly) \
    X(ImportTableFull)
#define SPATIAL_EVENT_ENUM(name) name,
enum class AudioEvent { SPATIAL_AUDIO_EVENTS(SPATIAL_EVENT_ENUM) Count };
#undef SPATIAL_EVENT_ENUM

#if ENABLE_AUDIO_DIAGNOSTICS
void Trace(AudioEvent event);
void StartAudioDiagnostics();
#else
inline void Trace(AudioEvent) {}
inline void StartAudioDiagnostics() {}
#endif

} // namespace spatial
