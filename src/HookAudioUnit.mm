#include "AudioDiagnostics.h"
#include "PipelineCoordinator.h"
#include "RouteMonitor.h"
#include "SpatialEngine.h"
#include "SymbolHook.h"

#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#import <objc/message.h>
#import <objc/runtime.h>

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
    std::atomic<bool> wrapped{false}, notify{false}, changing{false}, live{true}, resetPending{false};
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

// Lock-free tracking of AudioUnitBridge's internal RemoteIO instance(s) so HookAudioUnit never double-hooks them.
constexpr size_t kMaxBridgeUnits = 4;
std::mutex gBridgeUnitMutex;
std::atomic<AudioUnit> gBridgeUnits[kMaxBridgeUnits] = { {nullptr}, {nullptr}, {nullptr}, {nullptr} };

bool IsBridgeAudioUnit(AudioUnit unit) {
    if (!unit) return false;
    for (size_t i = 0; i < kMaxBridgeUnits; ++i) {
        if (gBridgeUnits[i].load(std::memory_order_acquire) == unit) return true;
    }
    return false;
}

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
bool VisitRenderUnit(AudioUnit key, Visit visit) {
    bool found = false;
    const unsigned previous = renderReaders.fetch_add(1);
    if (!(previous & editing)) {
        const auto &units = Units().units;
        auto it = units.find(key);
        if (it != units.end()) {
            found = true;
            Unit &ctx = *it->second;
            if (ctx.live.load() && !ctx.wrapped.load() && !ctx.notify.load()) visit(ctx);
        }
    } else {
        found = true; // Avoid fallback Track() while a control edit holds the map.
    }
    renderReaders.fetch_sub(1);
    return found;
}

std::shared_ptr<Unit> FindUnit(AudioUnit key) {
    auto &r = Units();
    std::lock_guard<std::mutex> lock(r.mutex);
    auto it = r.units.find(key);
    return it == r.units.end() ? nullptr : it->second;
}
bool Terminal(AudioUnit unit) {
    if (!unit || IsBridgeAudioUnit(unit)) return false;
    auto comp = AudioComponentInstanceGetComponent(unit);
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
void FormatChanged(void *, AudioUnit unit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement bus) {
    if (bus != 0) return;
    if (auto ctx = FindUnit(unit)) {
        if (!ctx->live.load()) return;
        ctx->formats.Invalidate();
        if (ctx->refreshSource) dispatch_source_merge_data(ctx->refreshSource, 1);
    }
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
    AudioUnitAddPropertyListener(unit, kAudioUnitProperty_StreamFormat, FormatChanged, nullptr);
    Refresh(*ctx);
    return ctx;
}

void Process(Unit &ctx, const RenderFormat &stamp, AudioUnitRenderActionFlags *flags, UInt32 bus,
             UInt32 frames, AudioBufferList *data) {
    const auto route = RouteMonitor::ProcessingGeneration();
    if (!ctx.formats.Current(stamp, route) || bus != 0 || ctx.changing.load() || ctx.formatSetters.load() || !ctx.live.load() ||
        (flags && (*flags & (kAudioUnitRenderAction_OutputIsSilence | kAudioUnitRenderAction_PostRenderError))) ||
        !stamp.pcm.Fits(data, frames) || ctx.processing.test_and_set(std::memory_order_acquire)) return;
    if (ctx.resetPending.exchange(false, std::memory_order_acq_rel)) ctx.dsp.Reset();
    ScopedDspGuard guard;
    if (guard.entered && PipelineCoordinator::TryAcquire(AudioPipelineKind::AudioUnit))
        ctx.dsp.ProcessAudioBufferList(data, frames, stamp.pcm, route);
    ctx.processing.clear(std::memory_order_release);
}

const RenderFormat &SelectFormat(const RenderFormat &primary, const RenderFormat &fallback,
                                 AudioBufferList *data, UInt32 frames) {
    if (primary.pcm.type != SampleType::Unsupported && primary.pcm.Fits(data, frames)) return primary;
    return fallback;
}

OSStatus Wrapped(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                 UInt32 bus, UInt32 frames, AudioBufferList *data) noexcept CA_REALTIME_API {
    Trace(AudioEvent::RenderCallback);
    auto &cb = *static_cast<Callback *>(ref);
    const auto before = cb.owner->formats.Read(true, RouteMonitor::ProcessingGeneration());
    auto status = cb.app.inputProc(cb.app.inputProcRefCon, flags, time, bus, frames, data);
    if (status == noErr) Process(*cb.owner, before, flags, bus, frames, data);
    return status;
}
OSStatus Post(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *,
              UInt32 bus, UInt32 frames, AudioBufferList *data) noexcept CA_REALTIME_API {
    if (bus != 0 || !flags) return noErr;
    auto &ctx = *static_cast<Unit *>(ref);
    struct Pending { Unit *owner{}; RenderFormat output{}; RenderFormat input{}; UInt32 frames{}; };
    struct PendingStack {
        Pending items[8]{};
        size_t depth = 0;
    };
    static thread_local PendingStack stack;
    if (*flags & kAudioUnitRenderAction_PreRender) {
        if (stack.depth < 8) {
            const auto route = RouteMonitor::ProcessingGeneration();
            stack.items[stack.depth++] = {
                &ctx,
                ctx.formats.Read(false, route),
                ctx.formats.Read(true, route),
                frames
            };
        }
    }
    if (*flags & kAudioUnitRenderAction_PostRender) {
        Trace(AudioEvent::PostRender);
        Pending before{};
        bool matched = false;
        for (size_t i = stack.depth; i > 0; --i) {
            if (stack.items[i - 1].owner == &ctx && stack.items[i - 1].frames == frames) {
                before = stack.items[i - 1];
                stack.depth = i - 1;
                matched = true;
                break;
            }
        }
        if (matched && !ctx.wrapped.load()) {
            const auto &chosen = SelectFormat(before.input, before.output, data, frames);
            Process(ctx, chosen, flags, bus, frames, data);
        }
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
    if (id == kAudioUnitProperty_SetRenderCallback &&
        (scope == kAudioUnitScope_Input || scope == kAudioUnitScope_Global) &&
        bus == 0 && data && bytes == sizeof(AURenderCallbackStruct)) {
        Trace(AudioEvent::AudioUnitSetRenderCallback);
        return SetCallback(unit, static_cast<const AURenderCallbackStruct *>(data),
                           [&](const AURenderCallbackStruct *v){ return AudioUnitSetProperty(unit, id, scope, bus, v, bytes); });
    }
    if (id == kAudioUnitProperty_StreamFormat && bus == 0) {
        Trace(AudioEvent::AudioUnitSetStreamFormat);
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
OSStatus OnNew(AudioComponent comp, AudioComponentInstance *outInstance) {
    Trace(AudioEvent::AudioComponentInstanceNew);
    auto st = AudioComponentInstanceNew(comp, outInstance);
    if (st == noErr && outInstance && *outInstance) (void)Track(*outInstance);
    return st;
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
OSStatus OnReset(AudioUnit unit, AudioUnitScope scope, AudioUnitElement bus) {
    Trace(AudioEvent::AudioUnitReset);
    auto st = AudioUnitReset(unit, scope, bus);
    if (st == noErr && (scope == kAudioUnitScope_Global || bus == 0)) {
        if (auto ctx = FindUnit(unit)) ctx->resetPending.store(true, std::memory_order_release);
    }
    return st;
}
OSStatus OnRender(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                  UInt32 bus, UInt32 frames, AudioBufferList *data) noexcept CA_REALTIME_API {
    Trace(AudioEvent::AudioUnitRender);
    const auto route = RouteMonitor::ProcessingGeneration();
    RenderFormat outBefore{}, inBefore{};
    uint64_t serial = 0;
    if (route && bus == 0 && !IsBridgeAudioUnit(unit)) {
        const bool known = VisitRenderUnit(unit, [&](Unit &ctx) {
            serial = ctx.serial;
            outBefore = ctx.formats.Read(false, route);
            inBefore = ctx.formats.Read(true, route);
        });
        if (!known && Terminal(unit)) {
            if (auto ctx = Track(unit)) {
                if (ctx->live.load() && !ctx->wrapped.load() && !ctx->notify.load()) {
                    serial = ctx->serial;
                    outBefore = ctx->formats.Read(false, route);
                    inBefore = ctx->formats.Read(true, route);
                }
            }
        }
    }
    auto st = AudioUnitRender(unit, flags, time, bus, frames, data);
    if (st == noErr && serial) VisitRenderUnit(unit, [&](Unit &ctx) {
        if (ctx.serial == serial) {
            const auto &chosen = SelectFormat(inBefore, outBefore, data, frames);
            Process(ctx, chosen, flags, bus, frames, data);
            Trace(AudioEvent::AudioUnitFallbackRender);
        }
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
    AudioUnitRemovePropertyListenerWithUserData(instance, kAudioUnitProperty_StreamFormat, FormatChanged, nullptr);
    const bool hadNotify = ctx->notify.exchange(false);
    if (hadNotify) AudioUnitRemoveRenderNotify(instance, Post, ctx.get());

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
        if (ctx->refreshSource) dispatch_source_cancel(ctx->refreshSource);
        PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioUnit);
    } else {
        bool restored;
        {
            std::lock_guard<std::mutex> lock(r.mutex);
            RegistryEdit edit;
            restored = r.units.emplace(instance, ctx).second;
        }
        if (restored) {
            ctx->live.store(true);
            AudioUnitAddPropertyListener(instance, kAudioUnitProperty_StreamFormat, FormatChanged, nullptr);
            if (hadNotify) EnsurePost(*ctx);
            Refresh(*ctx);
        } else {
            if (ctx->refreshSource) dispatch_source_cancel(ctx->refreshSource);
            PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioUnit);
        }
    }
    return st;
}
void UntrackUnit(AudioUnit unit, uint64_t expectedSerial, bool detachCallbacks) {
    if (!unit) return;
    std::shared_ptr<Unit> ctx;
    {
        auto &r = Units();
        std::lock_guard<std::mutex> lock(r.mutex);
        auto it = r.units.find(unit);
        if (it != r.units.end() && (expectedSerial == 0 || it->second->serial == expectedSerial)) {
            ctx = it->second;
            RegistryEdit edit;
            r.units.erase(it);
        }
    }
    if (ctx) {
        {
            std::lock_guard<std::mutex> lock(ctx->formatMutex);
            ctx->live.store(false);
        }
        if (detachCallbacks) {
            AudioUnitRemovePropertyListenerWithUserData(unit, kAudioUnitProperty_StreamFormat, FormatChanged, nullptr);
            if (ctx->notify.exchange(false)) AudioUnitRemoveRenderNotify(unit, Post, ctx.get());
        } else {
            ctx->notify.store(false);
        }
        if (ctx->refreshSource) dispatch_source_cancel(ctx->refreshSource);
        PipelineCoordinator::UnregisterStream(AudioPipelineKind::AudioUnit);
    }
}

template<typename Ret, typename... Args>
inline Ret MsgSend(id target, SEL sel, Args... args) {
    const auto addr = reinterpret_cast<uintptr_t>(&objc_msgSend);
    auto fn = reinterpret_cast<Ret (*)(id, SEL, Args...)>(addr);
    return fn(target, sel, args...);
}

char kEngineTrackerKey;
using FnEnginePrepare = void (*)(id, SEL);
using FnEngineStart = BOOL (*)(id, SEL, NSError * __autoreleasing *);
using FnEngineStop = void (*)(id, SEL);
using FnEngineReset = void (*)(id, SEL);
FnEnginePrepare gOrigEnginePrepare = nullptr;
FnEngineStart   gOrigEngineStart   = nullptr;
FnEngineStop    gOrigEngineStop    = nullptr;
FnEngineReset   gOrigEngineReset   = nullptr;

} // namespace
} // namespace spatial

@interface SpatialAVAudioEngineTracker : NSObject
@property (nonatomic, assign) AudioUnit trackedUnit;
@property (nonatomic, assign) uint64_t trackedSerial;
@end

@implementation SpatialAVAudioEngineTracker
- (void)dealloc {
    if (_trackedUnit) {
        spatial::UntrackUnit(_trackedUnit, _trackedSerial, false);
        _trackedUnit = nullptr;
        _trackedSerial = 0;
    }
}
@end

namespace spatial {
namespace {

void AttachAudioEngineUnit(id engine) {
    if (!engine) return;
    @autoreleasepool {
        id outputNode = MsgSend<id>(engine, sel_registerName("outputNode"));
        if (!outputNode) return;
        AudioUnit unit = MsgSend<AudioUnit>(outputNode, sel_registerName("audioUnit"));
        if (!unit || IsBridgeAudioUnit(unit)) return;

        auto ctx = Track(unit);
        if (!ctx) return;
        Refresh(*ctx);
        EnsurePost(*ctx);

        AudioUnit staleUnit = nullptr;
        uint64_t staleSerial = 0;
        bool attachedNew = false;
        @synchronized(engine) {
            SpatialAVAudioEngineTracker *tracker = objc_getAssociatedObject(engine, &kEngineTrackerKey);
            if (!tracker) {
                tracker = [[SpatialAVAudioEngineTracker alloc] init];
                objc_setAssociatedObject(engine, &kEngineTrackerKey, tracker, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            if (tracker.trackedUnit && (tracker.trackedUnit != unit || tracker.trackedSerial != ctx->serial)) {
                staleUnit = tracker.trackedUnit;
                staleSerial = tracker.trackedSerial;
            }
            if (tracker.trackedUnit != unit || tracker.trackedSerial != ctx->serial) {
                tracker.trackedUnit = unit;
                tracker.trackedSerial = ctx->serial;
                attachedNew = true;
            }
        }
        if (staleUnit) {
            UntrackUnit(staleUnit, staleSerial, false);
        }
        if (attachedNew) {
            Trace(AudioEvent::AudioEngineAttached);
        }
    }
}

void DetachAudioEngineUnit(id engine, bool detachCallbacks) {
    if (!engine) return;
    AudioUnit unit = nullptr;
    uint64_t serial = 0;
    @synchronized(engine) {
        SpatialAVAudioEngineTracker *tracker = objc_getAssociatedObject(engine, &kEngineTrackerKey);
        if (tracker && tracker.trackedUnit) {
            unit = tracker.trackedUnit;
            serial = tracker.trackedSerial;
            tracker.trackedUnit = nullptr;
            tracker.trackedSerial = 0;
        }
    }
    if (unit) {
        UntrackUnit(unit, serial, detachCallbacks);
    }
}

void HookedEnginePrepare(id self, SEL _cmd) {
    if (gOrigEnginePrepare) gOrigEnginePrepare(self, _cmd);
    AttachAudioEngineUnit(self);
}

BOOL HookedEngineStart(id self, SEL _cmd, NSError * __autoreleasing *outError) {
    BOOL ok = gOrigEngineStart ? gOrigEngineStart(self, _cmd, outError) : NO;
    if (ok) AttachAudioEngineUnit(self);
    return ok;
}

void HookedEngineStop(id self, SEL _cmd) {
    if (gOrigEngineStop) gOrigEngineStop(self, _cmd);
    AudioUnit unit = nullptr;
    @synchronized(self) {
        SpatialAVAudioEngineTracker *tracker = objc_getAssociatedObject(self, &kEngineTrackerKey);
        if (tracker) unit = tracker.trackedUnit;
    }
    if (unit) {
        if (auto ctx = FindUnit(unit)) {
            ctx->resetPending.store(true, std::memory_order_release);
        }
    }
}

void HookedEngineReset(id self, SEL _cmd) {
    DetachAudioEngineUnit(self, true);
    if (gOrigEngineReset) gOrigEngineReset(self, _cmd);
}

void InstallAVAudioEngineHook() {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class engineCls = NSClassFromString(@"AVAudioEngine");
        if (!engineCls) return;

        if (Method m = class_getInstanceMethod(engineCls, sel_registerName("prepare"))) {
            gOrigEnginePrepare = reinterpret_cast<FnEnginePrepare>(
                reinterpret_cast<uintptr_t>(method_getImplementation(m)));
            method_setImplementation(m, reinterpret_cast<IMP>(reinterpret_cast<uintptr_t>(&HookedEnginePrepare)));
        }
        if (Method m = class_getInstanceMethod(engineCls, sel_registerName("startAndReturnError:"))) {
            gOrigEngineStart = reinterpret_cast<FnEngineStart>(
                reinterpret_cast<uintptr_t>(method_getImplementation(m)));
            method_setImplementation(m, reinterpret_cast<IMP>(reinterpret_cast<uintptr_t>(&HookedEngineStart)));
        }
        if (Method m = class_getInstanceMethod(engineCls, sel_registerName("stop"))) {
            gOrigEngineStop = reinterpret_cast<FnEngineStop>(
                reinterpret_cast<uintptr_t>(method_getImplementation(m)));
            method_setImplementation(m, reinterpret_cast<IMP>(reinterpret_cast<uintptr_t>(&HookedEngineStop)));
        }
        if (Method m = class_getInstanceMethod(engineCls, sel_registerName("reset"))) {
            gOrigEngineReset = reinterpret_cast<FnEngineReset>(
                reinterpret_cast<uintptr_t>(method_getImplementation(m)));
            method_setImplementation(m, reinterpret_cast<IMP>(reinterpret_cast<uintptr_t>(&HookedEngineReset)));
        }
    });
}

} // namespace

void RegisterBridgeAudioUnit(AudioUnit unit) {
    if (!unit) return;
    {
        std::lock_guard<std::mutex> lock(gBridgeUnitMutex);
        for (size_t i = 0; i < kMaxBridgeUnits; ++i) {
            if (gBridgeUnits[i].load(std::memory_order_relaxed) == unit) {
                break;
            }
            if (gBridgeUnits[i].load(std::memory_order_relaxed) == nullptr) {
                gBridgeUnits[i].store(unit, std::memory_order_release);
                break;
            }
        }
    }
    // If OnNew already tracked this unit before RegisterBridgeAudioUnit was called, untrack it cleanly.
    UntrackUnit(unit, 0, true);
}

void UnregisterBridgeAudioUnit(AudioUnit unit) {
    if (!unit) return;
    std::lock_guard<std::mutex> lock(gBridgeUnitMutex);
    for (size_t i = 0; i < kMaxBridgeUnits; ++i) {
        if (gBridgeUnits[i].load(std::memory_order_relaxed) == unit) {
            gBridgeUnits[i].store(nullptr, std::memory_order_release);
        }
    }
}

void RefreshAudioUnitFormats() {
    std::vector<std::shared_ptr<Unit>> snapshot;
    auto &r = Units();
    { std::lock_guard<std::mutex> lock(r.mutex); for (auto &i : r.units) snapshot.push_back(i.second); }
    for (auto &ctx : snapshot) Refresh(*ctx);
}

void InstallAudioUnitHook() {
    (void)Units(); // Initialize the registry before any render import becomes visible.
    const AudioImport list[] = {
        BindAudio("AudioComponentInstanceNew", &AudioComponentInstanceNew, &OnNew),
        BindAudio("AudioUnitSetProperty", &AudioUnitSetProperty, &OnSet),
        BindAudio("AudioUnitAddRenderNotify", &AudioUnitAddRenderNotify, &OnNotify),
        BindAudio<decltype(&AudioUnitRender)>("AudioUnitRender", &AudioUnitRender, &OnRender),
        BindAudio("AudioUnitInitialize", &AudioUnitInitialize, &OnInitialize),
        BindAudio("AudioUnitReset", &AudioUnitReset, &OnReset),
        BindAudio("AUGraphSetNodeInputCallback", &AUGraphSetNodeInputCallback, &OnGraph),
        BindAudio("AudioComponentInstanceDispose", &AudioComponentInstanceDispose, &OnDispose)
    };
    SymbolHook::Register(list, sizeof(list) / sizeof(*list));
    InstallAVAudioEngineHook();
}
} // namespace spatial
