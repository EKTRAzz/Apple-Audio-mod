#include "EqualizerEngine.h"

#import <Foundation/Foundation.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <mutex>

namespace spatial {

const char * const kEQBandLabels[kEQBandCount] = {
    "31", "62", "125", "250", "500",
    "1K", "2K", "4K", "8K", "16K"
};

namespace {

const EQPreset kPresets[] = {
    {
        "Flat",
        0.0f,
        { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f }
    },
    {
        "Bass Boost",
        -3.5f,
        { 5.5f, 4.5f, 3.0f, 1.0f, 0.0f, 0.0f, 0.0f, 0.5f, 1.0f, 1.0f }
    },
    {
        "Vocal",
        -2.5f,
        { -2.0f, -1.5f, -0.5f, 1.0f, 2.5f, 3.5f, 3.5f, 2.5f, 1.0f, 0.0f }
    },
    {
        "V-Shape",
        -3.5f,
        { 4.5f, 3.5f, 1.5f, -1.0f, -2.0f, -1.5f, 1.0f, 3.0f, 4.0f, 3.5f }
    },
    {
        "Treble Boost",
        -3.0f,
        { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 1.0f, 2.0f, 3.5f, 4.5f, 4.0f }
    },
    {
        "Pro 2 Warm",
        -2.0f,
        { 2.5f, 2.0f, 1.0f, 0.0f, -0.5f, 0.0f, 1.0f, -1.0f, 1.5f, 1.0f }
    },
    {
        "Late Night",
        -2.5f,
        { 3.0f, 2.5f, 1.0f, 0.0f, 1.0f, 1.5f, 1.0f, 0.5f, 1.5f, 1.0f }
    }
};

constexpr int kPresetCount = static_cast<int>(sizeof(kPresets) / sizeof(kPresets[0]));

NSString * const kKeySpatialEnabled    = @"SpatialAudioMod_SpatialEnabled";
NSString * const kKeyEQEnabled         = @"SpatialAudioMod_EQEnabled";
NSString * const kKeyAutoPreamp        = @"SpatialAudioMod_AutoPreamp";
NSString * const kKeyPreampDb          = @"SpatialAudioMod_PreampDb";
NSString * const kKeyBandGains         = @"SpatialAudioMod_BandGains";
NSString * const kKeyPresetIndex       = @"SpatialAudioMod_PresetIndex";
NSString * const kKeyFloatingBtnHidden = @"SpatialAudioMod_FloatingBtnHidden";
NSString * const kKeyFloatingBtnPosX   = @"SpatialAudioMod_FloatingBtnPosX";
NSString * const kKeyFloatingBtnPosY   = @"SpatialAudioMod_FloatingBtnPosY";

std::mutex gWriteMutex;
std::atomic<uint64_t> gSeq{2}; // Even = stable snapshot; odd = write in progress.
std::atomic<bool> gSpatialEnabled{true};
std::atomic<bool> gEQEnabled{true};
std::atomic<bool> gAutoPreampEnabled{true};
std::atomic<float> gPreampDb{0.0f};
std::atomic<float> gBandGainsDb[kEQBandCount]{};
std::atomic<int> gPresetIndex{0};
std::atomic<bool> gFloatingButtonHidden{false};
std::atomic<bool> gHasSavedButtonPos{false};
std::atomic<float> gButtonPosX{0.0f};
std::atomic<float> gButtonPosY{0.0f};

inline float ClampGainDb(float db) {
    if (!std::isfinite(db)) return 0.0f;
    return std::max(kEQMinGainDb, std::min(kEQMaxGainDb, db));
}

float ComputeAutoPreampLocked() {
    float maxBoost = 0.0f;
    for (int i = 0; i < kEQBandCount; ++i) {
        maxBoost = std::max(maxBoost, gBandGainsDb[i].load(std::memory_order_relaxed));
    }
    return ClampGainDb(-maxBoost);
}

float EffectivePreampLocked() {
    if (gAutoPreampEnabled.load(std::memory_order_relaxed)) {
        return ComputeAutoPreampLocked();
    }
    return gPreampDb.load(std::memory_order_relaxed);
}

void BeginSeqWriteLocked() {
    uint64_t seq = gSeq.load(std::memory_order_relaxed);
    gSeq.store(seq + 1ULL, std::memory_order_release);
}

void EndSeqWriteLocked() {
    uint64_t seq = gSeq.load(std::memory_order_relaxed);
    gSeq.store(seq + 1ULL, std::memory_order_release);
}

void SaveSettingsLocked() {
    @autoreleasepool {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setBool:gSpatialEnabled.load(std::memory_order_relaxed) forKey:kKeySpatialEnabled];
        [defaults setBool:gEQEnabled.load(std::memory_order_relaxed) forKey:kKeyEQEnabled];
        [defaults setBool:gAutoPreampEnabled.load(std::memory_order_relaxed) forKey:kKeyAutoPreamp];
        [defaults setFloat:gPreampDb.load(std::memory_order_relaxed) forKey:kKeyPreampDb];
        [defaults setInteger:gPresetIndex.load(std::memory_order_relaxed) forKey:kKeyPresetIndex];
        [defaults setBool:gFloatingButtonHidden.load(std::memory_order_relaxed) forKey:kKeyFloatingBtnHidden];

        NSMutableArray<NSNumber *> *arr = [NSMutableArray arrayWithCapacity:kEQBandCount];
        for (int i = 0; i < kEQBandCount; ++i) {
            [arr addObject:@(gBandGainsDb[i].load(std::memory_order_relaxed))];
        }
        [defaults setObject:arr forKey:kKeyBandGains];
    }
}


} // namespace

int GetEQPresetCount() {
    return kPresetCount;
}

const EQPreset *GetEQPresets() {
    return kPresets;
}

void EQSettingsStore::Initialize() {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        std::lock_guard<std::mutex> lock(gWriteMutex);
        @autoreleasepool {
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            BeginSeqWriteLocked();

            if ([defaults objectForKey:kKeySpatialEnabled] != nil) {
                gSpatialEnabled.store([defaults boolForKey:kKeySpatialEnabled], std::memory_order_relaxed);
            }
            if ([defaults objectForKey:kKeyEQEnabled] != nil) {
                gEQEnabled.store([defaults boolForKey:kKeyEQEnabled], std::memory_order_relaxed);
            }
            if ([defaults objectForKey:kKeyAutoPreamp] != nil) {
                gAutoPreampEnabled.store([defaults boolForKey:kKeyAutoPreamp], std::memory_order_relaxed);
            }
            if ([defaults objectForKey:kKeyPreampDb] != nil) {
                gPreampDb.store(ClampGainDb([defaults floatForKey:kKeyPreampDb]), std::memory_order_relaxed);
            }
            if ([defaults objectForKey:kKeyPresetIndex] != nil) {
                int idx = static_cast<int>([defaults integerForKey:kKeyPresetIndex]);
                if (idx < -1 || idx >= kPresetCount) idx = -1;
                gPresetIndex.store(idx, std::memory_order_relaxed);
            }

            NSArray *savedBands = [defaults arrayForKey:kKeyBandGains];
            if (savedBands && savedBands.count == kEQBandCount) {
                for (int i = 0; i < kEQBandCount; ++i) {
                    id obj = savedBands[static_cast<NSUInteger>(i)];
                    float val = [obj respondsToSelector:@selector(floatValue)] ? [obj floatValue] : 0.0f;
                    gBandGainsDb[i].store(ClampGainDb(val), std::memory_order_relaxed);
                }
            }

            if ([defaults objectForKey:kKeyFloatingBtnHidden] != nil) {
                gFloatingButtonHidden.store([defaults boolForKey:kKeyFloatingBtnHidden], std::memory_order_relaxed);
            }
            if ([defaults objectForKey:kKeyFloatingBtnPosX] != nil &&
                [defaults objectForKey:kKeyFloatingBtnPosY] != nil) {
                gButtonPosX.store([defaults floatForKey:kKeyFloatingBtnPosX], std::memory_order_relaxed);
                gButtonPosY.store([defaults floatForKey:kKeyFloatingBtnPosY], std::memory_order_relaxed);
                gHasSavedButtonPos.store(true, std::memory_order_relaxed);
            }

            EndSeqWriteLocked();
        }
    });
}

bool EQSettingsStore::IsSpatialEnabled() {
    return gSpatialEnabled.load(std::memory_order_acquire);
}

void EQSettingsStore::SetSpatialEnabled(bool enabled) {
    std::lock_guard<std::mutex> lock(gWriteMutex);
    gSpatialEnabled.store(enabled, std::memory_order_release);
    SaveSettingsLocked();
}

bool EQSettingsStore::IsEQEnabled() {
    return gEQEnabled.load(std::memory_order_acquire);
}

void EQSettingsStore::SetEQEnabled(bool enabled) {
    std::lock_guard<std::mutex> lock(gWriteMutex);
    BeginSeqWriteLocked();
    gEQEnabled.store(enabled, std::memory_order_relaxed);
    EndSeqWriteLocked();
    SaveSettingsLocked();
}

bool EQSettingsStore::IsAutoPreampEnabled() {
    return gAutoPreampEnabled.load(std::memory_order_acquire);
}

void EQSettingsStore::SetAutoPreampEnabled(bool enabled) {
    std::lock_guard<std::mutex> lock(gWriteMutex);
    BeginSeqWriteLocked();
    gAutoPreampEnabled.store(enabled, std::memory_order_relaxed);
    EndSeqWriteLocked();
    SaveSettingsLocked();
}

float EQSettingsStore::PreampDb() {
    return gPreampDb.load(std::memory_order_relaxed);
}

float EQSettingsStore::EffectivePreampDb() {
    std::lock_guard<std::mutex> lock(gWriteMutex);
    return EffectivePreampLocked();
}

void EQSettingsStore::SetPreampDb(float db) {
    std::lock_guard<std::mutex> lock(gWriteMutex);
    BeginSeqWriteLocked();
    gAutoPreampEnabled.store(false, std::memory_order_relaxed);
    gPreampDb.store(ClampGainDb(db), std::memory_order_relaxed);
    gPresetIndex.store(-1, std::memory_order_relaxed);
    EndSeqWriteLocked();
    SaveSettingsLocked();
}

float EQSettingsStore::BandGainDb(int bandIndex) {
    if (bandIndex < 0 || bandIndex >= kEQBandCount) return 0.0f;
    return gBandGainsDb[bandIndex].load(std::memory_order_relaxed);
}

void EQSettingsStore::SetBandGainDb(int bandIndex, float db) {
    if (bandIndex < 0 || bandIndex >= kEQBandCount) return;
    std::lock_guard<std::mutex> lock(gWriteMutex);
    BeginSeqWriteLocked();
    gBandGainsDb[bandIndex].store(ClampGainDb(db), std::memory_order_relaxed);
    gPresetIndex.store(-1, std::memory_order_relaxed);
    EndSeqWriteLocked();
    SaveSettingsLocked();
}

int EQSettingsStore::CurrentPresetIndex() {
    return gPresetIndex.load(std::memory_order_relaxed);
}

void EQSettingsStore::ApplyPreset(int presetIndex) {
    if (presetIndex < 0 || presetIndex >= kPresetCount) return;
    const EQPreset &preset = kPresets[presetIndex];

    std::lock_guard<std::mutex> lock(gWriteMutex);
    BeginSeqWriteLocked();
    gPreampDb.store(ClampGainDb(preset.preampDb), std::memory_order_relaxed);
    for (int i = 0; i < kEQBandCount; ++i) {
        gBandGainsDb[i].store(ClampGainDb(preset.gainsDb[i]), std::memory_order_relaxed);
    }
    gPresetIndex.store(presetIndex, std::memory_order_relaxed);
    EndSeqWriteLocked();
    SaveSettingsLocked();
}

void EQSettingsStore::ResetFlat() {
    ApplyPreset(0);
}

bool EQSettingsStore::IsFloatingButtonHidden() {
    return gFloatingButtonHidden.load(std::memory_order_relaxed);
}

void EQSettingsStore::SetFloatingButtonHidden(bool hidden) {
    std::lock_guard<std::mutex> lock(gWriteMutex);
    gFloatingButtonHidden.store(hidden, std::memory_order_relaxed);
    SaveSettingsLocked();
}

void EQSettingsStore::GetFloatingButtonPosition(float &x, float &y, bool &hasSaved) {
    std::lock_guard<std::mutex> lock(gWriteMutex);
    hasSaved = gHasSavedButtonPos.load(std::memory_order_relaxed);
    x = gButtonPosX.load(std::memory_order_relaxed);
    y = gButtonPosY.load(std::memory_order_relaxed);
}

void EQSettingsStore::SetFloatingButtonPosition(float x, float y) {
    std::lock_guard<std::mutex> lock(gWriteMutex);
    gButtonPosX.store(x, std::memory_order_relaxed);
    gButtonPosY.store(y, std::memory_order_relaxed);
    gHasSavedButtonPos.store(true, std::memory_order_relaxed);
    @autoreleasepool {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setFloat:x forKey:kKeyFloatingBtnPosX];
        [defaults setFloat:y forKey:kKeyFloatingBtnPosY];
    }
}

bool EQSettingsStore::TryReadSnapshot(uint64_t &outRevision,
                                      bool &outEqEnabled,
                                      float &outPreampDb,
                                      float (&outGainsDb)[kEQBandCount]) {
    const uint64_t s1 = gSeq.load(std::memory_order_acquire);
    if ((s1 & 1ULL) != 0ULL) {
        return false;
    }

    const bool eqEnabled = gEQEnabled.load(std::memory_order_relaxed);
    const bool autoPreamp = gAutoPreampEnabled.load(std::memory_order_relaxed);
    const float manualPreamp = gPreampDb.load(std::memory_order_relaxed);
    float maxBoost = 0.0f;
    float gains[kEQBandCount];
    for (int i = 0; i < kEQBandCount; ++i) {
        gains[i] = gBandGainsDb[i].load(std::memory_order_relaxed);
        if (gains[i] > maxBoost) {
            maxBoost = gains[i];
        }
    }

    std::atomic_thread_fence(std::memory_order_acquire);
    const uint64_t s2 = gSeq.load(std::memory_order_relaxed);
    if (s1 != s2) {
        return false;
    }

    outRevision = s1;
    outEqEnabled = eqEnabled;
    outPreampDb = autoPreamp ? ClampGainDb(-maxBoost) : manualPreamp;
    for (int i = 0; i < kEQBandCount; ++i) {
        outGainsDb[i] = gains[i];
    }
    return true;
}

} // namespace spatial
