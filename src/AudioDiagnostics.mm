#include "AudioDiagnostics.h"
#if ENABLE_AUDIO_DIAGNOSTICS
#include <atomic>
#include <dispatch/dispatch.h>
#include <os/log.h>

namespace spatial {
namespace {
constexpr unsigned count = static_cast<unsigned>(AudioEvent::Count);
std::atomic<unsigned> hits[count]{};
static_assert(std::atomic<unsigned>::is_always_lock_free);
#define SPATIAL_EVENT_NAME(name) #name,
constexpr const char *names[] = { SPATIAL_AUDIO_EVENTS(SPATIAL_EVENT_NAME) };
#undef SPATIAL_EVENT_NAME
dispatch_source_t timer;
}

void Trace(AudioEvent event) { hits[static_cast<unsigned>(event)].fetch_add(1, std::memory_order_relaxed); }

void StartAudioDiagnostics() {
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              5 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
    dispatch_source_set_event_handler(timer, ^{
        for (unsigned i = 0; i < count; ++i) {
            unsigned n = hits[i].exchange(0, std::memory_order_relaxed);
            if (n) os_log_info(OS_LOG_DEFAULT, "SpatialAudio %{public}s: %u", names[i], n);
        }
    });
    dispatch_resume(timer);
}
} // namespace spatial
#endif
