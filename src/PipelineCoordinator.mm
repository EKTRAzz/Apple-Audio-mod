#include "PipelineCoordinator.h"
#include "SpatialConfig.h"

#include <atomic>
#include <chrono>

namespace spatial {

namespace {
constexpr int kMaxPipelineKind = static_cast<int>(AudioPipelineKind::AudioUnitBridge);
std::atomic<int> gActivePipeline{static_cast<int>(AudioPipelineKind::None)};
std::atomic<uint64_t> gLastAudioTimeNs{0};
std::atomic<int> gStreamCounts[kMaxPipelineKind + 1] = { {0}, {0}, {0}, {0}, {0}, {0} };

// Release exclusive lock if the winning pipeline has not processed audio for 1.5 seconds.
constexpr uint64_t kIdleReleaseTimeoutNs = 1500000000ULL;

thread_local int tDspDepth = 0;

inline uint64_t MonotonicNowNs() {
    return static_cast<uint64_t>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count());
}
} // namespace

ScopedDspGuard::ScopedDspGuard() {
    if (tDspDepth == 0) {
        tDspDepth = 1;
        entered = true;
    }
}

ScopedDspGuard::~ScopedDspGuard() {
    if (entered) {
        tDspDepth = 0;
    }
}

bool PipelineCoordinator::TryAcquire(AudioPipelineKind kind) {
    const int desired = static_cast<int>(kind);
    if (desired < 1 || desired > kMaxPipelineKind) return false;

    if (!SpatialConfig::IsPipelineAllowed(desired)) {
        int expected = desired;
        gActivePipeline.compare_exchange_strong(
            expected,
            static_cast<int>(AudioPipelineKind::None),
            std::memory_order_acq_rel);
        return false;
    }

    const uint64_t now = MonotonicNowNs();
    int current = gActivePipeline.load(std::memory_order_acquire);

    // Fast path: already the winning primary pipeline.
    if (current == desired) {
        gLastAudioTimeNs.store(now, std::memory_order_relaxed);
        return true;
    }

    // No active winner yet: claim ownership.
    if (current == static_cast<int>(AudioPipelineKind::None)) {
        if (gActivePipeline.compare_exchange_strong(current, desired, std::memory_order_acq_rel)) {
            gLastAudioTimeNs.store(now, std::memory_order_relaxed);
            return true;
        }
        return false;
    }

    // Another pipeline owns the lock. Take over immediately if the previous owner
    // is no longer allowed by user hook selection, or if it has gone idle.
    const bool previousDisallowed = !SpatialConfig::IsPipelineAllowed(current);
    const uint64_t last = gLastAudioTimeNs.load(std::memory_order_relaxed);
    if (previousDisallowed || (now > last && (now - last) > kIdleReleaseTimeoutNs)) {
        if (gActivePipeline.compare_exchange_strong(current, desired, std::memory_order_acq_rel)) {
            gLastAudioTimeNs.store(now, std::memory_order_relaxed);
            return true;
        }
    }

    return false;
}

void PipelineCoordinator::RegisterStream(AudioPipelineKind kind) {
    const int idx = static_cast<int>(kind);
    if (idx >= 1 && idx <= kMaxPipelineKind) {
        gStreamCounts[idx].fetch_add(1, std::memory_order_relaxed);
    }
}

void PipelineCoordinator::UnregisterStream(AudioPipelineKind kind) {
    const int idx = static_cast<int>(kind);
    if (idx < 1 || idx > kMaxPipelineKind) return;

    const int prev = gStreamCounts[idx].fetch_sub(1, std::memory_order_acq_rel);
    if (prev <= 1) {
        if (prev < 1) {
            gStreamCounts[idx].store(0, std::memory_order_relaxed);
        }
        // Immediately release exclusive ownership so another pipeline can take over without waiting.
        int expected = idx;
        gActivePipeline.compare_exchange_strong(
            expected,
            static_cast<int>(AudioPipelineKind::None),
            std::memory_order_acq_rel
        );
    }
}

AudioPipelineKind PipelineCoordinator::ActivePipeline() {
    return static_cast<AudioPipelineKind>(gActivePipeline.load(std::memory_order_acquire));
}

void PipelineCoordinator::GetStatus(AudioPipelineKind *outKind, bool *outStreaming) {
    const AudioPipelineKind kind = ActivePipeline();
    const uint64_t last = gLastAudioTimeNs.load(std::memory_order_relaxed);
    const uint64_t now = MonotonicNowNs();
    const bool streaming = (kind != AudioPipelineKind::None) &&
                           (last > 0) &&
                           (now >= last) &&
                           ((now - last) < kIdleReleaseTimeoutNs);
    if (outKind) *outKind = kind;
    if (outStreaming) *outStreaming = streaming;
}

} // namespace spatial
