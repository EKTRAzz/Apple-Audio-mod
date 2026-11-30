#include "AudioDiagnostics.h"
#if ENABLE_AUDIO_DIAGNOSTICS
#import <Foundation/Foundation.h>
#include <atomic>
#include <cstdlib>
#include <cstring>
#include <dispatch/dispatch.h>
#include <os/log.h>

namespace spatial {
namespace {
constexpr unsigned count = static_cast<unsigned>(AudioEvent::Count);
std::atomic<unsigned> hits[count]{};
std::atomic<bool> runtimeEnabled{true};
bool envPinned = false;
static_assert(std::atomic<unsigned>::is_always_lock_free);
static_assert(std::atomic<bool>::is_always_lock_free);
#define SPATIAL_EVENT_NAME(name) #name,
constexpr const char *names[] = { SPATIAL_AUDIO_EVENTS(SPATIAL_EVENT_NAME) };
#undef SPATIAL_EVENT_NAME
dispatch_source_t timer;

void RefreshRuntimeToggle() {
    if (envPinned) return;
    @autoreleasepool {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        id val = [defaults objectForKey:@"SpatialAudioDiagnosticsEnabled"];
        if (val != nil) {
            runtimeEnabled.store([defaults boolForKey:@"SpatialAudioDiagnosticsEnabled"], std::memory_order_relaxed);
        }
    }
}
} // namespace

void Trace(AudioEvent event) {
    if (runtimeEnabled.load(std::memory_order_relaxed)) {
        hits[static_cast<unsigned>(event)].fetch_add(1, std::memory_order_relaxed);
    }
}

void StartAudioDiagnostics() {
    if (const char *env = std::getenv("SPATIAL_AUDIO_DIAGNOSTICS")) {
        if (env[0] != '\0') {
            envPinned = true;
            runtimeEnabled.store(std::strcmp(env, "0") != 0, std::memory_order_relaxed);
        }
    }
    RefreshRuntimeToggle();

    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    if (!timer) return;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              5 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
    dispatch_source_set_event_handler(timer, ^{
        RefreshRuntimeToggle();
        if (!runtimeEnabled.load(std::memory_order_relaxed)) return;
        for (unsigned i = 0; i < count; ++i) {
            unsigned n = hits[i].exchange(0, std::memory_order_relaxed);
            if (n) os_log_info(OS_LOG_DEFAULT, "SpatialAudio %{public}s: %u", names[i], n);
        }
    });
    dispatch_resume(timer);
}
} // namespace spatial
#endif
