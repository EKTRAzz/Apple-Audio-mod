#include "AudioDiagnostics.h"
#include "PipelineCoordinator.h"
#include "RouteMonitor.h"
#include "SpatialEngine.h"

#import <AVFoundation/AVFoundation.h>
#import <MediaToolbox/MediaToolbox.h>
#import <objc/runtime.h>
#include <limits>

namespace spatial {
namespace {

char itemAttemptKey;

struct TapContext {
    dispatch_source_t fallback;
    SpatialStreamProcessor dsp;
    PcmFormat format{};
};

void TapInit(MTAudioProcessingTapRef, void *client, void **out) {
    *out = new TapContext{(__bridge dispatch_source_t)client, {}, {}};
    PipelineCoordinator::RegisterStream(AudioPipelineKind::AVPlayer);
}
void TapFinalize(MTAudioProcessingTapRef tap) {
    delete static_cast<TapContext *>(MTAudioProcessingTapGetStorage(tap));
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
        Trace(AudioEvent::TapSourceError);
        dispatch_source_merge_data(ctx->fallback, 1);
        return;
    }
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

bool ProtectionIsClear(AVAsset *asset) {
    if ([asset statusOfValueForKey:@"hasProtectedContent" error:nullptr] != AVKeyValueStatusLoaded) {
        Trace(AudioEvent::UnknownProtection);
        return false;
    }
    if (asset.hasProtectedContent) {
        Trace(AudioEvent::ProtectedItem);
        return false;
    }
    return true;
}

bool SupportsMixedTrack() {
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000
    if (@available(iOS 27.0, *)) return true;
#endif
    return false;
}

void InstallMix(AVPlayerItem *item, AVAsset *asset) {
    if (!item || item.asset != asset || item.audioMix) return;
    if (!ProtectionIsClear(asset)) {
        if ([asset statusOfValueForKey:@"hasProtectedContent" error:nullptr] != AVKeyValueStatusLoaded)
            objc_setAssociatedObject(item, &itemAttemptKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    NSMutableArray<AVMutableAudioMixInputParameters *> *params = [NSMutableArray array];
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000
    if (@available(iOS 27.0, *)) {
        AVMutableAudioMixInputParameters *all = [AVMutableAudioMixInputParameters audioMixInputParameters];
        all.trackID = AVAudioMixInputParametersTrackMixID;
        [params addObject:all];
    }
#endif
    if (!params.count) {
        if ([asset isKindOfClass:[AVURLAsset class]]) {
            NSString *ext = ((AVURLAsset *)asset).URL.pathExtension.lowercaseString;
            if ([ext isEqualToString:@"m3u8"] || [ext isEqualToString:@"m3u"]) { Trace(AudioEvent::UnsupportedItem); return; }
        }
        if ([asset statusOfValueForKey:@"tracks" error:nullptr] != AVKeyValueStatusLoaded) {
            objc_setAssociatedObject(item, &itemAttemptKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        for (AVAssetTrack *track in [asset tracksWithMediaType:AVMediaTypeAudio]) {
            if (track.trackID != kCMPersistentTrackID_Invalid)
                [params addObject:[AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track]];
        }
    }
    if (!params.count) { Trace(AudioEvent::UnsupportedItem); return; }

    __weak AVPlayerItem *weakItem = item;
    __block __weak AVAudioMix *installedMix = nil;
    __attribute__((objc_precise_lifetime)) dispatch_source_t fallback = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0, dispatch_get_main_queue());
    if (!fallback) return;
    dispatch_source_set_event_handler(fallback, ^{
        AVPlayerItem *owner = weakItem;
        AVAudioMix *ours = installedMix;
        if (owner && ours && owner.audioMix == ours) owner.audioMix = nil;
    });
    dispatch_resume(fallback);

    MTAudioProcessingTapCallbacks cb{};
    cb.version = kMTAudioProcessingTapCallbacksVersion_0;
    cb.clientInfo = (__bridge void *)fallback;
    cb.init = TapInit; cb.finalize = TapFinalize; cb.prepare = TapPrepare;
    cb.unprepare = TapUnprepare; cb.process = TapProcess;
    for (AVMutableAudioMixInputParameters *p in params) {
        MTAudioProcessingTapRef tap = nullptr;
        if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &cb, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) != noErr || !tap)
            return;
        p.audioTapProcessor = tap;
        CFRelease(tap);
    }
    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
    mix.inputParameters = params;
    if (item.audioMix || !ProtectionIsClear(asset)) return;
    item.audioMix = mix;
    installedMix = item.audioMix;
    Trace(AudioEvent::TapAttached);
}

void AttachTapToPlayerItemIfEligible(AVPlayerItem *item) {
    if (!item) return;
    __weak AVPlayerItem *weakItem = item;
    dispatch_async(dispatch_get_main_queue(), ^{
        AVPlayerItem *owner = weakItem;
        if (!owner || owner.audioMix || objc_getAssociatedObject(owner, &itemAttemptKey)) return;
        AVAsset *asset = owner.asset;
        if (!asset) return;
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
@end

@interface AVPlayer (SpatialAudioHook)
- (instancetype)spatial_initWithURL:(NSURL *)url __attribute__((objc_method_family(init)));
- (instancetype)spatial_initWithPlayerItem:(AVPlayerItem *)item __attribute__((objc_method_family(init)));
- (void)spatial_replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item;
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
        swizzle([AVPlayer class], @selector(initWithURL:), @selector(spatial_initWithURL:));
        swizzle([AVPlayer class], @selector(initWithPlayerItem:), @selector(spatial_initWithPlayerItem:));
        swizzle([AVPlayer class], @selector(replaceCurrentItemWithPlayerItem:), @selector(spatial_replaceCurrentItemWithPlayerItem:));
        swizzle([AVQueuePlayer class], @selector(initWithItems:), @selector(spatial_initWithItems:));
        swizzle([AVQueuePlayer class], @selector(insertItem:afterItem:), @selector(spatial_insertItem:afterItem:));
    });
}

} // namespace spatial
