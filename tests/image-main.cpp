#include <AudioToolbox/AudioToolbox.h>
#include <cstdio>
#include <dlfcn.h>
#include <thread>
#include <vector>

extern "C" void InstallTestObserver();
extern "C" OSStatus EarlyCall();

namespace {
void Step(const char *msg) {
    std::fprintf(stderr, "[image-test] %s\n", msg);
    std::fflush(stderr);
}
} // namespace

int main() {
    Step("1. InstallTestObserver");
    InstallTestObserver();

    Step("2. AudioFormatGetPropertyInfo (main binary)");
    UInt32 bytes = 0;
    if (AudioFormatGetPropertyInfo(0, 0, nullptr, &bytes) != 27419) { std::puts("main import missed"); return 1; }

    Step("3. EarlyCall (preloaded no_fixup_chains)");
    if (EarlyCall() != 27419) { std::puts("preloaded framework missed"); return 1; }

    // Ensure dlsym(..., nullptr) passes through safely without crashing on null name.
    Step("4. dlsym(RTLD_DEFAULT, nullptr)");
    void *nullSym = dlsym(RTLD_DEFAULT, nullptr);
    if (nullSym != nullptr) { std::puts("unexpected non-null symbol for nullptr"); return 1; }

    Step("5. dlopen Late.framework");
    auto lib = dlopen("./Late.framework/Late", RTLD_NOW | RTLD_LOCAL);
    if (!lib) { std::puts(dlerror()); return 1; }

    Step("6. LateCall");
    auto late = reinterpret_cast<OSStatus (*)()>(dlsym(lib, "LateCall"));
    if (!late || late() != 27419) { std::puts("late framework missed"); return 1; }

    Step("7. dlsym(RTLD_DEFAULT, AudioFormatGetPropertyInfo)");
    auto resolved = reinterpret_cast<decltype(&AudioFormatGetPropertyInfo)>(dlsym(RTLD_DEFAULT, "AudioFormatGetPropertyInfo"));
    if (!resolved || resolved(0, 0, nullptr, &bytes) != 27419) { std::puts("lookup missed"); return 1; }
    dlclose(lib);

    // Concurrent dlopen across multiple dynamic frameworks exercises SymbolHook page-protection mutex.
    Step("8. concurrent dlopen Late & LateTwo");
    bool concurrentOk = true;
    std::vector<std::thread> workers;
    const char *paths[2] = {"./Late.framework/Late", "./LateTwo.framework/LateTwo"};
    const char *syms[2] = {"LateCall", "LateTwoCall"};
    for (int t = 0; t < 4; ++t) {
        workers.emplace_back([&, t]() {
            const int idx = t % 2;
            void *h = dlopen(paths[idx], RTLD_NOW | RTLD_LOCAL);
            if (!h) { concurrentOk = false; return; }
            auto fn = reinterpret_cast<OSStatus (*)()>(dlsym(h, syms[idx]));
            if (!fn || fn() != 27419) concurrentOk = false;
            dlclose(h);
        });
    }
    for (auto &w : workers) w.join();
    if (!concurrentOk) { std::puts("concurrent dlopen framework missed"); return 1; }

    std::puts("main, preloaded framework, late framework, null dlsym, and concurrent dlopen passed");
}
