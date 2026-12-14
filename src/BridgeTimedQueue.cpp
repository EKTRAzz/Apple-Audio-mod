#include "BridgeTimedQueue.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <utility>

namespace spatial {

void BridgeTimedQueue::Push(double startPtsSec,
                            double sampleRate,
                            const float *left,
                            const float *right,
                            uint32_t frameCount) {
    if (!left || !right || frameCount == 0 || !std::isfinite(startPtsSec) || sampleRate <= 0.0) {
        return;
    }

    TimedPcmChunk chunk;
    chunk.startPtsSec = startPtsSec;
    chunk.sampleRate = sampleRate;
    chunk.readOffset = 0;
    chunk.left.assign(left, left + frameCount);
    chunk.right.assign(right, right + frameCount);

    std::lock_guard<std::mutex> lock(mutex_);
    while (totalFrames_ + frameCount > kMaxBufferedFrames && !chunks_.empty()) {
        const auto &front = chunks_.front();
        const size_t rem = (front.left.size() > front.readOffset) ? (front.left.size() - front.readOffset) : 0;
        totalFrames_ = (totalFrames_ >= rem) ? (totalFrames_ - rem) : 0;
        chunks_.pop_front();
        fracOffset_ = 0.0;
    }

    // If new chunk jumps backward in PTS (re-enqueue / seek without flush), trim overlapping tail.
    while (!chunks_.empty() && chunks_.back().startPtsSec >= startPtsSec - 0.001) {
        const auto &back = chunks_.back();
        const size_t rem = (back.left.size() > back.readOffset) ? (back.left.size() - back.readOffset) : 0;
        totalFrames_ = (totalFrames_ >= rem) ? (totalFrames_ - rem) : 0;
        chunks_.pop_back();
    }

    totalFrames_ += frameCount;
    chunks_.push_back(std::move(chunk));
    hasAudio_.store(true, std::memory_order_release);
}

void BridgeTimedQueue::FlushAll() {
    std::lock_guard<std::mutex> lock(mutex_);
    chunks_.clear();
    totalFrames_ = 0;
    fracOffset_ = 0.0;
    hasAudio_.store(false, std::memory_order_release);
}

void BridgeTimedQueue::FlushFromTime(double fromPtsSec) {
    if (!std::isfinite(fromPtsSec)) {
        FlushAll();
        return;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    while (!chunks_.empty()) {
        auto &back = chunks_.back();
        if (back.startPtsSec >= fromPtsSec) {
            const size_t rem = (back.left.size() > back.readOffset) ? (back.left.size() - back.readOffset) : 0;
            totalFrames_ = (totalFrames_ >= rem) ? (totalFrames_ - rem) : 0;
            chunks_.pop_back();
            continue;
        }
        const double endPts = back.startPtsSec + static_cast<double>(back.left.size()) / back.sampleRate;
        if (endPts > fromPtsSec) {
            const size_t keepFrames = static_cast<size_t>(std::max(0.0, (fromPtsSec - back.startPtsSec) * back.sampleRate));
            if (keepFrames <= back.readOffset) {
                const size_t rem = (back.left.size() > back.readOffset) ? (back.left.size() - back.readOffset) : 0;
                totalFrames_ = (totalFrames_ >= rem) ? (totalFrames_ - rem) : 0;
                chunks_.pop_back();
            } else if (keepFrames < back.left.size()) {
                const size_t trimmed = back.left.size() - keepFrames;
                back.left.resize(keepFrames);
                back.right.resize(keepFrames);
                totalFrames_ = (totalFrames_ >= trimmed) ? (totalFrames_ - trimmed) : 0;
            }
        }
        break;
    }
    if (chunks_.empty()) {
        fracOffset_ = 0.0;
        hasAudio_.store(false, std::memory_order_release);
    }
}

void BridgeTimedQueue::PullFrames(double syncTimeSec,
                                  double rate,
                                  float *outL,
                                  float *outR,
                                  uint32_t outFrames,
                                  double outSampleRate,
                                  bool *outHadAudio) {
    if (outHadAudio) *outHadAudio = false;
    if (!outL || !outR || outFrames == 0) return;

    std::memset(outL, 0, outFrames * sizeof(float));
    std::memset(outR, 0, outFrames * sizeof(float));

    if (std::fabs(rate) < 0.01 || !std::isfinite(syncTimeSec) || outSampleRate <= 0.0) {
        return;
    }

    std::unique_lock<std::mutex> lock(mutex_, std::try_to_lock);
    if (!lock.owns_lock()) {
        return;
    }

    // 1. Drop stale chunks that ended >80ms behind current timeline time.
    while (!chunks_.empty()) {
        const auto &front = chunks_.front();
        const double endPts = front.startPtsSec + static_cast<double>(front.left.size()) / front.sampleRate;
        if (endPts < syncTimeSec - 0.080) {
            const size_t rem = (front.left.size() > front.readOffset) ? (front.left.size() - front.readOffset) : 0;
            totalFrames_ = (totalFrames_ >= rem) ? (totalFrames_ - rem) : 0;
            chunks_.pop_front();
            fracOffset_ = 0.0;
        } else {
            break;
        }
    }

    if (chunks_.empty()) {
        hasAudio_.store(false, std::memory_order_release);
        return;
    }

    // 2. Check alignment of head frame vs syncTimeSec.
    {
        auto &front = chunks_.front();
        const double headPts = front.startPtsSec + (static_cast<double>(front.readOffset) + fracOffset_) / front.sampleRate;
        const double delta = headPts - syncTimeSec;

        // Head audio belongs >80ms in the future (e.g. native renderer draining earlier buffers): wait silently.
        if (delta > 0.080) {
            return;
        }

        // Head audio is >80ms behind timeline (seek or startup jump): catch up to syncTimeSec.
        if (delta < -0.080) {
            const double targetPts = syncTimeSec;
            while (!chunks_.empty()) {
                auto &f = chunks_.front();
                const double fEnd = f.startPtsSec + static_cast<double>(f.left.size()) / f.sampleRate;
                if (fEnd <= targetPts) {
                    const size_t rem = (f.left.size() > f.readOffset) ? (f.left.size() - f.readOffset) : 0;
                    totalFrames_ = (totalFrames_ >= rem) ? (totalFrames_ - rem) : 0;
                    chunks_.pop_front();
                    fracOffset_ = 0.0;
                } else {
                    const uint32_t newOff = static_cast<uint32_t>(std::max(0.0, (targetPts - f.startPtsSec) * f.sampleRate));
                    if (newOff > f.readOffset && newOff < f.left.size()) {
                        const size_t skipped = newOff - f.readOffset;
                        f.readOffset = newOff;
                        totalFrames_ = (totalFrames_ >= skipped) ? (totalFrames_ - skipped) : 0;
                    }
                    fracOffset_ = 0.0;
                    break;
                }
            }
        }
    }

    if (chunks_.empty()) {
        hasAudio_.store(false, std::memory_order_release);
        return;
    }

    // 3. Pull outFrames sequentially across chunks.
    uint32_t written = 0;
    while (written < outFrames && !chunks_.empty()) {
        auto &front = chunks_.front();
        const uint32_t avail = (front.left.size() > front.readOffset)
            ? static_cast<uint32_t>(front.left.size() - front.readOffset)
            : 0;
        if (avail == 0) {
            chunks_.pop_front();
            fracOffset_ = 0.0;
            continue;
        }

        const bool directCopy = (std::fabs(front.sampleRate - outSampleRate) < 10.0) &&
                                (std::fabs(rate - 1.0) < 0.005) &&
                                (fracOffset_ < 1e-4);
        if (directCopy) {
            const uint32_t take = std::min(avail, outFrames - written);
            std::memcpy(outL + written, front.left.data() + front.readOffset, take * sizeof(float));
            std::memcpy(outR + written, front.right.data() + front.readOffset, take * sizeof(float));
            front.readOffset += take;
            totalFrames_ = (totalFrames_ >= take) ? (totalFrames_ - take) : 0;
            written += take;
            if (front.readOffset >= front.left.size()) {
                chunks_.pop_front();
                fracOffset_ = 0.0;
            }
        } else {
            const double step = (front.sampleRate / outSampleRate) * rate;
            double pos = static_cast<double>(front.readOffset) + fracOffset_;
            while (written < outFrames && pos + 1.0 < static_cast<double>(front.left.size())) {
                const uint32_t idx0 = static_cast<uint32_t>(pos);
                const float frac = static_cast<float>(pos - static_cast<double>(idx0));
                const uint32_t idx1 = idx0 + 1;
                outL[written] = front.left[idx0] * (1.0f - frac) + front.left[idx1] * frac;
                outR[written] = front.right[idx0] * (1.0f - frac) + front.right[idx1] * frac;
                written += 1;
                pos += step;
            }
            const uint32_t consumed = static_cast<uint32_t>(std::floor(pos));
            if (consumed >= front.left.size() - 1) {
                const size_t rem = (front.left.size() > front.readOffset) ? (front.left.size() - front.readOffset) : 0;
                totalFrames_ = (totalFrames_ >= rem) ? (totalFrames_ - rem) : 0;
                chunks_.pop_front();
                fracOffset_ = 0.0;
            } else {
                const size_t adv = (consumed > front.readOffset) ? (consumed - front.readOffset) : 0;
                front.readOffset = consumed;
                fracOffset_ = pos - static_cast<double>(consumed);
                totalFrames_ = (totalFrames_ >= adv) ? (totalFrames_ - adv) : 0;
            }
        }
    }

    hasAudio_.store(!chunks_.empty(), std::memory_order_release);
    if (outHadAudio) *outHadAudio = (written > 0);
}

bool BridgeTimedQueue::HasQueuedAudio() const {
    return hasAudio_.load(std::memory_order_acquire);
}

size_t BridgeTimedQueue::BufferedFrames() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return totalFrames_;
}

} // namespace spatial
