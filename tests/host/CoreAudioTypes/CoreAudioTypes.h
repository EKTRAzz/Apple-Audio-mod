#pragma once

// Declarations used only by the non-Apple C++ test target. Apple builds use the SDK.
#include <cstdint>
struct AudioStreamBasicDescription {
    double mSampleRate;
    uint32_t mFormatID, mFormatFlags, mBytesPerPacket, mFramesPerPacket, mBytesPerFrame;
    uint32_t mChannelsPerFrame, mBitsPerChannel, mReserved;
};
struct AudioBuffer { uint32_t mNumberChannels, mDataByteSize; void *mData; };
struct AudioBufferList { uint32_t mNumberBuffers; AudioBuffer mBuffers[1]; };
constexpr uint32_t kAudioFormatLinearPCM = 0x6c70636d;
constexpr uint32_t kAudioFormatFlagIsFloat = 1, kAudioFormatFlagIsBigEndian = 2;
constexpr uint32_t kAudioFormatFlagIsSignedInteger = 4, kAudioFormatFlagIsPacked = 8;
constexpr uint32_t kAudioFormatFlagIsNonInterleaved = 32;
constexpr uint32_t kLinearPCMFormatFlagsSampleFractionMask = 0x3f << 7;
