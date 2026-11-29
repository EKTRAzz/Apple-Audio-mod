#include <AudioToolbox/AudioToolbox.h>
#include <cstdio>
#include <dlfcn.h>

extern "C" void InstallTestObserver();
extern "C" OSStatus EarlyCall();
int main() {
    InstallTestObserver();
    UInt32 bytes = 0;
    if (AudioFormatGetPropertyInfo(0, 0, nullptr, &bytes) != 27419) { std::puts("main import missed"); return 1; }
    if (EarlyCall() != 27419) { std::puts("preloaded framework missed"); return 1; }
    auto lib = dlopen("./Late.framework/Late", RTLD_NOW | RTLD_LOCAL);
    if (!lib) { std::puts(dlerror()); return 1; }
    auto late = reinterpret_cast<OSStatus (*)()>(dlsym(lib, "LateCall"));
    if (!late || late() != 27419) { std::puts("late framework missed"); return 1; }
    auto resolved = reinterpret_cast<decltype(&AudioFormatGetPropertyInfo)>(dlsym(RTLD_DEFAULT, "AudioFormatGetPropertyInfo"));
    if (!resolved || resolved(0, 0, nullptr, &bytes) != 27419) { std::puts("lookup missed"); return 1; }
    dlclose(lib);
    std::puts("main, preloaded framework, late framework, and explicit lookup passed");
}
