#include "AudioDiagnostics.h"
#include "PipelineCoordinator.h"
#include "RouteMonitor.h"
#include "SpatialEngine.h"
#include "SymbolHook.h"

#import <AudioToolbox/AudioToolbox.h>
#include <algorithm>
#include <cstring>
#include <dispatch/dispatch.h>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace spatial {
namespace {
constexpr UInt32 kMaxBackupBytes = 4u * 1024u * 1024u;

struct Queue {
    explicit Queue(AudioQueueRef q) : handle(q), backup(16384) {}
    AudioQueueRef handle;
    SpatialStreamProcessor dsp;
    PublishedFormats formats;
    std::atomic<bool> live{true}, resetPending{false};
    std::atomic<UInt32> pendingReserve{16384};
    std::mutex formatMutex;
    std::recursive_mutex processMutex;
    std::vector<uint8_t> backup;
};
struct Registry {
    std::mutex mutex;
    std::unordered_map<AudioQueueRef, std::shared_ptr<Queue>> queues;
};
Registry &Queues() { static Registry r; return r; }
std::shared_ptr<Queue> Find(AudioQueueRef q, bool render = false) {
    auto &r = Queues();
    std::unique_lock<std::mutex> lock(r.mutex, std::defer_lock);
    if (render) { if (!lock.try_lock()) return {}; } else { lock.lock(); }
    auto i = r.queues.find(q);
    return i == r.queues.end() ? nullptr : i->second;
}
void Refresh(Queue &ctx) {
    std::lock_guard<std::mutex> lock(ctx.formatMutex);
    if (!ctx.live.load()) return;
    ctx.formats.Invalidate();
    const auto ticket = ctx.formats.Requested();
    AudioStreamBasicDescription a{};
    UInt32 bytes = sizeof(a);
    if (AudioQueueGetProperty(ctx.handle, kAudioQueueProperty_StreamDescription, &a, &bytes) != noErr ||
        bytes != sizeof(a)) {
        Trace(AudioEvent::FormatReadFailed);
        ctx.formats.Publish(ticket, {});
    } else {
        ctx.formats.Publish(ticket, PcmFormat::From(a));
    }
}
void DescriptionChanged(void *, AudioQueueRef q, AudioQueuePropertyID) {
    if (auto ctx = Find(q)) Refresh(*ctx);
}
void RegisterOutput(AudioQueueRef q, const AudioStreamBasicDescription *format) {
    if (!q || !format || format->mFormatID != kAudioFormatLinearPCM) return;
    auto &r = Queues();
    auto ctx = std::make_shared<Queue>(q);
    ctx->formats.Publish(ctx->formats.Requested(), PcmFormat::From(*format));
    {
        std::lock_guard<std::mutex> lock(r.mutex);
        if (!r.queues.emplace(q, ctx).second) return;
        PipelineCoordinator::RegisterStream(AudioPipelineKind::AudioQueue);
    }
    AudioQueueAddPropertyListener(q, kAudioQueueProperty_StreamDescription, DescriptionChanged, nullptr);
}

void Reserve(AudioQueueRef q, UInt32 bytes) {
    if (bytes > kMaxBackupBytes) return;
    if (auto ctx = Find(q)) {
        std::lock_guard<std::recursive_mutex> lock(ctx->processMutex);
        if (bytes > ctx->backup.size()) {
            ctx->backup.resize(bytes);
            ctx->pendingReserve.store(bytes, std::memory_order_relaxed);
        }
    }
}
void ScheduleReserve(const std::shared_ptr<Queue> &ctx, UInt32 needed) {
    if (needed > kMaxBackupBytes) return;
    UInt32 prev = ctx->pendingReserve.load(std::memory_order_relaxed);
    while (needed > prev && !ctx->pendingReserve.compare_exchange_weak(prev, needed, std::memory_order_relaxed)) {}
    if (needed <= prev) return;
    std::weak_ptr<Queue> weak = ctx;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (auto owner = weak.lock()) {
            std::lock_guard<std::recursive_mutex> lock(owner->processMutex);
            if (owner->live.load() && needed > owner->backup.size()) owner->backup.resize(needed);
        }
    });
}
OSStatus OnAllocate(AudioQueueRef q, UInt32 bytes, AudioQueueBufferRef *out) {
    Trace(AudioEvent::AudioQueueAllocateBuffer);
    auto st = AudioQueueAllocateBuffer(q, bytes, out);
    if (st == noErr) Reserve(q, bytes);
    return st;
}
OSStatus OnAllocatePackets(AudioQueueRef q, UInt32 bytes, UInt32 packets, AudioQueueBufferRef *out) {
    Trace(AudioEvent::AudioQueueAllocateBufferWithPacketDescriptions);
    auto st = AudioQueueAllocateBufferWithPacketDescriptions(q, bytes, packets, out);
    if (st == noErr) Reserve(q, bytes);
    return st;
}

template<class Submit>
OSStatus Enqueue(AudioQueueRef q, AudioQueueBufferRef b, UInt32 packets, Submit submit) {
    const auto route = RouteMonitor::ProcessingGeneration();
    if (!route || packets || !b) return submit();
    auto ctx = Find(q, true);
    if (!ctx) return submit();
    ScopedDspGuard guard; // Includes the native call: one enqueue API can forward to the other.
    if (!guard.entered) return submit();
    std::unique_lock<std::recursive_mutex> lock(ctx->processMutex, std::try_to_lock);
    if (!lock || !ctx->live.load() || !b->mAudioData || !b->mAudioDataByteSize ||
        b->mAudioDataByteSize > b->mAudioDataBytesCapacity) return submit();
    const auto stamp = ctx->formats.Read(true, route);
    const auto fmt = stamp.pcm;
    const auto bytes = b->mAudioDataByteSize;
    if (bytes > ctx->backup.size()) {
        Trace(AudioEvent::AudioQueueBufferOversized);
        const UInt32 needed = std::min<UInt32>(std::max(bytes, b->mAudioDataBytesCapacity), kMaxBackupBytes);
        if (needed > ctx->backup.size()) ScheduleReserve(ctx, needed);
        return submit();
    }
    if (fmt.type == SampleType::Unsupported || (fmt.planar && fmt.channels != 1) || bytes % fmt.BytesPerFrame())
        return submit();
    const auto frames = bytes / fmt.BytesPerFrame();
    AudioBufferList list{};
    list.mNumberBuffers = 1; list.mBuffers[0] = {fmt.channels, bytes, b->mAudioData};
    if (!fmt.Fits(&list, frames) || !ctx->formats.Current(stamp, RouteMonitor::ProcessingGeneration()) ||
        !PipelineCoordinator::TryAcquire(AudioPipelineKind::AudioQueue)) return submit();

    if (ctx->resetPending.exchange(false, std::memory_order_acq_rel)) ctx->dsp.Reset();
    std::memcpy(ctx->backup.data(), b->mAudioData, bytes);
    ctx->dsp.ProcessAudioBufferList(&list, frames, fmt, route);
    auto st = submit();
    if (st != noErr) {
        std::memcpy(b->mAudioData, ctx->backup.data(), bytes);
        ctx->dsp.Reset();
    }
    return st;
}

OSStatus hooked_AudioQueueNewOutput(const AudioStreamBasicDescription *inFormat,
                                    AudioQueueOutputCallback inCallbackProc,
                                    void *inUserData,
                                    CFRunLoopRef inCallbackRunLoop,
                                    CFStringRef inCallbackRunLoopMode,
                                    UInt32 inFlags,
                                    AudioQueueRef *outAQ) {
    Trace(AudioEvent::AudioQueueNewOutput);
    OSStatus st = AudioQueueNewOutput(inFormat, inCallbackProc, inUserData,
                                           inCallbackRunLoop, inCallbackRunLoopMode, inFlags, outAQ);
    if (st == noErr && outAQ && *outAQ) {
        RegisterOutput(*outAQ, inFormat);
    }
    return st;
}

OSStatus hooked_AudioQueueNewOutputWithDispatchQueue(AudioQueueRef *outAQ,
                                                     const AudioStreamBasicDescription *inFormat,
                                                     UInt32 inFlags,
                                                     dispatch_queue_t inCallbackDispatchQueue,
                                                     AudioQueueOutputCallbackBlock inCallbackBlock) {
    Trace(AudioEvent::AudioQueueNewOutputWithDispatchQueue);
    OSStatus st = AudioQueueNewOutputWithDispatchQueue(outAQ, inFormat, inFlags,
                                                            inCallbackDispatchQueue, inCallbackBlock);
    if (st == noErr && outAQ && *outAQ) {
        RegisterOutput(*outAQ, inFormat);
    }
    return st;
}

OSStatus hooked_AudioQueueEnqueueBuffer(AudioQueueRef inAQ,
                                        AudioQueueBufferRef inBuffer,
                                        UInt32 inNumPacketDescs,
                                        const AudioStreamPacketDescription *inPacketDescs) {
    Trace(AudioEvent::AudioQueueEnqueueBuffer);
    return Enqueue(inAQ, inBuffer, inNumPacketDescs, [&]{ return AudioQueueEnqueueBuffer(inAQ, inBuffer, inNumPacketDescs, inPacketDescs); });
}

OSStatus hooked_AudioQueueEnqueueBufferWithParameters(AudioQueueRef inAQ,
                                                      AudioQueueBufferRef inBuffer,
                                                      UInt32 inNumPacketDescs,
                                                      const AudioStreamPacketDescription *inPacketDescs,
                                                      UInt32 inTrimFramesAtStart,
                                                      UInt32 inTrimFramesAtEnd,
                                                      UInt32 inNumParamValues,
                                                      const AudioQueueParameterEvent *inParamValues,
                                                      const AudioTimeStamp *inStartTime,
                                                      AudioTimeStamp *outActualStartTime) {
    Trace(AudioEvent::AudioQueueEnqueueBufferWithParameters);
    return Enqueue(inAQ, inBuffer, inNumPacketDescs, [&]{
        return AudioQueueEnqueueBufferWithParameters(inAQ, inBuffer, inNumPacketDescs, inPacketDescs,
                                                      inTrimFramesAtStart, inTrimFramesAtEnd,
                                                      inNumParamValues, inParamValues,
                                                      inStartTime, outActualStartTime);
    });
}


OSStatus OnQueueReset(AudioQueueRef q) {
    Trace(AudioEvent::AudioQueueReset);
    auto st = AudioQueueReset(q);
    if (st == noErr) {
        if (auto ctx = Find(q)) ctx->resetPending.store(true, std::memory_order_release);
    }
    return st;
}

OSStatus OnQueueStop(AudioQueueRef q, Boolean immediate) {
    Trace(AudioEvent::AudioQueueStop);
    auto st = AudioQueueStop(q, immediate);
    if (st == noErr) {
        if (auto ctx = Find(q)) ctx->resetPending.store(true, std::memory_order_release);
    }
    return st;
}

OSStatus OnDispose(AudioQueueRef q, Boolean immediate) {
    Trace(AudioEvent::AudioQueueDispose);
    auto ctx = Find(q);
    if (!ctx) return AudioQueueDispose(q, immediate);
    {
        std::lock_guard<std::mutex> lock(ctx->formatMutex);
        ctx->live.store(false);
    }
    AudioQueueRemovePropertyListener(q, kAudioQueueProperty_StreamDescription, DescriptionChanged, nullptr);
    auto &r = Queues();
    {
        std::lock_guard<std::mutex> lock(r.mutex);
        auto it = r.queues.find(q);
        if (it != r.queues.end() && it->second == ctx) r.queues.erase(it);
    }
    // Drain any DSP using native buffer storage before the queue can release it.
    { std::lock_guard<std::recursive_mutex> drain(ctx->processMutex); }
    auto st = AudioQueueDispose(q, immediate);
    if (st == noErr) {
        PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioQueue);
    } else {
        bool restored;
        {
            std::lock_guard<std::mutex> lock(r.mutex);
            restored = r.queues.emplace(q, ctx).second;
        }
        if (restored) {
            ctx->live.store(true);
            AudioQueueAddPropertyListener(q, kAudioQueueProperty_StreamDescription, DescriptionChanged, nullptr);
            Refresh(*ctx);
        } else {
            PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioQueue);
        }
    }
    return st;
}
} // namespace

void RefreshAudioQueueFormats() {
    std::vector<std::shared_ptr<Queue>> snapshot;
    auto &r = Queues();
    { std::lock_guard<std::mutex> lock(r.mutex); for (auto &i : r.queues) snapshot.push_back(i.second); }
    for (auto &ctx : snapshot) Refresh(*ctx);
}

void InstallAudioQueueHook() {
    const AudioImport list[] = {
        BindAudio("AudioQueueNewOutput", &AudioQueueNewOutput, &hooked_AudioQueueNewOutput),
        BindAudio("AudioQueueNewOutputWithDispatchQueue", &AudioQueueNewOutputWithDispatchQueue, &hooked_AudioQueueNewOutputWithDispatchQueue),
        BindAudio("AudioQueueAllocateBuffer", &AudioQueueAllocateBuffer, &OnAllocate),
        BindAudio("AudioQueueAllocateBufferWithPacketDescriptions", &AudioQueueAllocateBufferWithPacketDescriptions, &OnAllocatePackets),
        BindAudio("AudioQueueEnqueueBuffer", &AudioQueueEnqueueBuffer, &hooked_AudioQueueEnqueueBuffer),
        BindAudio("AudioQueueEnqueueBufferWithParameters", &AudioQueueEnqueueBufferWithParameters, &hooked_AudioQueueEnqueueBufferWithParameters),
        BindAudio("AudioQueueReset", &AudioQueueReset, &OnQueueReset),
        BindAudio("AudioQueueStop", &AudioQueueStop, &OnQueueStop),
        BindAudio("AudioQueueDispose", &AudioQueueDispose, &OnDispose)
    };
    SymbolHook::Register(list, sizeof(list) / sizeof(*list));
}
} // namespace spatial
