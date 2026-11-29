#include <AudioToolbox/AudioToolbox.h>
extern "C" OSStatus PROBE() {
    UInt32 bytes = 0;
    return AudioFormatGetPropertyInfo(0, 0, nullptr, &bytes);
}
