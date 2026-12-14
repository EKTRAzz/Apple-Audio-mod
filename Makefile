# Build the unified iOS arm64 Spatial Audio + 10-Band EQ library using Xcode's platform SDK.
CXX_IOS = xcrun --sdk iphoneos clang++
SDK = $(shell xcrun --sdk iphoneos --show-sdk-path)
HOST_CXX ?= c++
OUT_DIR := build

HEADROOM_DB ?= -2.5f
ENABLE_HOOK_AUDIOUNIT ?= 1
ENABLE_HOOK_AUDIOQUEUE ?= 1
ENABLE_HOOK_AVPLAYER ?= 1
ENABLE_HOOK_SAMPLEBUFFER ?= 1
ENABLE_AUDIO_DIAGNOSTICS ?= 0
ENABLE_EQ_UI ?= 1
ENABLE_OVERLAY_UI ?= $(ENABLE_EQ_UI)

FLAGS = -arch arm64 -miphoneos-version-min=15.0 -isysroot "$(SDK)" -O3 -fPIC -fobjc-arc \
    -std=c++17 -Wall -Wextra -Wno-deprecated-declarations -Isrc \
    -DSPATIAL_HEADROOM_DB=$(HEADROOM_DB) \
    -DENABLE_OVERLAY_UI=$(ENABLE_OVERLAY_UI) -DENABLE_EQ_UI=$(ENABLE_EQ_UI) \
    -DENABLE_HOOK_AUDIOUNIT=$(ENABLE_HOOK_AUDIOUNIT) -DENABLE_HOOK_AUDIOQUEUE=$(ENABLE_HOOK_AUDIOQUEUE) \
    -DENABLE_HOOK_AVPLAYER=$(ENABLE_HOOK_AVPLAYER) -DENABLE_HOOK_SAMPLEBUFFER=$(ENABLE_HOOK_SAMPLEBUFFER) \
    -DENABLE_AUDIO_DIAGNOSTICS=$(ENABLE_AUDIO_DIAGNOSTICS)

CORE := src/Convolver.cpp src/WavLoader.cpp src/EqualizerDSP.cpp src/SpatialEngine.mm
TEST_SOURCES := $(CORE) src/PipelineCoordinator.mm src/BridgeTimedQueue.cpp
SOURCES := $(CORE) src/SpatialConfig.mm src/EqualizerEngine.mm src/RouteMonitor.mm \
    src/PipelineCoordinator.mm src/BridgeTimedQueue.cpp src/SymbolHook.mm src/AudioDiagnostics.mm \
    src/HookAudioUnit.mm src/HookAudioQueue.mm src/HookAVPlayer.mm src/AudioUnitBridge.mm \
    src/HookSampleBufferRenderer.mm src/OverlayUI.mm src/Entry.mm
FRAMEWORKS := -framework Foundation -framework UIKit -framework CoreGraphics -framework QuartzCore \
    -framework AVFoundation -framework AudioToolbox -framework CoreMedia -framework MediaToolbox \
    -framework CoreFoundation -framework UniformTypeIdentifiers

TARGET := $(OUT_DIR)/SpatialDSP_ApplePro2.dylib

.PHONY: all dylib clean ir test test-images FORCE
all: $(TARGET)
dylib: $(TARGET)
$(OUT_DIR):
	mkdir -p "$@"

# Options and SDK selection can change between invocations.
$(TARGET): $(SOURCES) $(wildcard src/*.h) FORCE | $(OUT_DIR)
	$(CXX_IOS) $(FLAGS) -dynamiclib -install_name @rpath/$(@F) \
	    $(SOURCES) $(FRAMEWORKS) -o "$@"
	codesign --force --sign - "$@"
	codesign --verify "$@"

# Host compilers on Darwin use the real Core Audio types, other hosts use the test declarations.
HOST_TYPES := $(if $(filter Darwin,$(shell uname -s)),,-Itests/host)
test: | $(OUT_DIR)
	$(HOST_CXX) -std=c++17 -O2 -Wall -Wextra -Werror -Isrc $(HOST_TYPES) \
	    -DSPATIAL_HEADROOM_DB=$(HEADROOM_DB) -x c++ $(TEST_SOURCES) tests/pcm.cpp -o $(OUT_DIR)/pcm-test
	$(OUT_DIR)/pcm-test

test-images: | $(OUT_DIR)
	sh tests/image-rebinding.sh "$(OUT_DIR)"

ir:
	python3 tools/wav_to_ir.py assets/Apple_Pro2_Stereo.wav src/ir_data.h

clean:
	rm -rf $(OUT_DIR)
