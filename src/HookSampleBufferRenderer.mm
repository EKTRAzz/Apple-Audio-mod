#include "AudioDiagnostics.h"
#include "AudioUnitBridge.h"
#include "PipelineCoordinator.h"
#include "RouteMonitor.h"
#include "SpatialConfig.h"
#include "SpatialEngine.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>
#include <mutex>
#include <vector>

namespace spatial {
namespace {

static const void *kSpatialSbrCtxKey = &kSpatialSbrCtxKey;
static const void *kSpatialSyncKey = &kSpatialSyncKey;
static const void *kSpatialParentRendererKey = &kSpatialParentRendererKey;

// Custom non-zero status tells AudioConverterFillComplexBuffer that this sample buffer's
// input packets are exhausted without signalling stream-level EOF (which resets MDCT state).
constexpr OSStatus kNoMoreInputPacketsStatus =
    (static_cast<OSStatus>('n') << 24) |
    (static_cast<OSStatus>('d') << 16) |
    (static_cast<OSStatus>('a') << 8) |
    static_cast<OSStatus>('t');

bool IsSupportedPcmSampleRate(double sr) {
    return (sr >= 47900.0 && sr <= 48100.0) || (sr >= 44000.0 && sr <= 44200.0);
}

bool IsSupportedCompressedFormat(AudioFormatID fmtId) {
    return (fmtId == kAudioFormatMPEG4AAC ||
            fmtId == kAudioFormatMPEG4AAC_HE ||
            fmtId == kAudioFormatMPEG4AAC_HE_V2 ||
            fmtId == kAudioFormatMPEG4AAC_LD ||
            fmtId == kAudioFormatMPEG4AAC_ELD ||
            fmtId == kAudioFormatOpus ||
            fmtId == kAudioFormatMPEGLayer3);
}

AudioStreamBasicDescription MakeInterleavedFloat32Asbd(double sampleRate) {
    AudioStreamBasicDescription asbd{};
    asbd.mSampleRate       = sampleRate;
    asbd.mFormatID         = kAudioFormatLinearPCM;
    asbd.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket   = 2 * sizeof(float);
    asbd.mFramesPerPacket  = 1;
    asbd.mBytesPerFrame    = 2 * sizeof(float);
    asbd.mChannelsPerFrame = 2;
    asbd.mBitsPerChannel   = 32;
    return asbd;
}

OSStatus CreateInterleavedPcmSampleBuffer(CMBlockBufferRef data,
                                          CMFormatDescriptionRef format,
                                          CMItemCount frameCount,
                                          CMTime pts,
                                          CMSampleBufferRef *outBuffer) {
    return CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        kCFAllocatorDefault, data, format, frameCount, pts, nullptr, outBuffer);
}

void PropagateAudioAttachments(CMSampleBufferRef src, CMSampleBufferRef dst) {
    if (!src || !dst) return;
    CMPropagateAttachments(src, dst);
    // Preserve trim durations (even if ShouldNotPropagate) so AVSampleBufferAudioRenderer
    // applies native sample-accurate trimming and PTS alignment on the replacement PCM buffer.
    const CFStringRef trimKeys[2] = {
        kCMSampleBufferAttachmentKey_TrimDurationAtStart,
        kCMSampleBufferAttachmentKey_TrimDurationAtEnd
    };
    for (CFStringRef key : trimKeys) {
        CMAttachmentMode mode = kCMAttachmentMode_ShouldNotPropagate;
        CFTypeRef val = CMGetAttachment(src, key, &mode);
        if (val) {
            CMSetAttachment(dst, key, val, mode);
        }
    }
    // Decoder reset was already handled in-process before producing uncompressed PCM.
    CMRemoveAttachment(dst, kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding);
}

uint32_t ExtractTrimFrames(CMSampleBufferRef sb, CFStringRef key, double sampleRate) {
    if (!sb || !key || !(sampleRate > 0.0)) return 0;
    CFTypeRef val = CMGetAttachment(sb, key, nullptr);
    if (!val || CFGetTypeID(val) != CFDictionaryGetTypeID()) return 0;
    CMTime t = CMTimeMakeFromDictionary(static_cast<CFDictionaryRef>(val));
    if (!CMTIME_IS_VALID(t) || !CMTIME_IS_NUMERIC(t)) return 0;
    const double sec = CMTimeGetSeconds(t);
    if (!(sec > 0.0) || !std::isfinite(sec)) return 0;
    const long long frames = std::llround(sec * sampleRate);
    return frames > 0 ? static_cast<uint32_t>(std::min<long long>(frames, UINT32_MAX)) : 0;
}

struct CompressedDecodeFeed {
    const uint8_t *data = nullptr;
    size_t dataSize = 0;
    const AudioStreamPacketDescription *packetDescs = nullptr;
    UInt32 bytesPerPacket = 0;
    UInt32 packetCount = 0;
    UInt32 nextPacket = 0;
    AudioStreamPacketDescription singlePacketDesc{};
};

OSStatus DecodeInputDataProc(AudioConverterRef inAudioConverter,
                             UInt32 *ioNumberDataPackets,
                             AudioBufferList *ioData,
                             AudioStreamPacketDescription **outDataPacketDescription,
                             void *inUserData) {
    (void)inAudioConverter;
    auto *feed = static_cast<CompressedDecodeFeed *>(inUserData);
    if (!feed || feed->nextPacket >= feed->packetCount) {
        *ioNumberDataPackets = 0;
        if (outDataPacketDescription) *outDataPacketDescription = nullptr;
        return kNoMoreInputPacketsStatus;
    }

    UInt32 idx = feed->nextPacket++;
    if (feed->packetDescs) {
        const AudioStreamPacketDescription &desc = feed->packetDescs[idx];
        ioData->mBuffers[0].mData = const_cast<uint8_t *>(feed->data + desc.mStartOffset);
        ioData->mBuffers[0].mDataByteSize = desc.mDataByteSize;
        if (outDataPacketDescription) {
            feed->singlePacketDesc = desc;
            feed->singlePacketDesc.mStartOffset = 0;
            *outDataPacketDescription = &feed->singlePacketDesc;
        }
    } else if (feed->bytesPerPacket > 0) {
        const size_t offset = static_cast<size_t>(idx) * feed->bytesPerPacket;
        const size_t remaining = (offset < feed->dataSize) ? (feed->dataSize - offset) : 0;
        const UInt32 pktBytes = static_cast<UInt32>(remaining < feed->bytesPerPacket ? remaining : feed->bytesPerPacket);
        ioData->mBuffers[0].mData = const_cast<uint8_t *>(feed->data + offset);
        ioData->mBuffers[0].mDataByteSize = pktBytes;
        if (outDataPacketDescription) {
            feed->singlePacketDesc.mStartOffset = 0;
            feed->singlePacketDesc.mVariableFramesInPacket = 0;
            feed->singlePacketDesc.mDataByteSize = pktBytes;
            *outDataPacketDescription = &feed->singlePacketDesc;
        }
    } else {
        ioData->mBuffers[0].mData = const_cast<uint8_t *>(feed->data);
        ioData->mBuffers[0].mDataByteSize = static_cast<UInt32>(feed->dataSize);
        if (outDataPacketDescription) {
            feed->singlePacketDesc.mStartOffset = 0;
            feed->singlePacketDesc.mVariableFramesInPacket = 0;
            feed->singlePacketDesc.mDataByteSize = static_cast<UInt32>(feed->dataSize);
            *outDataPacketDescription = &feed->singlePacketDesc;
        }
    }

    *ioNumberDataPackets = 1;
    return noErr;
}

bool ExtractFloatPlanarFromAudioBufferList(const AudioBufferList *abl,
                                           const AudioStreamBasicDescription &asbd,
                                           uint32_t frameCount,
                                           std::vector<float> &outL,
                                           std::vector<float> &outR) {
    if (!abl || frameCount == 0 || asbd.mChannelsPerFrame != 2) return false;
    const bool isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    const bool planar = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const bool signedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;

    outL.resize(frameCount);
    outR.resize(frameCount);

    if (isFloat && asbd.mBitsPerChannel == 32) {
        if (planar && abl->mNumberBuffers >= 2) {
            std::memcpy(outL.data(), abl->mBuffers[0].mData, frameCount * sizeof(float));
            std::memcpy(outR.data(), abl->mBuffers[1].mData, frameCount * sizeof(float));
            return true;
        }
        if (!planar && abl->mNumberBuffers >= 1) {
            const float *src = static_cast<const float *>(abl->mBuffers[0].mData);
            for (uint32_t i = 0; i < frameCount; ++i) {
                outL[i] = src[2 * i];
                outR[i] = src[2 * i + 1];
            }
            return true;
        }
    } else if (signedInt && asbd.mBitsPerChannel == 16) {
        constexpr float kInv32768 = 1.0f / 32768.0f;
        if (planar && abl->mNumberBuffers >= 2) {
            const int16_t *l = static_cast<const int16_t *>(abl->mBuffers[0].mData);
            const int16_t *r = static_cast<const int16_t *>(abl->mBuffers[1].mData);
            for (uint32_t i = 0; i < frameCount; ++i) {
                outL[i] = static_cast<float>(l[i]) * kInv32768;
                outR[i] = static_cast<float>(r[i]) * kInv32768;
            }
            return true;
        }
        if (!planar && abl->mNumberBuffers >= 1) {
            const int16_t *src = static_cast<const int16_t *>(abl->mBuffers[0].mData);
            for (uint32_t i = 0; i < frameCount; ++i) {
                outL[i] = static_cast<float>(src[2 * i]) * kInv32768;
                outR[i] = static_cast<float>(src[2 * i + 1]) * kInv32768;
            }
            return true;
        }
    } else if (signedInt && asbd.mBitsPerChannel == 32) {
        constexpr double kInvMax = 1.0 / 2147483648.0;
        if (planar && abl->mNumberBuffers >= 2) {
            const int32_t *l = static_cast<const int32_t *>(abl->mBuffers[0].mData);
            const int32_t *r = static_cast<const int32_t *>(abl->mBuffers[1].mData);
            for (uint32_t i = 0; i < frameCount; ++i) {
                outL[i] = static_cast<float>(static_cast<double>(l[i]) * kInvMax);
                outR[i] = static_cast<float>(static_cast<double>(r[i]) * kInvMax);
            }
            return true;
        }
        if (!planar && abl->mNumberBuffers >= 1) {
            const int32_t *src = static_cast<const int32_t *>(abl->mBuffers[0].mData);
            for (uint32_t i = 0; i < frameCount; ++i) {
                outL[i] = static_cast<float>(static_cast<double>(src[2 * i]) * kInvMax);
                outR[i] = static_cast<float>(static_cast<double>(src[2 * i + 1]) * kInvMax);
            }
            return true;
        }
    }

    return false;
}

bool ConvertAblToInterleavedFloat32(const AudioBufferList *abl,
                                    const AudioStreamBasicDescription &asbd,
                                    uint32_t frameCount,
                                    float *outInterleaved) {
    if (!abl || !outInterleaved || frameCount == 0 || asbd.mChannelsPerFrame != 2) return false;
    const bool isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    const bool planar = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const bool signedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;

    if (isFloat && asbd.mBitsPerChannel == 32) {
        if (!planar && abl->mNumberBuffers >= 1) {
            std::memcpy(outInterleaved, abl->mBuffers[0].mData, static_cast<size_t>(frameCount) * 2 * sizeof(float));
            return true;
        }
        if (planar && abl->mNumberBuffers >= 2) {
            const float *l = static_cast<const float *>(abl->mBuffers[0].mData);
            const float *r = static_cast<const float *>(abl->mBuffers[1].mData);
            for (uint32_t i = 0; i < frameCount; ++i) {
                outInterleaved[2 * i] = l[i];
                outInterleaved[2 * i + 1] = r[i];
            }
            return true;
        }
    } else if (signedInt && asbd.mBitsPerChannel == 16) {
        constexpr float kInv32768 = 1.0f / 32768.0f;
        if (!planar && abl->mNumberBuffers >= 1) {
            const int16_t *src = static_cast<const int16_t *>(abl->mBuffers[0].mData);
            for (uint32_t i = 0; i < frameCount; ++i) {
                outInterleaved[2 * i] = static_cast<float>(src[2 * i]) * kInv32768;
                outInterleaved[2 * i + 1] = static_cast<float>(src[2 * i + 1]) * kInv32768;
            }
            return true;
        }
        if (planar && abl->mNumberBuffers >= 2) {
            const int16_t *l = static_cast<const int16_t *>(abl->mBuffers[0].mData);
            const int16_t *r = static_cast<const int16_t *>(abl->mBuffers[1].mData);
            for (uint32_t i = 0; i < frameCount; ++i) {
                outInterleaved[2 * i] = static_cast<float>(l[i]) * kInv32768;
                outInterleaved[2 * i + 1] = static_cast<float>(r[i]) * kInv32768;
            }
            return true;
        }
    } else if (signedInt && asbd.mBitsPerChannel == 32) {
        constexpr double kInvMax = 1.0 / 2147483648.0;
        if (!planar && abl->mNumberBuffers >= 1) {
            const int32_t *src = static_cast<const int32_t *>(abl->mBuffers[0].mData);
            for (uint32_t i = 0; i < frameCount; ++i) {
                outInterleaved[2 * i] = static_cast<float>(static_cast<double>(src[2 * i]) * kInvMax);
                outInterleaved[2 * i + 1] = static_cast<float>(static_cast<double>(src[2 * i + 1]) * kInvMax);
            }
            return true;
        }
        if (planar && abl->mNumberBuffers >= 2) {
            const int32_t *l = static_cast<const int32_t *>(abl->mBuffers[0].mData);
            const int32_t *r = static_cast<const int32_t *>(abl->mBuffers[1].mData);
            for (uint32_t i = 0; i < frameCount; ++i) {
                outInterleaved[2 * i] = static_cast<float>(static_cast<double>(l[i]) * kInvMax);
                outInterleaved[2 * i + 1] = static_cast<float>(static_cast<double>(r[i]) * kInvMax);
            }
            return true;
        }
    }

    return false;
}

void ExtractCookieBytes(CMFormatDescriptionRef fmtDesc, AudioFormatID fmtId, std::vector<uint8_t> &outCookie) {
    outCookie.clear();
    if (!fmtDesc) return;
    size_t cookieSize = 0;
    const void *cookiePtr = CMAudioFormatDescriptionGetMagicCookie(fmtDesc, &cookieSize);
    if (cookiePtr && cookieSize > 0) {
        const auto *bytes = static_cast<const uint8_t *>(cookiePtr);
        outCookie.assign(bytes, bytes + cookieSize);
        return;
    }

    NSDictionary *exts = (__bridge NSDictionary *)CMFormatDescriptionGetExtensions(fmtDesc);
    if (!exts) return;
    id atomsObj = exts[@"SampleDescriptionExtensionAtoms"];
    if (![atomsObj isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *atoms = (NSDictionary *)atomsObj;

    NSData *atomData = nil;
    if (fmtId == kAudioFormatOpus) {
        id dops = atoms[@"dOps"];
        if ([dops isKindOfClass:[NSData class]]) atomData = (NSData *)dops;
    } else {
        id esds = atoms[@"esds"];
        if ([esds isKindOfClass:[NSData class]]) atomData = (NSData *)esds;
    }
    if (atomData && atomData.length > 0) {
        const auto *bytes = static_cast<const uint8_t *>(atomData.bytes);
        outCookie.assign(bytes, bytes + atomData.length);
    }
}

bool BuildOpusHeadFromDops(const uint8_t *src, size_t len, std::vector<uint8_t> &outHead) {
    if (!src || len < 11) return false;
    if (len >= 19 && std::memcmp(src + 4, "dOps", 4) == 0) {
        src += 8;
        len -= 8;
    }
    if (len < 11 || src[0] != 0) return false;

    outHead.resize(19 + (len - 11));
    std::memcpy(outHead.data(), "OpusHead", 8);
    outHead[8]  = 1;       // OpusHead version 1
    outHead[9]  = src[1];  // OutputChannelCount
    outHead[10] = src[3];  // PreSkip LE low
    outHead[11] = src[2];  // PreSkip LE high
    outHead[12] = src[7];  // InputSampleRate LE
    outHead[13] = src[6];
    outHead[14] = src[5];
    outHead[15] = src[4];
    outHead[16] = src[9];  // OutputGain LE
    outHead[17] = src[8];
    outHead[18] = src[10]; // ChannelMappingFamily
    if (len > 11) {
        std::memcpy(outHead.data() + 19, src + 11, len - 11);
    }
    return true;
}

} // namespace
} // namespace spatial

@interface SpatialSyncHolder : NSObject
@property (nonatomic, weak) AVSampleBufferRenderSynchronizer *synchronizer;
@end

@implementation SpatialSyncHolder
@end

@interface SpatialParentRendererHolder : NSObject
@property (nonatomic, weak) AVSampleBufferAudioRenderer *renderer;
@end

@implementation SpatialParentRendererHolder
@end

namespace spatial {
namespace {

void BindSynchronizerToRenderer(AVSampleBufferAudioRenderer *renderer, AVSampleBufferRenderSynchronizer *sync) {
    if (!renderer || !sync) return;
    @synchronized(renderer) {
        SpatialSyncHolder *holder = objc_getAssociatedObject(renderer, kSpatialSyncKey);
        if (!holder) {
            holder = [[SpatialSyncHolder alloc] init];
            objc_setAssociatedObject(renderer, kSpatialSyncKey, holder, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        holder.synchronizer = sync;
    }
    CMTimebaseRef tb = sync.timebase;
    if (tb) {
        AudioUnitBridge::Shared().SetSynchronizerTimebase(tb);
    }
    AudioUnitBridge::Shared().SetVolume(renderer.volume);
    AudioUnitBridge::Shared().SetMuted(renderer.muted);
}

void UnbindSynchronizerFromRenderer(AVSampleBufferAudioRenderer *renderer, AVSampleBufferRenderSynchronizer *sync, CMTime atTime) {
    if (!renderer) return;
    @synchronized(renderer) {
        SpatialSyncHolder *holder = objc_getAssociatedObject(renderer, kSpatialSyncKey);
        if (holder && (!sync || holder.synchronizer == sync)) {
            holder.synchronizer = nil;
        }
    }
    if (sync) {
        if (CMTIME_IS_NUMERIC(atTime)) {
            AudioUnitBridge::Shared().FlushFromTime(CMTimeGetSeconds(atTime));
        } else {
            AudioUnitBridge::Shared().FlushAll();
        }
        AudioUnitBridge::Shared().ClearSynchronizerTimebase(sync.timebase);
    }
}

AVSampleBufferRenderSynchronizer *GetBoundSynchronizer(AVSampleBufferAudioRenderer *renderer) {
    if (!renderer) return nil;
    @synchronized(renderer) {
        SpatialSyncHolder *holder = objc_getAssociatedObject(renderer, kSpatialSyncKey);
        return holder ? holder.synchronizer : nil;
    }
}

bool ShouldBridgeSampleBuffer(AVSampleBufferAudioRenderer *renderer) {
    if (!renderer) return false;
    if (SpatialConfig::HookMode() != HookSelectionMode::ForceBridge) return false;
    if (!RouteMonitor::IsRouteEligible()) return false;

    AVSampleBufferRenderSynchronizer *sync = GetBoundSynchronizer(renderer);
    CMTimebaseRef tb = (sync && sync.timebase) ? sync.timebase : renderer.timebase;
    if (!tb) return false;

    const double rate = sync ? static_cast<double>(sync.rate) : CMTimebaseGetRate(tb);
    // Allow pre-buffering at rate == 0.0 and normal 1.0x playback; fall back natively for variable speed.
    const bool normalSpeed = (std::fabs(rate) < 0.01) || (std::fabs(rate - 1.0) <= 0.05);
    if (!normalSpeed) return false;

    AudioUnitBridge::Shared().SetSynchronizerTimebase(tb);
    AudioUnitBridge::Shared().SetVolume(renderer.volume);
    AudioUnitBridge::Shared().SetMuted(renderer.muted);
    return true;
}

class SampleBufferRendererCtx {
public:
    SampleBufferRendererCtx() : dsp_(std::make_unique<SpatialStreamProcessor>()) {
        PipelineCoordinator::RegisterStream(AudioPipelineKind::SampleBufferRenderer);
    }

    ~SampleBufferRendererCtx() {
        DisposeConverterLocked();
        DisposeInterleavedFormatLocked();
        PipelineCoordinator::UnregisterStream(AudioPipelineKind::SampleBufferRenderer);
    }

    void Reset() {
        std::lock_guard<std::mutex> lock(mutex_);
        if (dsp_) dsp_->Reset();
        if (converter_) AudioConverterReset(converter_);
    }

    // Returns a newly retained CMSampleBufferRef if transformed, or nullptr to pass original untouched.
    CMSampleBufferRef ProcessSampleBuffer(CMSampleBufferRef sb, bool useBridge) {
        if (!sb || !CMSampleBufferIsValid(sb) || !CMSampleBufferDataIsReady(sb)) {
            return nullptr;
        }

        CMFormatDescriptionRef fmtDesc = CMSampleBufferGetFormatDescription(sb);
        if (!fmtDesc || CMFormatDescriptionGetMediaType(fmtDesc) != kCMMediaType_Audio) {
            return nullptr;
        }

        const AudioStreamBasicDescription *inAsbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc);
        if (!inAsbd) return nullptr;

        std::lock_guard<std::mutex> lock(mutex_);

        if (inAsbd->mFormatID == kAudioFormatLinearPCM) {
            return ProcessLinearPcmLocked(sb, *inAsbd, useBridge);
        }

        if (IsSupportedCompressedFormat(inAsbd->mFormatID)) {
            return ProcessCompressedLocked(sb, fmtDesc, *inAsbd, useBridge);
        }

        return nullptr;
    }

private:
    void DisposeInterleavedFormatLocked() {
        if (interleavedFmtDesc_) {
            CFRelease(interleavedFmtDesc_);
            interleavedFmtDesc_ = nullptr;
        }
        std::memset(&interleavedAsbd_, 0, sizeof(interleavedAsbd_));
    }

    bool EnsureInterleavedPcmFormatLocked(double sampleRate) {
        if (!IsSupportedPcmSampleRate(sampleRate)) return false;
        if (interleavedFmtDesc_ && std::fabs(interleavedAsbd_.mSampleRate - sampleRate) < 1.0) {
            return true;
        }
        DisposeInterleavedFormatLocked();
        AudioStreamBasicDescription outAsbd = MakeInterleavedFloat32Asbd(sampleRate);
        CMAudioFormatDescriptionRef outFmt = nullptr;
        if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &outAsbd, 0, nullptr, 0, nullptr, nullptr, &outFmt) != noErr ||
            !outFmt) {
            return false;
        }
        interleavedAsbd_ = outAsbd;
        interleavedFmtDesc_ = outFmt;
        return true;
    }

    void DisposeConverterLocked() {
        if (converter_) {
            AudioConverterDispose(converter_);
            converter_ = nullptr;
        }
        if (converterFmtDesc_) {
            CFRelease(converterFmtDesc_);
            converterFmtDesc_ = nullptr;
        }
        std::memset(&converterInAsbd_, 0, sizeof(converterInAsbd_));
        std::memset(&converterOutAsbd_, 0, sizeof(converterOutAsbd_));
        converterCookie_.clear();
    }

    bool EnsureConverterLocked(CMFormatDescriptionRef fmtDesc, const AudioStreamBasicDescription &inAsbd) {
        ExtractCookieBytes(fmtDesc, inAsbd.mFormatID, scratchCookie_);

        const bool sameFormat = (converter_ != nullptr &&
                                 std::memcmp(&converterInAsbd_, &inAsbd, sizeof(inAsbd)) == 0 &&
                                 converterCookie_ == scratchCookie_);
        if (sameFormat) {
            return true;
        }

        DisposeConverterLocked();

        double outSr = inAsbd.mSampleRate;
        if (inAsbd.mFormatID == kAudioFormatOpus) {
            if (!IsSupportedPcmSampleRate(outSr)) {
                outSr = 48000.0;
            }
        } else if (inAsbd.mFormatID == kAudioFormatMPEG4AAC ||
                   inAsbd.mFormatID == kAudioFormatMPEG4AAC_HE ||
                   inAsbd.mFormatID == kAudioFormatMPEG4AAC_HE_V2) {
            // HE-AAC (SBR) and implicit-SBR AAC often report base sample rate (24000 / 22050) while decoding to 2x.
            if (outSr >= 22000.0 && outSr <= 24100.0) {
                outSr *= 2.0;
            }
        }
        if (!IsSupportedPcmSampleRate(outSr)) {
            Trace(AudioEvent::SampleBufferConverterFail);
            return false;
        }

        AudioStreamBasicDescription outAsbd = MakeInterleavedFloat32Asbd(outSr);

        AudioStreamBasicDescription normIn = inAsbd;
        if (normIn.mChannelsPerFrame == 0) normIn.mChannelsPerFrame = 2;
        if (normIn.mSampleRate <= 0.0) normIn.mSampleRate = outSr;

        AudioConverterRef conv = nullptr;
        OSStatus st = AudioConverterNew(&normIn, &outAsbd, &conv);
        if (st != noErr || !conv) {
            AudioStreamBasicDescription cleanIn = normIn;
            if (inAsbd.mFormatID == kAudioFormatOpus) cleanIn.mSampleRate = outSr;
            cleanIn.mFormatFlags = 0;
            cleanIn.mBytesPerPacket = 0;
            cleanIn.mFramesPerPacket = 0;
            cleanIn.mBytesPerFrame = 0;
            cleanIn.mBitsPerChannel = 0;
            st = AudioConverterNew(&cleanIn, &outAsbd, &conv);
            if ((st != noErr || !conv) && inAsbd.mFormatID == kAudioFormatOpus) {
                cleanIn.mFramesPerPacket = 960;
                st = AudioConverterNew(&cleanIn, &outAsbd, &conv);
            }
        }
        if (st != noErr || !conv) {
            Trace(AudioEvent::SampleBufferConverterFail);
            return false;
        }

        if (!scratchCookie_.empty()) {
            OSStatus cookieSt = AudioConverterSetProperty(conv,
                                                          kAudioConverterDecompressionMagicCookie,
                                                          static_cast<UInt32>(scratchCookie_.size()),
                                                          scratchCookie_.data());
            if (cookieSt != noErr && inAsbd.mFormatID == kAudioFormatOpus) {
                std::vector<uint8_t> opusHead;
                if (BuildOpusHeadFromDops(scratchCookie_.data(), scratchCookie_.size(), opusHead)) {
                    AudioConverterSetProperty(conv,
                                              kAudioConverterDecompressionMagicCookie,
                                              static_cast<UInt32>(opusHead.size()),
                                              opusHead.data());
                }
            }
        }

        CMAudioFormatDescriptionRef outFmt = nullptr;
        st = CMAudioFormatDescriptionCreate(kCFAllocatorDefault,
                                            &outAsbd,
                                            0,
                                            nullptr,
                                            0,
                                            nullptr,
                                            nullptr,
                                            &outFmt);
        if (st != noErr || !outFmt) {
            AudioConverterDispose(conv);
            Trace(AudioEvent::SampleBufferConverterFail);
            return false;
        }

        converter_ = conv;
        converterInAsbd_ = inAsbd;
        converterOutAsbd_ = outAsbd;
        converterFmtDesc_ = outFmt;
        converterCookie_ = scratchCookie_;
        if (dsp_) dsp_->Reset();
        return true;
    }

    CMSampleBufferRef ProcessLinearPcmLocked(CMSampleBufferRef sb,
                                             const AudioStreamBasicDescription &asbd,
                                             bool useBridge) {
        const auto flags = asbd.mFormatFlags;
        const bool planar = (flags & kAudioFormatFlagIsNonInterleaved) != 0;
        const bool float32 = (flags & kAudioFormatFlagIsFloat) && asbd.mBitsPerChannel == 32;
        const bool signedInt = (flags & kAudioFormatFlagIsSignedInteger) &&
                               (asbd.mBitsPerChannel == 16 || asbd.mBitsPerChannel == 32);
        const UInt32 channelsPerBuffer = planar ? 1 : 2;
        if (asbd.mChannelsPerFrame != 2 || !IsSupportedPcmSampleRate(asbd.mSampleRate) ||
            (!float32 && !signedInt) || (flags & kAudioFormatFlagIsBigEndian) ||
            asbd.mBytesPerFrame != channelsPerBuffer * (asbd.mBitsPerChannel / 8)) {
            return nullptr;
        }

        const bool allowProcess = RouteMonitor::IsRouteEligible() &&
                                  SpatialConfig::IsPipelineAllowed(static_cast<int>(AudioPipelineKind::SampleBufferRenderer));
        if (!useBridge && (!dsp_ || !dsp_->NeedsProcessing(allowProcess))) {
            return nullptr;
        }

        if (CMGetAttachment(sb, kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding, nullptr) == kCFBooleanTrue) {
            if (dsp_) dsp_->Reset();
        }

        CMItemCount numSamples = CMSampleBufferGetNumSamples(sb);
        if (numSamples <= 0 || static_cast<uint64_t>(numSamples) > UINT32_MAX / (2 * sizeof(float))) {
            return nullptr;
        }
        const size_t srcBytesPerBuffer = static_cast<size_t>(numSamples) * asbd.mBytesPerFrame;

        struct StereoABL {
            UInt32 mNumberBuffers;
            AudioBuffer mBuffers[2];
        } srcAbl{};

        CMBlockBufferRef retainedBlock = nullptr;
        OSStatus st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb,
            nullptr,
            reinterpret_cast<AudioBufferList *>(&srcAbl),
            sizeof(srcAbl),
            nullptr,
            nullptr,
            kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            &retainedBlock
        );
        if (st != noErr || srcAbl.mNumberBuffers != (planar ? 2u : 1u)) {
            if (retainedBlock) CFRelease(retainedBlock);
            return nullptr;
        }

        for (UInt32 i = 0; i < srcAbl.mNumberBuffers; ++i) {
            const AudioBuffer &buffer = srcAbl.mBuffers[i];
            if (!buffer.mData || buffer.mNumberChannels != channelsPerBuffer ||
                buffer.mDataByteSize < srcBytesPerBuffer) {
                if (retainedBlock) CFRelease(retainedBlock);
                return nullptr;
            }
        }

        if (!EnsureInterleavedPcmFormatLocked(asbd.mSampleRate)) {
            if (retainedBlock) CFRelease(retainedBlock);
            return nullptr;
        }

        const uint32_t frameCount = static_cast<uint32_t>(numSamples);
        const size_t totalOutBytes = static_cast<size_t>(frameCount) * 2 * sizeof(float);

        CMBlockBufferRef outBlock = nullptr;
        st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,
                                                nullptr,
                                                totalOutBytes,
                                                kCFAllocatorDefault,
                                                nullptr,
                                                0,
                                                totalOutBytes,
                                                kCMBlockBufferAssureMemoryNowFlag,
                                                &outBlock);
        if (st != noErr || !outBlock) {
            if (retainedBlock) CFRelease(retainedBlock);
            return nullptr;
        }

        char *dstPtr = nullptr;
        size_t dstLen = 0;
        st = CMBlockBufferGetDataPointer(outBlock, 0, nullptr, &dstLen, &dstPtr);
        if (st != noErr || !dstPtr || dstLen < totalOutBytes) {
            CFRelease(outBlock);
            if (retainedBlock) CFRelease(retainedBlock);
            return nullptr;
        }

        const CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);

        if (useBridge) {
            const double ptsSec = CMTimeGetSeconds(pts);
            if (std::isfinite(ptsSec) &&
                ExtractFloatPlanarFromAudioBufferList(reinterpret_cast<const AudioBufferList *>(&srcAbl),
                                                      asbd,
                                                      frameCount,
                                                      pcmL_,
                                                      pcmR_)) {
                if (retainedBlock) CFRelease(retainedBlock);
                const uint32_t trimStart = ExtractTrimFrames(sb, kCMSampleBufferAttachmentKey_TrimDurationAtStart, asbd.mSampleRate);
                const uint32_t trimEnd = ExtractTrimFrames(sb, kCMSampleBufferAttachmentKey_TrimDurationAtEnd, asbd.mSampleRate);
                PipelineCoordinator::ClearLease(AudioPipelineKind::SampleBufferRenderer);
                if (static_cast<uint64_t>(trimStart) + trimEnd < frameCount) {
                    const uint32_t activeFrames = frameCount - trimStart - trimEnd;
                    AudioUnitBridge::Shared().PushAudio(ptsSec,
                                                        asbd.mSampleRate,
                                                        pcmL_.data() + trimStart,
                                                        pcmR_.data() + trimStart,
                                                        activeFrames);
                    Trace(AudioEvent::SampleBufferBridgePush);
                }
                // Enqueue silent interleaved PCM buffer to keep AVSampleBufferRenderSynchronizer timeline intact.
                std::memset(dstPtr, 0, totalOutBytes);
                CMSampleBufferRef outSb = nullptr;
                st = CreateInterleavedPcmSampleBuffer(outBlock, interleavedFmtDesc_, numSamples, pts, &outSb);
                CFRelease(outBlock);
                if (st != noErr || !outSb) {
                    return nullptr;
                }
                PropagateAudioAttachments(sb, outSb);
                return outSb;
            }
        }

        const bool converted = ConvertAblToInterleavedFloat32(
            reinterpret_cast<const AudioBufferList *>(&srcAbl),
            asbd,
            frameCount,
            reinterpret_cast<float *>(dstPtr));
        if (retainedBlock) CFRelease(retainedBlock);
        if (!converted) {
            CFRelease(outBlock);
            return nullptr;
        }

        CMSampleBufferRef outSb = nullptr;
        st = CreateInterleavedPcmSampleBuffer(outBlock, interleavedFmtDesc_, numSamples, pts, &outSb);
        CFRelease(outBlock);
        if (st != noErr || !outSb) {
            return nullptr;
        }

        // Claim the pipeline only after Core Media has accepted our replacement.
        ScopedDspGuard guard;
        if (!guard.entered || !PipelineCoordinator::TryAcquire(AudioPipelineKind::SampleBufferRenderer)) {
            CFRelease(outSb);
            return nullptr;
        }

        AudioBufferList dstAbl{};
        dstAbl.mNumberBuffers = 1;
        dstAbl.mBuffers[0].mNumberChannels = 2;
        dstAbl.mBuffers[0].mDataByteSize = static_cast<UInt32>(totalOutBytes);
        dstAbl.mBuffers[0].mData = dstPtr;

        dsp_->ProcessAudioBufferList(&dstAbl,
                                     frameCount,
                                     interleavedAsbd_,
                                     allowProcess,
                                     CurrentDspParamsFromConfig());

        PropagateAudioAttachments(sb, outSb);
        Trace(AudioEvent::SampleBufferProcessed);
        return outSb;
    }

    CMSampleBufferRef ProcessCompressedLocked(CMSampleBufferRef sb,
                                              CMFormatDescriptionRef fmtDesc,
                                              const AudioStreamBasicDescription &inAsbd,
                                              bool useBridge) {
        // Only decode stereo (or implicit-channel) streams; pass through multichannel/mono untouched.
        if (inAsbd.mChannelsPerFrame != 0 && inAsbd.mChannelsPerFrame != 2) {
            return nullptr;
        }

        const bool pipeAllowed = SpatialConfig::IsPipelineAllowed(static_cast<int>(AudioPipelineKind::SampleBufferRenderer));
        const bool allowProcess = RouteMonitor::IsRouteEligible() && pipeAllowed;
        const bool wantDecode = useBridge || (dsp_ && dsp_->NeedsProcessing(allowProcess));
        if (!wantDecode) {
            if (converter_) AudioConverterReset(converter_);
            return nullptr;
        }

        if (!EnsureConverterLocked(fmtDesc, inAsbd)) {
            return nullptr;
        }

        if (CMGetAttachment(sb, kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding, nullptr) == kCFBooleanTrue) {
            AudioConverterReset(converter_);
            if (dsp_) dsp_->Reset();
        }

        CMBlockBufferRef dataBuf = CMSampleBufferGetDataBuffer(sb);
        if (!dataBuf) return nullptr;

        size_t totalLen = CMBlockBufferGetDataLength(dataBuf);
        if (totalLen == 0) return nullptr;

        compressedBuf_.resize(totalLen);
        if (CMBlockBufferCopyDataBytes(dataBuf, 0, totalLen, compressedBuf_.data()) != noErr) {
            return nullptr;
        }

        CMItemCount numPackets = CMSampleBufferGetNumSamples(sb);
        if (numPackets <= 0) return nullptr;

        size_t descSizeNeeded = 0;
        OSStatus st = CMSampleBufferGetAudioStreamPacketDescriptions(sb, 0, nullptr, &descSizeNeeded);
        packetDescs_.clear();
        if (st == noErr && descSizeNeeded > 0) {
            packetDescs_.resize(descSizeNeeded / sizeof(AudioStreamPacketDescription));
            if (CMSampleBufferGetAudioStreamPacketDescriptions(sb, descSizeNeeded, packetDescs_.data(), nullptr) != noErr) {
                packetDescs_.clear();
            }
        }

        if (packetDescs_.empty() && inAsbd.mBytesPerPacket == 0) {
            if (numPackets == 1) {
                AudioStreamPacketDescription d{};
                d.mStartOffset = 0;
                d.mVariableFramesInPacket = 0;
                d.mDataByteSize = static_cast<UInt32>(totalLen);
                packetDescs_.push_back(d);
            } else {
                CMItemCount sizeCount = 0;
                if (CMSampleBufferGetSampleSizeArray(sb, 0, nullptr, &sizeCount) == noErr && sizeCount > 0) {
                    std::vector<size_t> sampleSizes(static_cast<size_t>(sizeCount));
                    if (CMSampleBufferGetSampleSizeArray(sb, sizeCount, sampleSizes.data(), nullptr) == noErr) {
                        SInt64 offset = 0;
                        packetDescs_.reserve(sampleSizes.size());
                        for (size_t i = 0; i < sampleSizes.size(); ++i) {
                            if (sampleSizes[i] == 0 || static_cast<size_t>(offset) + sampleSizes[i] > totalLen) {
                                packetDescs_.clear();
                                break;
                            }
                            AudioStreamPacketDescription d{};
                            d.mStartOffset = offset;
                            d.mVariableFramesInPacket = 0;
                            d.mDataByteSize = static_cast<UInt32>(sampleSizes[i]);
                            packetDescs_.push_back(d);
                            offset += static_cast<SInt64>(sampleSizes[i]);
                        }
                    }
                }
                if (packetDescs_.empty()) {
                    SInt64 offset = 0;
                    packetDescs_.reserve(static_cast<size_t>(numPackets));
                    for (CMItemCount i = 0; i < numPackets; ++i) {
                        size_t sz = CMSampleBufferGetSampleSize(sb, i);
                        if (sz == 0 || static_cast<size_t>(offset) + sz > totalLen) {
                            packetDescs_.clear();
                            break;
                        }
                        AudioStreamPacketDescription d{};
                        d.mStartOffset = offset;
                        d.mVariableFramesInPacket = 0;
                        d.mDataByteSize = static_cast<UInt32>(sz);
                        packetDescs_.push_back(d);
                        offset += static_cast<SInt64>(sz);
                    }
                }
            }
        }

        CompressedDecodeFeed feed{};
        feed.data = compressedBuf_.data();
        feed.dataSize = compressedBuf_.size();
        feed.packetDescs = packetDescs_.empty() ? nullptr : packetDescs_.data();
        feed.bytesPerPacket = inAsbd.mBytesPerPacket;
        if (!packetDescs_.empty()) {
            feed.packetCount = static_cast<UInt32>(packetDescs_.size());
        } else if (inAsbd.mBytesPerPacket > 0) {
            feed.packetCount = static_cast<UInt32>(compressedBuf_.size() / inAsbd.mBytesPerPacket);
        } else {
            feed.packetCount = 1;
        }
        feed.nextPacket = 0;

        interleavedPcm_.clear();

        constexpr UInt32 kDecodeChunkFrames = 2048;
        float chunkInterleaved[kDecodeChunkFrames * 2];
        OSStatus lastConvSt = noErr;

        while (true) {
            UInt32 outFrames = kDecodeChunkFrames;
            AudioBufferList outAbl{};
            outAbl.mNumberBuffers = 1;
            outAbl.mBuffers[0].mNumberChannels = 2;
            outAbl.mBuffers[0].mDataByteSize = kDecodeChunkFrames * 2 * sizeof(float);
            outAbl.mBuffers[0].mData = chunkInterleaved;

            lastConvSt = AudioConverterFillComplexBuffer(
                converter_,
                DecodeInputDataProc,
                &feed,
                &outFrames,
                &outAbl,
                nullptr
            );

            if (outFrames > 0) {
                interleavedPcm_.insert(interleavedPcm_.end(), chunkInterleaved, chunkInterleaved + (outFrames * 2));
            }
            if (lastConvSt == kNoMoreInputPacketsStatus || lastConvSt != noErr || outFrames == 0) {
                break;
            }
        }

        if (interleavedPcm_.empty()) {
            if (lastConvSt != noErr && lastConvSt != kNoMoreInputPacketsStatus) {
                Trace(AudioEvent::SampleBufferConverterFail);
            }
            return nullptr;
        }

        const uint32_t totalDecoded = static_cast<uint32_t>(interleavedPcm_.size() / 2);
        const double outSr = converterOutAsbd_.mSampleRate;
        const size_t totalOutBytes = static_cast<size_t>(totalDecoded) * 2 * sizeof(float);
        const CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);

        CMBlockBufferRef outBlock = nullptr;
        st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,
                                                nullptr,
                                                totalOutBytes,
                                                kCFAllocatorDefault,
                                                nullptr,
                                                0,
                                                totalOutBytes,
                                                kCMBlockBufferAssureMemoryNowFlag,
                                                &outBlock);
        if (st != noErr || !outBlock) return nullptr;

        char *dstPtr = nullptr;
        size_t dstLen = 0;
        st = CMBlockBufferGetDataPointer(outBlock, 0, nullptr, &dstLen, &dstPtr);
        if (st != noErr || !dstPtr || dstLen < totalOutBytes) {
            CFRelease(outBlock);
            return nullptr;
        }

        if (useBridge) {
            const double ptsSec = CMTimeGetSeconds(pts);
            if (std::isfinite(ptsSec)) {
                const uint32_t trimStart = ExtractTrimFrames(sb, kCMSampleBufferAttachmentKey_TrimDurationAtStart, outSr);
                const uint32_t trimEnd = ExtractTrimFrames(sb, kCMSampleBufferAttachmentKey_TrimDurationAtEnd, outSr);
                PipelineCoordinator::ClearLease(AudioPipelineKind::SampleBufferRenderer);
                if (static_cast<uint64_t>(trimStart) + trimEnd < totalDecoded) {
                    const uint32_t activeFrames = totalDecoded - trimStart - trimEnd;
                    const float *pcmStart = interleavedPcm_.data() + static_cast<size_t>(trimStart) * 2;
                    pcmL_.resize(activeFrames);
                    pcmR_.resize(activeFrames);
                    for (uint32_t i = 0; i < activeFrames; ++i) {
                        pcmL_[i] = pcmStart[2 * i];
                        pcmR_[i] = pcmStart[2 * i + 1];
                    }
                    AudioUnitBridge::Shared().PushAudio(ptsSec,
                                                        outSr,
                                                        pcmL_.data(),
                                                        pcmR_.data(),
                                                        activeFrames);
                    Trace(AudioEvent::SampleBufferBridgePush);
                }
                std::memset(dstPtr, 0, totalOutBytes);
                CMSampleBufferRef outSb = nullptr;
                st = CreateInterleavedPcmSampleBuffer(outBlock, converterFmtDesc_,
                                                      static_cast<CMItemCount>(totalDecoded), pts, &outSb);
                CFRelease(outBlock);
                if (st != noErr || !outSb) {
                    return nullptr;
                }
                PropagateAudioAttachments(sb, outSb);
                return outSb;
            }
        }

        std::memcpy(dstPtr, interleavedPcm_.data(), totalOutBytes);

        CMSampleBufferRef outSb = nullptr;
        st = CreateInterleavedPcmSampleBuffer(outBlock, converterFmtDesc_,
                                              static_cast<CMItemCount>(totalDecoded), pts, &outSb);
        CFRelease(outBlock);
        if (st != noErr || !outSb) {
            return nullptr;
        }

        // Claim the pipeline only after Core Media has accepted our replacement.
        ScopedDspGuard guard;
        if (!guard.entered || !PipelineCoordinator::TryAcquire(AudioPipelineKind::SampleBufferRenderer)) {
            CFRelease(outSb);
            return nullptr;
        }

        AudioBufferList dstAbl{};
        dstAbl.mNumberBuffers = 1;
        dstAbl.mBuffers[0].mNumberChannels = 2;
        dstAbl.mBuffers[0].mDataByteSize = static_cast<UInt32>(totalOutBytes);
        dstAbl.mBuffers[0].mData = dstPtr;

        dsp_->ProcessAudioBufferList(&dstAbl,
                                     totalDecoded,
                                     converterOutAsbd_,
                                     allowProcess,
                                     CurrentDspParamsFromConfig());

        PropagateAudioAttachments(sb, outSb);
        Trace(AudioEvent::SampleBufferProcessed);
        return outSb;
    }

    std::mutex mutex_;
    std::unique_ptr<SpatialStreamProcessor> dsp_;
    AudioStreamBasicDescription interleavedAsbd_{};
    CMAudioFormatDescriptionRef interleavedFmtDesc_ = nullptr;
    AudioConverterRef converter_ = nullptr;
    AudioStreamBasicDescription converterInAsbd_{};
    AudioStreamBasicDescription converterOutAsbd_{};
    CMAudioFormatDescriptionRef converterFmtDesc_ = nullptr;
    std::vector<uint8_t> converterCookie_;
    std::vector<uint8_t> scratchCookie_;
    std::vector<uint8_t> compressedBuf_;
    std::vector<AudioStreamPacketDescription> packetDescs_;
    std::vector<float> interleavedPcm_;
    std::vector<float> pcmL_;
    std::vector<float> pcmR_;
};

void ExtendLeaseForEnqueuedBuffer(AVSampleBufferAudioRenderer *renderer, CMSampleBufferRef sampleBuffer) {
    if (!renderer || !sampleBuffer) return;
    CMTimebaseRef tb = renderer.timebase;
    if (!tb) return;
    const double rate = CMTimebaseGetRate(tb);
    if (!(rate > 0.05)) return;

    const CMTime nowTime = CMTimebaseGetTime(tb);
    const CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    const CMTime dur = CMSampleBufferGetDuration(sampleBuffer);
    const double nowSec = CMTimeGetSeconds(nowTime);
    const double ptsSec = CMTimeGetSeconds(pts);
    const double durSec = (CMTIME_IS_VALID(dur) && CMTIME_IS_NUMERIC(dur))
        ? std::max(0.0, CMTimeGetSeconds(dur))
        : 0.0;
    if (!std::isfinite(nowSec) || !std::isfinite(ptsSec)) return;

    const double endAheadSec = (ptsSec + durSec) - nowSec;
    const double adjustedSec = endAheadSec / rate;
    if (adjustedSec > 1.5) {
        const uint64_t leaseNs = static_cast<uint64_t>(
            std::min(12.0, adjustedSec + 0.5) * 1000000000.0);
        PipelineCoordinator::ExtendLease(AudioPipelineKind::SampleBufferRenderer, leaseNs);
    }
}

} // namespace
} // namespace spatial

@interface SpatialSBRHolder : NSObject {
@public
    std::unique_ptr<spatial::SampleBufferRendererCtx> ctx;
    id autoFlushObserver;
}
@end

@implementation SpatialSBRHolder
- (instancetype)initWithRenderer:(AVSampleBufferAudioRenderer *)renderer {
    self = [super init];
    if (self) {
        ctx = std::make_unique<spatial::SampleBufferRendererCtx>();
        if (renderer) {
            autoFlushObserver = [[NSNotificationCenter defaultCenter]
                addObserverForName:AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification
                            object:renderer
                             queue:nil
                        usingBlock:^(__unused NSNotification * _Nonnull note) {
                spatial::PipelineCoordinator::ClearLease(spatial::AudioPipelineKind::SampleBufferRenderer);
                spatial::AudioUnitBridge::Shared().FlushAll();
            }];
        }
    }
    return self;
}
- (void)dealloc {
    if (autoFlushObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:autoFlushObserver];
        autoFlushObserver = nil;
    }
}
@end

namespace spatial {
namespace {

SampleBufferRendererCtx *GetRendererCtx(AVSampleBufferAudioRenderer *renderer) {
    if (!renderer) return nullptr;
    @synchronized(renderer) {
        SpatialSBRHolder *holder = objc_getAssociatedObject(renderer, kSpatialSbrCtxKey);
        if (!holder) {
            holder = [[SpatialSBRHolder alloc] initWithRenderer:renderer];
            objc_setAssociatedObject(renderer, kSpatialSbrCtxKey, holder, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return holder->ctx.get();
    }
}

} // namespace
} // namespace spatial

@interface AVSampleBufferAudioRenderer (SpatialAudioHook)
- (void)spatial_enqueueSampleBuffer:(CMSampleBufferRef)sampleBuffer;
- (void)spatial_flush;
- (void)spatial_flushFromSourceTime:(CMTime)time completionHandler:(void (^)(BOOL flushSucceeded))completionHandler;
- (void)spatial_setVolume:(float)volume;
- (void)spatial_setMuted:(BOOL)muted;
- (id)spatial_sampleBufferReceiver;
@end

@implementation AVSampleBufferAudioRenderer (SpatialAudioHook)

- (void)spatial_enqueueSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    spatial::Trace(spatial::AudioEvent::SampleBufferEnqueue);
    if (self.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [self spatial_enqueueSampleBuffer:sampleBuffer];
        return;
    }
    spatial::SampleBufferRendererCtx *ctx = spatial::GetRendererCtx(self);
    const bool useBridge = spatial::ShouldBridgeSampleBuffer(self);
    CMSampleBufferRef processed = ctx ? ctx->ProcessSampleBuffer(sampleBuffer, useBridge) : nullptr;
    if (processed) {
        [self spatial_enqueueSampleBuffer:processed];
        if (!useBridge) {
            spatial::ExtendLeaseForEnqueuedBuffer(self, processed);
        }
        CFRelease(processed);
    } else {
        [self spatial_enqueueSampleBuffer:sampleBuffer];
    }
}

- (void)spatial_flush {
    spatial::SampleBufferRendererCtx *ctx = spatial::GetRendererCtx(self);
    if (ctx) {
        ctx->Reset();
    }
    spatial::PipelineCoordinator::ClearLease(spatial::AudioPipelineKind::SampleBufferRenderer);
    spatial::AudioUnitBridge::Shared().FlushAll();
    [self spatial_flush];
}

- (void)spatial_flushFromSourceTime:(CMTime)time completionHandler:(void (^)(BOOL flushSucceeded))completionHandler {
    spatial::SampleBufferRendererCtx *ctx = spatial::GetRendererCtx(self);
    if (ctx) {
        ctx->Reset();
    }
    spatial::PipelineCoordinator::ClearLease(spatial::AudioPipelineKind::SampleBufferRenderer);
    if (CMTIME_IS_NUMERIC(time)) {
        spatial::AudioUnitBridge::Shared().FlushFromTime(CMTimeGetSeconds(time));
    } else {
        spatial::AudioUnitBridge::Shared().FlushAll();
    }
    [self spatial_flushFromSourceTime:time completionHandler:completionHandler];
}

- (void)spatial_setVolume:(float)volume {
    spatial::AudioUnitBridge::Shared().SetVolume(volume);
    [self spatial_setVolume:volume];
}

- (void)spatial_setMuted:(BOOL)muted {
    spatial::AudioUnitBridge::Shared().SetMuted(muted ? true : false);
    [self spatial_setMuted:muted];
}

- (id)spatial_sampleBufferReceiver {
    id receiver = [self spatial_sampleBufferReceiver];
    if (receiver) {
        SpatialParentRendererHolder *holder = objc_getAssociatedObject(receiver, spatial::kSpatialParentRendererKey);
        if (!holder) {
            holder = [[SpatialParentRendererHolder alloc] init];
            objc_setAssociatedObject(receiver, spatial::kSpatialParentRendererKey, holder, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        holder.renderer = self;
    }
    return receiver;
}

@end

@interface AVSampleBufferRenderSynchronizer (SpatialAudioHook)
- (void)spatial_addRenderer:(id<AVQueuedSampleBufferRendering>)renderer;
- (void)spatial_removeRenderer:(id<AVQueuedSampleBufferRendering>)renderer
                        atTime:(CMTime)time
             completionHandler:(void (^)(BOOL didRemoveRenderer))completionHandler;
- (void)spatial_addReceiver:(id)receiver;
- (void)spatial_removeReceiver:(id)receiver
                        atTime:(CMTime)time
             completionHandler:(void (^)(BOOL didRemoveReceiver))completionHandler;
- (id)spatial_sampleBufferReceiverAdding:(id)renderer;
@end

@implementation AVSampleBufferRenderSynchronizer (SpatialAudioHook)

- (void)spatial_addRenderer:(id<AVQueuedSampleBufferRendering>)renderer {
    [self spatial_addRenderer:renderer];
    if ([renderer isKindOfClass:[AVSampleBufferAudioRenderer class]]) {
        spatial::BindSynchronizerToRenderer((AVSampleBufferAudioRenderer *)renderer, self);
    }
}

- (void)spatial_removeRenderer:(id<AVQueuedSampleBufferRendering>)renderer
                        atTime:(CMTime)time
             completionHandler:(void (^)(BOOL didRemoveRenderer))completionHandler {
    if ([renderer isKindOfClass:[AVSampleBufferAudioRenderer class]]) {
        spatial::UnbindSynchronizerFromRenderer((AVSampleBufferAudioRenderer *)renderer, self, time);
    }
    [self spatial_removeRenderer:renderer atTime:time completionHandler:completionHandler];
}

- (void)spatial_addReceiver:(id)receiver {
    [self spatial_addReceiver:receiver];
    if (receiver) {
        SpatialParentRendererHolder *holder = objc_getAssociatedObject(receiver, spatial::kSpatialParentRendererKey);
        if (holder && holder.renderer) {
            spatial::BindSynchronizerToRenderer(holder.renderer, self);
        }
    }
}

- (void)spatial_removeReceiver:(id)receiver
                        atTime:(CMTime)time
             completionHandler:(void (^)(BOOL didRemoveReceiver))completionHandler {
    if (receiver) {
        SpatialParentRendererHolder *holder = objc_getAssociatedObject(receiver, spatial::kSpatialParentRendererKey);
        if (holder && holder.renderer) {
            spatial::UnbindSynchronizerFromRenderer(holder.renderer, self, time);
        }
    }
    [self spatial_removeReceiver:receiver atTime:time completionHandler:completionHandler];
}

- (id)spatial_sampleBufferReceiverAdding:(id)renderer {
    id receiver = [self spatial_sampleBufferReceiverAdding:renderer];
    if ([renderer isKindOfClass:[AVSampleBufferAudioRenderer class]]) {
        AVSampleBufferAudioRenderer *audioRenderer = (AVSampleBufferAudioRenderer *)renderer;
        spatial::BindSynchronizerToRenderer(audioRenderer, self);
        if (receiver) {
            SpatialParentRendererHolder *holder = objc_getAssociatedObject(receiver, spatial::kSpatialParentRendererKey);
            if (!holder) {
                holder = [[SpatialParentRendererHolder alloc] init];
                objc_setAssociatedObject(receiver, spatial::kSpatialParentRendererKey, holder, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            holder.renderer = audioRenderer;
        }
    }
    return receiver;
}

@end

namespace spatial {

void InstallSampleBufferRendererHook() {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        auto swizzle = [](Class cls, SEL origSel, SEL newSel) {
            Method m1 = class_getInstanceMethod(cls, origSel);
            Method m2 = class_getInstanceMethod(cls, newSel);
            if (m1 && m2) {
                method_exchangeImplementations(m1, m2);
            }
        };
        swizzle([AVSampleBufferAudioRenderer class], @selector(enqueueSampleBuffer:), @selector(spatial_enqueueSampleBuffer:));
        swizzle([AVSampleBufferAudioRenderer class], @selector(flush), @selector(spatial_flush));
        swizzle([AVSampleBufferAudioRenderer class], @selector(flushFromSourceTime:completionHandler:), @selector(spatial_flushFromSourceTime:completionHandler:));
        swizzle([AVSampleBufferAudioRenderer class], @selector(setVolume:), @selector(spatial_setVolume:));
        swizzle([AVSampleBufferAudioRenderer class], @selector(setMuted:), @selector(spatial_setMuted:));
        if ([AVSampleBufferAudioRenderer instancesRespondToSelector:@selector(sampleBufferReceiver)]) {
            swizzle([AVSampleBufferAudioRenderer class], @selector(sampleBufferReceiver), @selector(spatial_sampleBufferReceiver));
        }

        swizzle([AVSampleBufferRenderSynchronizer class], @selector(addRenderer:), @selector(spatial_addRenderer:));
        swizzle([AVSampleBufferRenderSynchronizer class], @selector(removeRenderer:atTime:completionHandler:), @selector(spatial_removeRenderer:atTime:completionHandler:));
        if ([AVSampleBufferRenderSynchronizer instancesRespondToSelector:@selector(addReceiver:)]) {
            swizzle([AVSampleBufferRenderSynchronizer class], @selector(addReceiver:), @selector(spatial_addReceiver:));
        }
        if ([AVSampleBufferRenderSynchronizer instancesRespondToSelector:@selector(removeReceiver:atTime:completionHandler:)]) {
            swizzle([AVSampleBufferRenderSynchronizer class], @selector(removeReceiver:atTime:completionHandler:), @selector(spatial_removeReceiver:atTime:completionHandler:));
        }
        if ([AVSampleBufferRenderSynchronizer instancesRespondToSelector:@selector(sampleBufferReceiverAdding:)]) {
            swizzle([AVSampleBufferRenderSynchronizer class], @selector(sampleBufferReceiverAdding:), @selector(spatial_sampleBufferReceiverAdding:));
        }
    });
}

} // namespace spatial
