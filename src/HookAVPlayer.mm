#include "AudioDiagnostics.h"
#include "PipelineCoordinator.h"
#include "RouteMonitor.h"
#include "SpatialEngine.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <MediaToolbox/MediaToolbox.h>
#import <objc/runtime.h>
#include <atomic>
#include <dlfcn.h>
#include <limits>

namespace spatial {
namespace {
char itemAttemptKey;
char installedTokenKey;
char itemObserverKey;
char mixCoordinatorKey;
char assetKvoContext;

void AttachTapToPlayerItemIfEligible(AVPlayerItem *item);
void ClearInstalledMixIfPresent(AVPlayerItem *item);
bool ProtectionIsClear(AVAsset *asset);
void InstallMix(AVPlayerItem *item, AVAsset *asset);
} // namespace
} // namespace spatial

@interface SpatialTapCoordinator : NSObject {
@public
    std::atomic<bool> _bypassed;
    std::atomic<bool> _cancelled;
    std::atomic<int> _activeTaps;
}
@property (nonatomic, weak) AVPlayerItem *item;
@property (nonatomic, readonly, strong) dispatch_source_t fallbackSource;
@property (nonatomic, readonly, strong) NSObject *token;
- (instancetype)initWithItem:(AVPlayerItem *)item;
- (void)incrementTap;
- (void)decrementTap;
- (void)triggerFallback;
- (void)cancel;
@end

@implementation SpatialTapCoordinator
- (instancetype)initWithItem:(AVPlayerItem *)item {
    if ((self = [super init])) {
        _bypassed.store(false, std::memory_order_relaxed);
        _cancelled.store(false, std::memory_order_relaxed);
        _activeTaps.store(0, std::memory_order_relaxed);
        _item = item;
        _token = [NSObject new];
        dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0, dispatch_get_main_queue());
        if (!src) return nil;
        __weak SpatialTapCoordinator *weakSelf = self;
        dispatch_source_set_event_handler(src, ^{
            SpatialTapCoordinator *strongSelf = weakSelf;
            if (!strongSelf) return;
            AVPlayerItem *owner = strongSelf.item;
            if (!owner) return;
            id currentToken = objc_getAssociatedObject(owner, &spatial::installedTokenKey);
            if (currentToken == strongSelf.token) {
                objc_setAssociatedObject(owner, &spatial::installedTokenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (owner.audioMix) {
                    owner.audioMix = nil;
                    spatial::Trace(spatial::AudioEvent::TapFallbackCleared);
                }
            }
        });
        dispatch_resume(src);
        _fallbackSource = src;
    }
    return self;
}
- (void)incrementTap {
    _activeTaps.fetch_add(1, std::memory_order_relaxed);
}
- (void)decrementTap {
    if (_activeTaps.fetch_sub(1, std::memory_order_acq_rel) <= 1) {
        [self cancel];
    }
}
- (void)triggerFallback {
    if (!_bypassed.exchange(true, std::memory_order_acq_rel)) {
        spatial::Trace(spatial::AudioEvent::TapSourceError);
        if (!_cancelled.load(std::memory_order_acquire) && _fallbackSource) {
            dispatch_source_merge_data(_fallbackSource, 1);
        }
    }
}
- (void)cancel {
    if (!_cancelled.exchange(true, std::memory_order_acq_rel) && _fallbackSource) {
        dispatch_source_cancel(_fallbackSource);
    }
}
- (void)dealloc {
    [self cancel];
}
@end

@interface SpatialAssetObserver : NSObject
@property (nonatomic, weak) AVPlayerItem *item;
@property (nonatomic, strong) AVAsset *observedAsset;
- (instancetype)initWithItem:(AVPlayerItem *)item asset:(AVAsset *)asset;
@end

@implementation SpatialAssetObserver
- (instancetype)initWithItem:(AVPlayerItem *)item asset:(AVAsset *)asset {
    if ((self = [super init])) {
        _item = item;
        _observedAsset = asset;
        [_observedAsset addObserver:self
                         forKeyPath:@"hasProtectedContent"
                            options:NSKeyValueObservingOptionNew
                            context:&spatial::assetKvoContext];
        [_observedAsset addObserver:self
                         forKeyPath:@"tracks"
                            options:NSKeyValueObservingOptionNew
                            context:&spatial::assetKvoContext];
    }
    return self;
}
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (context != &spatial::assetKvoContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    (void)keyPath;
    (void)object;
    (void)change;
    __weak AVPlayerItem *weakItem = self.item;
    AVAsset *asset = self.observedAsset;
    dispatch_async(dispatch_get_main_queue(), ^{
        AVPlayerItem *owner = weakItem;
        if (!owner || owner.asset != asset) return;
        if (!spatial::ProtectionIsClear(asset)) {
            spatial::ClearInstalledMixIfPresent(owner);
            return;
        }
        if (!owner.audioMix) {
            spatial::InstallMix(owner, asset);
        }
    });
}
- (void)dealloc {
    if (_observedAsset) {
        [_observedAsset removeObserver:self forKeyPath:@"hasProtectedContent" context:&spatial::assetKvoContext];
        [_observedAsset removeObserver:self forKeyPath:@"tracks" context:&spatial::assetKvoContext];
        _observedAsset = nil;
    }
}
@end

namespace spatial {
namespace {

struct TapContext {
    SpatialTapCoordinator *coordinator;
    SpatialStreamProcessor dsp;
    PcmFormat format{};
};

void TapInit(MTAudioProcessingTapRef, void *client, void **out) {
    SpatialTapCoordinator *coord = (__bridge SpatialTapCoordinator *)client;
    if (coord) [coord incrementTap];
    *out = new TapContext{coord, {}, {}};
    PipelineCoordinator::RegisterStream(AudioPipelineKind::AVPlayer);
}
void TapFinalize(MTAudioProcessingTapRef tap) {
    auto *ctx = static_cast<TapContext *>(MTAudioProcessingTapGetStorage(tap));
    if (ctx) {
        if (ctx->coordinator) [ctx->coordinator decrementTap];
        delete ctx;
    }
    PipelineCoordinator::UnregisterStream(AudioPipelineKind::AVPlayer);
}
void TapPrepare(MTAudioProcessingTapRef tap, CMItemCount, const AudioStreamBasicDescription *asbd) {
    auto *ctx = static_cast<TapContext *>(MTAudioProcessingTapGetStorage(tap));
    ctx->format = asbd ? PcmFormat::From(*asbd) : PcmFormat{};
    ctx->dsp.Reset();
    Trace(AudioEvent::TapPrepared);
}
void TapUnprepare(MTAudioProcessingTapRef tap) {
    auto *ctx = static_cast<TapContext *>(MTAudioProcessingTapGetStorage(tap));
    ctx->format = {};
    ctx->dsp.Reset();
}
void TapProcess(MTAudioProcessingTapRef tap, CMItemCount requested, MTAudioProcessingTapFlags,
                AudioBufferList *data, CMItemCount *actual, MTAudioProcessingTapFlags *flags) {
    Trace(AudioEvent::TapProcess);
    auto *ctx = static_cast<TapContext *>(MTAudioProcessingTapGetStorage(tap));
    *actual = 0;
    *flags = 0;
    if (MTAudioProcessingTapGetSourceAudio(tap, requested, data, flags, nullptr, actual) != noErr) {
        *actual = 0; *flags = 0;
        if (ctx && ctx->coordinator) [ctx->coordinator triggerFallback];
        return;
    }
    if (!ctx || (ctx->coordinator && ctx->coordinator->_bypassed.load(std::memory_order_acquire))) return;
    const auto route = RouteMonitor::ProcessingGeneration();
    if (!route || *actual <= 0 || *actual > requested || *actual > std::numeric_limits<uint32_t>::max()) return;
    const auto frames = static_cast<uint32_t>(*actual);
    if (!ctx->format.Fits(data, frames)) return;
    ScopedDspGuard guard;
    if (guard.entered && PipelineCoordinator::TryAcquire(AudioPipelineKind::AVPlayer)) {
        if (*flags & kMTAudioProcessingTapFlag_StartOfStream) ctx->dsp.Reset();
        ctx->dsp.ProcessAudioBufferList(data, frames, ctx->format, route);
    }
}

constexpr FourCharCode FourCC(const char (&s)[5]) {
    return (static_cast<FourCharCode>(static_cast<uint8_t>(s[0])) << 24) |
           (static_cast<FourCharCode>(static_cast<uint8_t>(s[1])) << 16) |
           (static_cast<FourCharCode>(static_cast<uint8_t>(s[2])) << 8) |
           static_cast<FourCharCode>(static_cast<uint8_t>(s[3]));
}

bool TrackIsClear(AVAssetTrack *track) {
    static NSString * const kProtectedCharacteristic = []() -> NSString * {
        auto *sym = static_cast<NSString * const *>(
            dlsym(RTLD_DEFAULT, "AVMediaCharacteristicContainsProtectedContent"));
        return (sym && *sym) ? *sym : @"public.protected-content";
    }();
    if ([track hasMediaCharacteristic:kProtectedCharacteristic] || !track.decodable) {
        Trace(AudioEvent::ProtectedItem);
        Trace(AudioEvent::DRMDetected);
        return false;
    }
    for (id descObj in track.formatDescriptions) {
        CMFormatDescriptionRef desc = (__bridge CMFormatDescriptionRef)descObj;
        if (!desc) continue;
        const FourCharCode subType = CMFormatDescriptionGetMediaSubType(desc);
        if (subType == FourCC("enca") || subType == FourCC("drms") ||
            subType == FourCC("drmi") || subType == FourCC("paac")) {
            Trace(AudioEvent::ProtectedItem);
            Trace(AudioEvent::DRMDetected);
            return false;
        }
        NSDictionary *exts = (__bridge NSDictionary *)CMFormatDescriptionGetExtensions(desc);
        if (exts) {
            id prot = exts[@"ProtectedContent"];
            if (prot && (![prot respondsToSelector:@selector(boolValue)] || [prot boolValue])) {
                Trace(AudioEvent::ProtectedItem);
                Trace(AudioEvent::DRMDetected);
                return false;
            }
            id atomsObj = exts[@"SampleDescriptionExtensionAtoms"];
            if ([atomsObj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *atoms = (NSDictionary *)atomsObj;
                if (atoms[@"sinf"] || atoms[@"schm"] || atoms[@"schi"]) {
                    Trace(AudioEvent::ProtectedItem);
                    Trace(AudioEvent::DRMDetected);
                    return false;
                }
            }
        }
    }
    return true;
}

bool ProtectionIsClear(AVAsset *asset) {
    if ([asset statusOfValueForKey:@"hasProtectedContent" error:nullptr] != AVKeyValueStatusLoaded) {
        Trace(AudioEvent::UnknownProtection);
        return false;
    }
    if (asset.hasProtectedContent) {
        Trace(AudioEvent::ProtectedItem);
        Trace(AudioEvent::DRMDetected);
        return false;
    }
    if ([asset statusOfValueForKey:@"tracks" error:nullptr] == AVKeyValueStatusLoaded) {
        for (AVAssetTrack *track in [asset tracksWithMediaType:AVMediaTypeAudio]) {
            if (!TrackIsClear(track)) return false;
        }
    }
    return true;
}

bool IsHLSAsset(AVAsset *asset) {
    if ([asset isKindOfClass:[AVURLAsset class]]) {
        NSString *ext = ((AVURLAsset *)asset).URL.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"m3u8"] || [ext isEqualToString:@"m3u"]) return true;
    }
    return false;
}

bool SupportsMixedTrack() {
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000
    if (@available(iOS 27.0, *)) return true;
#endif
    return false;
}

void ClearInstalledMixIfPresent(AVPlayerItem *item) {
    if (!item) return;
    if (objc_getAssociatedObject(item, &installedTokenKey)) {
        objc_setAssociatedObject(item, &installedTokenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (item.audioMix) {
            item.audioMix = nil;
            Trace(AudioEvent::TapFallbackCleared);
        }
    }
}

void EnsureAssetObserver(AVPlayerItem *item, AVAsset *asset) {
    if (!item || !asset) return;
    if (!objc_getAssociatedObject(item, &itemObserverKey)) {
        SpatialAssetObserver *observer = [[SpatialAssetObserver alloc] initWithItem:item asset:asset];
        objc_setAssociatedObject(item, &itemObserverKey, observer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

void InstallMix(AVPlayerItem *item, AVAsset *asset) {
    if (!item || item.asset != asset) return;
    if (!ProtectionIsClear(asset)) {
        ClearInstalledMixIfPresent(item);
        if ([asset statusOfValueForKey:@"hasProtectedContent" error:nullptr] != AVKeyValueStatusLoaded)
            objc_setAssociatedObject(item, &itemAttemptKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (item.audioMix) return;

    NSMutableArray<AVMutableAudioMixInputParameters *> *params = [NSMutableArray array];
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000
    if (@available(iOS 27.0, *)) {
        AVMutableAudioMixInputParameters *all = [AVMutableAudioMixInputParameters audioMixInputParameters];
        all.trackID = AVAudioMixInputParametersTrackMixID;
        [params addObject:all];
    }
#endif
    if (!params.count) {
        if (IsHLSAsset(asset)) {
            Trace(AudioEvent::HLSAssetSeen);
            Trace(AudioEvent::UnsupportedItem);
            return;
        }
        if ([asset statusOfValueForKey:@"tracks" error:nullptr] != AVKeyValueStatusLoaded) {
            objc_setAssociatedObject(item, &itemAttemptKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        NSArray<AVAssetTrack *> *audioTracks = [asset tracksWithMediaType:AVMediaTypeAudio];
        if (!audioTracks.count) {
            // Async streaming assets may populate audio tracks after initial load; keep retryable.
            objc_setAssociatedObject(item, &itemAttemptKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            Trace(AudioEvent::UnsupportedItem);
            return;
        }
        for (AVAssetTrack *track in audioTracks) {
            if (!TrackIsClear(track)) return;
            if (track.trackID != kCMPersistentTrackID_Invalid)
                [params addObject:[AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track]];
        }
    }
    if (!params.count) { Trace(AudioEvent::UnsupportedItem); return; }

    __attribute__((objc_precise_lifetime)) SpatialTapCoordinator *coordinator = [[SpatialTapCoordinator alloc] initWithItem:item];
    if (!coordinator) return;

    MTAudioProcessingTapCallbacks cb{};
    cb.version = kMTAudioProcessingTapCallbacksVersion_0;
    cb.clientInfo = (__bridge void *)coordinator;
    cb.init = TapInit; cb.finalize = TapFinalize; cb.prepare = TapPrepare;
    cb.unprepare = TapUnprepare; cb.process = TapProcess;
    for (AVMutableAudioMixInputParameters *p in params) {
        MTAudioProcessingTapRef tap = nullptr;
        if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &cb, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) != noErr || !tap) {
            [coordinator cancel];
            return;
        }
        p.audioTapProcessor = tap;
        CFRelease(tap);
    }
    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
    mix.inputParameters = params;
    objc_setAssociatedObject(mix, &mixCoordinatorKey, coordinator, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (item.audioMix || !ProtectionIsClear(asset)) {
        [coordinator cancel];
        return;
    }
    objc_setAssociatedObject(item, &installedTokenKey, coordinator.token, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    item.audioMix = mix;
    Trace(AudioEvent::TapAttached);
}

void AttachTapToPlayerItemIfEligible(AVPlayerItem *item) {
    if (!item) return;
    __weak AVPlayerItem *weakItem = item;
    dispatch_async(dispatch_get_main_queue(), ^{
        AVPlayerItem *owner = weakItem;
        if (!owner) return;
        AVAsset *asset = owner.asset;
        if (!asset) return;
        if (!SupportsMixedTrack() && IsHLSAsset(asset)) {
            if (!objc_getAssociatedObject(owner, &itemAttemptKey)) {
                objc_setAssociatedObject(owner, &itemAttemptKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                Trace(AudioEvent::HLSAssetSeen);
                Trace(AudioEvent::UnsupportedItem);
            }
            return;
        }
        EnsureAssetObserver(owner, asset);
        if (objc_getAssociatedObject(owner, &installedTokenKey)) {
            if (!ProtectionIsClear(asset)) ClearInstalledMixIfPresent(owner);
            return;
        }
        if (owner.audioMix || objc_getAssociatedObject(owner, &itemAttemptKey)) return;
        objc_setAssociatedObject(owner, &itemAttemptKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSArray *keys = SupportsMixedTrack() ? @[@"hasProtectedContent"] : @[@"hasProtectedContent", @"tracks"];
        [asset loadValuesAsynchronouslyForKeys:keys completionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{ InstallMix(weakItem, asset); });
        }];
    });
}
} // namespace
} // namespace spatial

@interface AVPlayerItem (SpatialAudioHook)
- (instancetype)spatial_initWithAsset:(AVAsset *)asset automaticallyLoadedAssetKeys:(NSArray *)keys __attribute__((objc_method_family(init)));
- (instancetype)spatial_initWithAsset:(AVAsset *)asset __attribute__((objc_method_family(init)));
- (instancetype)spatial_itemInitWithURL:(NSURL *)url __attribute__((objc_method_family(init)));
- (id)spatial_copyWithZone:(NSZone *)zone __attribute__((objc_method_family(copy)));
@end
@implementation AVPlayerItem (SpatialAudioHook)
- (instancetype)spatial_initWithAsset:(AVAsset *)asset automaticallyLoadedAssetKeys:(NSArray *)keys {
    self = [self spatial_initWithAsset:asset automaticallyLoadedAssetKeys:keys];
    spatial::AttachTapToPlayerItemIfEligible(self);
    return self;
}
- (instancetype)spatial_initWithAsset:(AVAsset *)asset {
    self = [self spatial_initWithAsset:asset];
    spatial::AttachTapToPlayerItemIfEligible(self);
    return self;
}
- (instancetype)spatial_itemInitWithURL:(NSURL *)url {
    self = [self spatial_itemInitWithURL:url];
    spatial::AttachTapToPlayerItemIfEligible(self);
    return self;
}
- (id)spatial_copyWithZone:(NSZone *)zone {
    id copy = [self spatial_copyWithZone:zone];
    if ([copy isKindOfClass:[AVPlayerItem class]]) {
        spatial::AttachTapToPlayerItemIfEligible((AVPlayerItem *)copy);
    }
    return copy;
}
@end

@interface AVPlayer (SpatialAudioHook)
- (instancetype)spatial_initWithURL:(NSURL *)url __attribute__((objc_method_family(init)));
- (instancetype)spatial_initWithPlayerItem:(AVPlayerItem *)item __attribute__((objc_method_family(init)));
- (void)spatial_replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item;
- (void)spatial_play;
- (void)spatial_setRate:(float)rate;
@end

@implementation AVPlayer (SpatialAudioHook)
- (instancetype)spatial_initWithURL:(NSURL *)url {
    self = [self spatial_initWithURL:url];
    spatial::AttachTapToPlayerItemIfEligible(self.currentItem);
    return self;
}

- (instancetype)spatial_initWithPlayerItem:(AVPlayerItem *)item {
    self = [self spatial_initWithPlayerItem:item];
    spatial::AttachTapToPlayerItemIfEligible(self.currentItem);
    return self;
}

- (void)spatial_replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item {
    if (item) {
        spatial::AttachTapToPlayerItemIfEligible(item);
    }
    [self spatial_replaceCurrentItemWithPlayerItem:item];
}

- (void)spatial_play {
    spatial::AttachTapToPlayerItemIfEligible(self.currentItem);
    [self spatial_play];
}

- (void)spatial_setRate:(float)rate {
    if (rate != 0.0f) {
        spatial::AttachTapToPlayerItemIfEligible(self.currentItem);
    }
    [self spatial_setRate:rate];
}

@end

@interface AVQueuePlayer (SpatialAudioHook)
- (instancetype)spatial_initWithItems:(NSArray<AVPlayerItem *> *)items __attribute__((objc_method_family(init)));
- (void)spatial_insertItem:(AVPlayerItem *)item afterItem:(AVPlayerItem *)afterItem;
@end

@implementation AVQueuePlayer (SpatialAudioHook)

- (instancetype)spatial_initWithItems:(NSArray<AVPlayerItem *> *)items {
    self = [self spatial_initWithItems:items];
    for (AVPlayerItem *item in self.items) spatial::AttachTapToPlayerItemIfEligible(item);
    return self;
}

- (void)spatial_insertItem:(AVPlayerItem *)item afterItem:(AVPlayerItem *)afterItem {
    if (item) {
        spatial::AttachTapToPlayerItemIfEligible(item);
    }
    [self spatial_insertItem:item afterItem:afterItem];
}

@end

namespace spatial {

void InstallAVPlayerHook() {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        auto swizzle = [](Class cls, SEL origSel, SEL newSel) {
            Method m1 = class_getInstanceMethod(cls, origSel);
            Method m2 = class_getInstanceMethod(cls, newSel);
            if (m1 && m2) {
                if (class_addMethod(cls, origSel, method_getImplementation(m2), method_getTypeEncoding(m2))) {
                    class_replaceMethod(cls, newSel, method_getImplementation(m1), method_getTypeEncoding(m1));
                } else {
                    method_exchangeImplementations(m1, m2);
                }
            }
        };
        swizzle([AVPlayerItem class], @selector(initWithAsset:automaticallyLoadedAssetKeys:), @selector(spatial_initWithAsset:automaticallyLoadedAssetKeys:));
        swizzle([AVPlayerItem class], @selector(initWithAsset:), @selector(spatial_initWithAsset:));
        swizzle([AVPlayerItem class], @selector(initWithURL:), @selector(spatial_itemInitWithURL:));
        swizzle([AVPlayerItem class], @selector(copyWithZone:), @selector(spatial_copyWithZone:));
        swizzle([AVPlayer class], @selector(initWithURL:), @selector(spatial_initWithURL:));
        swizzle([AVPlayer class], @selector(initWithPlayerItem:), @selector(spatial_initWithPlayerItem:));
        swizzle([AVPlayer class], @selector(replaceCurrentItemWithPlayerItem:), @selector(spatial_replaceCurrentItemWithPlayerItem:));
        swizzle([AVPlayer class], @selector(play), @selector(spatial_play));
        swizzle([AVPlayer class], @selector(setRate:), @selector(spatial_setRate:));
        swizzle([AVQueuePlayer class], @selector(initWithItems:), @selector(spatial_initWithItems:));
        swizzle([AVQueuePlayer class], @selector(insertItem:afterItem:), @selector(spatial_insertItem:afterItem:));
    });
}

} // namespace spatial
