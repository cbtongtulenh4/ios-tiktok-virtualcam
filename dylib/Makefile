SDK := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC  := xcrun --sdk iphoneos clang

ARCH     := arm64
MIN_IOS  := 16.0
OUT_DIR  := build
OUT      := $(OUT_DIR)/VirtualCam.dylib

CFLAGS   := -arch $(ARCH) -isysroot $(SDK) -miphoneos-version-min=$(MIN_IOS) -O2 -Wall -Wextra -Wno-unused-parameter
OBJCFLAGS := $(CFLAGS) -fobjc-arc

LDFLAGS  := -arch $(ARCH) -isysroot $(SDK) -miphoneos-version-min=$(MIN_IOS) \
            -dynamiclib -install_name @rpath/VirtualCam.dylib \
            -framework Foundation \
            -framework AVFoundation \
            -framework CoreMedia \
            -framework CoreVideo \
            -framework VideoToolbox \
            -framework AudioToolbox \
            -framework CoreGraphics \
            -framework UIKit

C_SRCS   := fishhook.c
M_SRCS   := VCamRingBuffer.m VCamVideoDecoder.m VCamGameBridge.m VCamServer.m VCamHooks.m VCamEntry.m

C_OBJS   := $(patsubst %.c,$(OUT_DIR)/%.o,$(C_SRCS))
M_OBJS   := $(patsubst %.m,$(OUT_DIR)/%.o,$(M_SRCS))

.PHONY: all clean

all: $(OUT)

$(OUT_DIR):
	mkdir -p $(OUT_DIR)

$(OUT_DIR)/%.o: %.c | $(OUT_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(OUT_DIR)/%.o: %.m | $(OUT_DIR)
	$(CC) $(OBJCFLAGS) -c $< -o $@

$(OUT): $(C_OBJS) $(M_OBJS)
	$(CC) $(LDFLAGS) $(C_OBJS) $(M_OBJS) -o $(OUT)
	otool -L $(OUT)
	file $(OUT)
	ls -lh $(OUT)

clean:
	rm -rf $(OUT_DIR)
