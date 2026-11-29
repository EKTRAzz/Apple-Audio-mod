#include "AudioDiagnostics.h"
#include "PipelineCoordinator.h"
#include "RouteMonitor.h"
#include "SpatialEngine.h"
#include "SymbolHook.h"

#import <AudioToolbox/AudioToolbox.h>
#include <dispatch/dispatch.h>

#include <list>
#include <memory>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <vector>

namespace spatial {
namespace {

// Match the render function types declared by the SDK used for this build.
#ifndef CA_REALTIME_API
#define CA_REALTIME_API
#endif

struct Unit;
struct Callback {
    Unit *owner;
    AURenderCallbackStruct app;
};
struct Unit {
    Unit(AudioUnit handle, uint64_t id) : unit(handle), serial(id) {}
    AudioUnit unit;
    const uint64_t serial;
    SpatialStreamProcessor dsp;
    PublishedFormats formats;
    dispatch_source_t refreshSource = nullptr;
    std::atomic<unsigned> formatSetters{0};
    std::atomic<bool> wrapped{false}, notify{false}, changing{false}, live{true};
    std::atomic_flag processing = ATOMIC_FLAG_INIT;
    std::mutex formatMutex;
    std::recursive_mutex callbackMutex;
    // Core Audio may still have an older callback in flight during replacement.
    std::list<Callback> callbacks;
};
struct Registry {
    std::mutex mutex;
    std::unordered_map<AudioUnit, std::shared_ptr<Unit>> units;
    uint64_t nextSerial = 0;
};
Registry &Units() { static Registry r; return r; }

// The high bit closes admission while a control thread edits the map. Render
// readers never wait or take ownership of a Unit. Only control threads destroy it.
constexpr unsigned editing = 1u << 31;
std::atomic<unsigned> renderReaders{0};
static_assert(decltype(renderReaders)::is_always_lock_free);
struct RegistryEdit {
    RegistryEdit() {
        renderReaders.fetch_or(editing);
        while (renderReaders.load() != editing) std::this_thread::yield();
    }
    ~RegistryEdit() { renderReaders.fetch_and(~editing); }
};
template<class Visit>
void VisitRenderUnit(AudioUnit key, Visit visit) {
    const unsigned previous = renderReaders.fetch_add(1);
    if (!(previous & editing)) {
        const auto &units = Units().units;
        auto it = units.find(key);
        if (it != units.end()) {
            Unit &ctx = *it->second;
            if (ctx.live.load() && !ctx.wrapped.load() && !ctx.notify.load()) visit(ctx);
        }
    }
    renderReaders.fetch_sub(1);
}

std::shared_ptr<Unit> FindUnit(AudioUnit key) {
    auto &r = Units();
    std::lock_guard<std::mutex> lock(r.mutex);
    auto it = r.units.find(key);
    return it == r.units.end() ? nullptr : it->second;
}
bool Terminal(AudioUnit unit) {
    auto comp = unit ? AudioComponentInstanceGetComponent(unit) : nullptr;
    AudioComponentDescription d{};
    return comp && AudioComponentGetDescription(comp, &d) == noErr && d.componentType == kAudioUnitType_Output &&
           (d.componentSubType == kAudioUnitSubType_RemoteIO || d.componentSubType == kAudioUnitSubType_VoiceProcessingIO);
}

PcmFormat ReadFormat(AudioUnit unit, AudioUnitScope scope) {
    AudioStreamBasicDescription a{};
    UInt32 bytes = sizeof(a);
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scope, 0, &a, &bytes) != noErr || bytes != sizeof(a)) {
        Trace(AudioEvent::FormatReadFailed);
        return {};
    }
    return PcmFormat::From(a);
}
void Refresh(Unit &ctx) {
    std::lock_guard<std::mutex> lock(ctx.formatMutex);
    if (!ctx.live.load()) return;
    ctx.formats.Invalidate();
    const auto ticket = ctx.formats.Requested();
    const auto input = ReadFormat(ctx.unit, kAudioUnitScope_Input);
    const auto output = ReadFormat(ctx.unit, kAudioUnitScope_Output);
    ctx.formats.Publish(ticket, input, output);
}
void FormatChanged(void *ref, AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement bus) {
    if (bus != 0) return;
    auto &ctx = *static_cast<Unit *>(ref);
    ctx.formats.Invalidate();
    dispatch_source_merge_data(ctx.refreshSource, 1);
}

std::shared_ptr<Unit> Track(AudioUnit unit) {
    if (!Terminal(unit)) return {};
    auto &r = Units();
    std::shared_ptr<Unit> ctx;
    {
        std::lock_guard<std::mutex> lock(r.mutex);
        auto it = r.units.find(unit);
        if (it != r.units.end()) return it->second;
        ctx = std::make_shared<Unit>(unit, ++r.nextSerial);
        RegistryEdit edit;
        r.units.emplace(unit, ctx);
        PipelineCoordinator::RegisterStream(AudioPipelineKind::AudioUnit);
    }
    std::weak_ptr<Unit> weak = ctx;
    ctx->refreshSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0,
                                                dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_event_handler(ctx->refreshSource, ^{ if (auto owner = weak.lock()) Refresh(*owner); });
    dispatch_resume(ctx->refreshSource);
    AudioUnitAddPropertyListener(unit, kAudioUnitProperty_StreamFormat, FormatChanged, ctx.get());
    Refresh(*ctx);
    return ctx;
}

void Process(Unit &ctx, const RenderFormat &stamp, AudioUnitRenderActionFlags *flags, UInt32 bus,
             UInt32 frames, AudioBufferList *data) {
    const auto route = RouteMonitor::ProcessingGeneration();
    if (!ctx.formats.Current(stamp, route) || bus != 0 || ctx.changing.load() || ctx.formatSetters.load() || !ctx.live.load() ||
        (flags && (*flags & (kAudioUnitRenderAction_OutputIsSilence | kAudioUnitRenderAction_PostRenderError))) ||
        !stamp.pcm.Fits(data, frames) || ctx.processing.test_and_set(std::memory_order_acquire)) return;
    ScopedDspGuard guard;
    if (guard.entered && PipelineCoordinator::TryAcquire(AudioPipelineKind::AudioUnit))
        ctx.dsp.ProcessAudioBufferList(data, frames, stamp.pcm, route);
    ctx.processing.clear(std::memory_order_release);
}

OSStatus Wrapped(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                 UInt32 bus, UInt32 frames, AudioBufferList *data) CA_REALTIME_API {
    Trace(AudioEvent::RenderCallback);
    auto &cb = *static_cast<Callback *>(ref);
    const auto before = cb.owner->formats.Read(true, RouteMonitor::ProcessingGeneration());
    auto status = cb.app.inputProc(cb.app.inputProcRefCon, flags, time, bus, frames, data);
    if (status == noErr) Process(*cb.owner, before, flags, bus, frames, data);
    return status;
}
OSStatus Post(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *,
              UInt32 bus, UInt32 frames, AudioBufferList *data) CA_REALTIME_API {
    if (bus != 0 || !flags) return noErr;
    auto &ctx = *static_cast<Unit *>(ref);
    struct Pending { Unit *owner{}; RenderFormat format{}; UInt32 frames{}; };
    static thread_local Pending pending;
    if (*flags & kAudioUnitRenderAction_PreRender) {
        pending = {&ctx, ctx.formats.Read(false, RouteMonitor::ProcessingGeneration()), frames};
    }
    if (*flags & kAudioUnitRenderAction_PostRender) {
        Trace(AudioEvent::PostRender);
        const Pending before = pending;
        pending = {};
        if (before.owner == &ctx && before.frames == frames && !ctx.wrapped.load())
            Process(ctx, before.format, flags, bus, frames, data);
    }
    return noErr;
}

// Forward the caller's exact registration on failure and retain the preceding
// callback/refcon pair until native disposal has quiesced all render callbacks.
template<class Setter>
OSStatus SetCallback(AudioUnit unit, const AURenderCallbackStruct *cb, Setter set) {
    if (cb && cb->inputProc == Wrapped) return set(cb);
    auto ctx = Track(unit);
    if (!ctx) return set(cb);
    std::lock_guard<std::recursive_mutex> lock(ctx->callbackMutex);
    const bool wasChanging = ctx->changing.exchange(true);
    AURenderCallbackStruct wrapped{};
    if (cb && cb->inputProc) {
        Callback *binding = nullptr;
        for (auto &old : ctx->callbacks)
            if (old.app.inputProc == cb->inputProc && old.app.inputProcRefCon == cb->inputProcRefCon) { binding = &old; break; }
        if (!binding) {
            ctx->callbacks.push_back({ctx.get(), *cb});
            binding = &ctx->callbacks.back();
        }
        wrapped = {Wrapped, binding};
    }
    auto status = set(wrapped.inputProc ? &wrapped : cb);
    if (status == noErr) ctx->wrapped.store(wrapped.inputProc != nullptr);
    ctx->changing.store(wasChanging);
    return status;
}

OSStatus OnSet(AudioUnit unit, AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement bus,
               const void *data, UInt32 bytes) {
    Trace(AudioEvent::AudioUnitSetProperty);
    if (id == kAudioUnitProperty_SetRenderCallback && scope == kAudioUnitScope_Input && bus == 0 &&
        data && bytes == sizeof(AURenderCallbackStruct)) {
        return SetCallback(unit, static_cast<const AURenderCallbackStruct *>(data),
                           [&](const AURenderCallbackStruct *v){ return AudioUnitSetProperty(unit, id, scope, bus, v, bytes); });
    }
    if (id == kAudioUnitProperty_StreamFormat && bus == 0) {
        if (auto ctx = Track(unit)) {
            ctx->formatSetters.fetch_add(1);
            ctx->formats.Invalidate();
            auto st = AudioUnitSetProperty(unit, id, scope, bus, data, bytes);
            Refresh(*ctx); // Includes failure: retain the format the unit actually accepted.
            ctx->formatSetters.fetch_sub(1);
            return st;
        }
    }
    return AudioUnitSetProperty(unit, id, scope, bus, data, bytes);
}
OSStatus OnGraph(AUGraph graph, AUNode node, UInt32 bus, const AURenderCallbackStruct *cb) {
    Trace(AudioEvent::AUGraphSetNodeInputCallback);
    AudioUnit unit{};
    if (graph && bus == 0 && AUGraphNodeInfo(graph, node, nullptr, &unit) == noErr)
        return SetCallback(unit, cb, [&](const AURenderCallbackStruct *v){ return AUGraphSetNodeInputCallback(graph, node, bus, v); });
    return AUGraphSetNodeInputCallback(graph, node, bus, cb);
}
void EnsurePost(Unit &ctx) {
    if (!ctx.notify.exchange(true) && AudioUnitAddRenderNotify(ctx.unit, Post, &ctx) != noErr) ctx.notify.store(false);
}
OSStatus OnInitialize(AudioUnit unit) {
    Trace(AudioEvent::AudioUnitInitialize);
    auto st = AudioUnitInitialize(unit);
    if (st == noErr) if (auto ctx = Track(unit)) { Refresh(*ctx); EnsurePost(*ctx); }
    return st;
}
OSStatus OnNotify(AudioUnit unit, AURenderCallback proc, void *ref) {
    Trace(AudioEvent::AudioUnitAddRenderNotify);
    auto st = AudioUnitAddRenderNotify(unit, proc, ref);
    if (st == noErr) if (auto ctx = Track(unit)) EnsurePost(*ctx);
    return st;
}
OSStatus OnRender(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                  UInt32 bus, UInt32 frames, AudioBufferList *data) CA_REALTIME_API {
    Trace(AudioEvent::AudioUnitRender);
    const auto route = RouteMonitor::ProcessingGeneration();
    RenderFormat before{};
    uint64_t serial = 0;
    if (route && bus == 0) VisitRenderUnit(unit, [&](Unit &ctx) {
        serial = ctx.serial;
        before = ctx.formats.Read(false, route);
    });
    auto st = AudioUnitRender(unit, flags, time, bus, frames, data);
    if (st == noErr && serial) VisitRenderUnit(unit, [&](Unit &ctx) {
        if (ctx.serial == serial) Process(ctx, before, flags, bus, frames, data);
    });
    return st;
}
OSStatus OnDispose(AudioComponentInstance instance) {
    Trace(AudioEvent::AudioComponentInstanceDispose);
    auto ctx = FindUnit(instance);
    if (!ctx) return AudioComponentInstanceDispose(instance);
    {
        std::lock_guard<std::mutex> lock(ctx->formatMutex);
        ctx->live.store(false);
    }
    auto &r = Units();
    {
        std::lock_guard<std::mutex> lock(r.mutex);
        auto it = r.units.find(instance);
        if (it != r.units.end() && it->second == ctx) {
            RegistryEdit edit;
            r.units.erase(it);
        }
    }
    auto st = AudioComponentInstanceDispose(instance);
    if (st == noErr) {
        PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioUnit);
    } else {
        bool restored;
        {
            std::lock_guard<std::mutex> lock(r.mutex);
            RegistryEdit edit;
            restored = r.units.emplace(instance, ctx).second;
        }
        if (restored) { ctx->live.store(true); Refresh(*ctx); }
        else PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioUnit);
    }
    return st;
}
} // namespace

void RefreshAudioUnitFormats() {
    std::vector<std::shared_ptr<Unit>> snapshot;
    auto &r = Units();
    { std::lock_guard<std::mutex> lock(r.mutex); for (auto &i : r.units) snapshot.push_back(i.second); }
    for (auto &ctx : snapshot) Refresh(*ctx);
}

void InstallAudioUnitHook() {
    (void)Units(); // Initialize the registry before any render import becomes visible.
    const AudioImport list[] = {
        BindAudio("AudioUnitSetProperty", &AudioUnitSetProperty, &OnSet),
        BindAudio("AudioUnitAddRenderNotify", &AudioUnitAddRenderNotify, &OnNotify),
        BindAudio("AudioUnitRender", &AudioUnitRender, &OnRender),
        BindAudio("AudioUnitInitialize", &AudioUnitInitialize, &OnInitialize),
        BindAudio("AUGraphSetNodeInputCallback", &AUGraphSetNodeInputCallback, &OnGraph),
        BindAudio("AudioComponentInstanceDispose", &AudioComponentInstanceDispose, &OnDispose)
    };
    SymbolHook::Register(list, sizeof(list) / sizeof(*list));
}
} // namespace spatial
