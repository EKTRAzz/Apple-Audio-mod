#pragma once

namespace spatial {

// Keep the list next to the printable API names so a counter cannot be mislabeled.
#define SPATIAL_AUDIO_EVENTS(X) \
    X(AudioUnitSetProperty) X(AudioUnitRender) X(AudioUnitAddRenderNotify) \
    X(AudioUnitInitialize) X(AUGraphSetNodeInputCallback) X(AudioComponentInstanceDispose) \
    X(RenderCallback) X(PostRender) X(AudioQueueNewOutput) X(AudioQueueNewOutputWithDispatchQueue) \
    X(AudioQueueEnqueueBuffer) X(AudioQueueEnqueueBufferWithParameters) X(AudioQueueDispose) \
    X(AudioQueueAllocateBuffer) X(AudioQueueAllocateBufferWithPacketDescriptions) \
    X(TapAttached) X(TapPrepared) X(TapProcess) X(TapSourceError) X(ProtectedItem) \
    X(UnknownProtection) X(UnsupportedItem) X(RouteRefresh) X(FormatReadFailed) \
    X(ImageVisited) X(ImportRebound) X(ImportReadOnly)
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
