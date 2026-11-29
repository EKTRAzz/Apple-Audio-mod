#include "SymbolHook.h"
#include <AudioToolbox/AudioToolbox.h>

namespace {
OSStatus Marker(AudioFormatPropertyID, UInt32, const void *, UInt32 *) { return 27419; }
}
extern "C" void InstallTestObserver() {
    const auto binding = spatial::BindAudio("AudioFormatGetPropertyInfo", &AudioFormatGetPropertyInfo, &Marker);
    spatial::SymbolHook::Register(&binding, 1);
    spatial::SymbolHook::ObserveImages();
}
