# MoonlightTest ATV3 probe appliance build.
# Android-style SDK stub fixes live in ~/theos/sdks/iPhoneOS9.3.sdk (simulator
# archs stripped, missing liblaunch re-export removed) and were done once.

SDK     := $(HOME)/theos/sdks/iPhoneOS9.3.sdk
CC      := $(HOME)/theos/toolchain/linux/iphone/bin/clang
TARGET  := -target armv7-apple-ios8.0 -isysroot $(SDK)
INCLUDES := -Isrc -Ithird_party/moonlight-common-c/src \
            -Ithird_party/out/opus/include -Ithird_party/out/expat \
            -Ithird_party/src/expat-2.5.0/lib \
            -Ithird_party/src/openssl-1.1.1w/include
CFLAGS  := $(TARGET) -marm -O2 -Wall -fno-objc-arc \
           -fno-objc-convert-messages-to-runtime-calls $(INCLUDES)
LDFLAGS := $(TARGET) -bundle -framework UIKit -framework Foundation \
           -framework QuartzCore -framework CoreGraphics \
           -framework AVFoundation -framework CoreMedia \
           -framework CFNetwork -framework AudioToolbox \
           -framework VideoToolbox -framework Security -framework CoreBluetooth -lobjc
STATIC_LIBS := third_party/out/libmoonlight-common-c.a \
               third_party/out/opus/lib/libopus.a \
               third_party/src/openssl-1.1.1w/libssl.a \
               third_party/src/openssl-1.1.1w/libcrypto.a \
               third_party/out/expat/libexpat.a \
               third_party/out/libSystem_missing.tbd

BUNDLE  := build/MoonlightTest.frappliance
BIN     := $(BUNDLE)/MoonlightTest
BLEFIX  := build/atvblefix.dylib
UDPBRIDGE := build/udpbridge
RELEASE_DIR := build/release/package
RELEASE_TAR := build/release/moonlight-appletv3.tar.gz
RELEASE_VERSION ?= 0.1.2
SRCS    := $(wildcard src/*.m)
OBJS    := $(SRCS:src/%.m=build/obj/%.o)

all: $(BIN)

build/obj/%.o: src/%.m $(wildcard src/*.h)
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -c $< -o $@

$(BIN): $(OBJS) Info.plist resources/AppIcon.png resources/TopRowIcon.png resources/English.lproj/InfoPlist.strings
	@mkdir -p $(BUNDLE)
	-$(CC) $(LDFLAGS) $(OBJS) $(STATIC_LIBS) -lz -lm -o $@ 2> build/link.log
	@grep -v 'liblaunch' build/link.log | grep -v 'invalid debug info\|^!dbg\|^!.* = \|^void \|^i32 \|^  br \|^ld: warning: ignoring' || true
	@test -f $@
	cp Info.plist $(BUNDLE)/
	cp resources/AppIcon.png resources/TopRowIcon.png $(BUNDLE)/
	mkdir -p $(BUNDLE)/English.lproj
	cp resources/English.lproj/InfoPlist.strings $(BUNDLE)/English.lproj/
	ldid -S $@

$(BLEFIX): tools/atvblefix.m
	@mkdir -p $(dir $@)
	$(CC) $(TARGET) -marm -O2 -Wall -fno-objc-arc -dynamiclib \
		-framework Foundation -lobjc $< -o $@
	ldid -S $@

$(UDPBRIDGE): tools/udpbridge.c third_party/out/libSystem_missing.tbd
	@mkdir -p $(dir $@)
	$(CC) $(TARGET) -marm -O2 -Wall $< third_party/out/libSystem_missing.tbd -o $@

udpbridge: $(UDPBRIDGE)

$(RELEASE_TAR): $(BIN) $(BLEFIX) install.sh README.md resources/atvblefix.plist
	rm -rf $(RELEASE_DIR)
	mkdir -p $(RELEASE_DIR)
	cp -R $(BUNDLE) $(RELEASE_DIR)/
	cp $(BLEFIX) resources/atvblefix.plist install.sh README.md $(RELEASE_DIR)/
	printf '%s\n' '$(RELEASE_VERSION)' > $(RELEASE_DIR)/VERSION
	mkdir -p $(dir $@)
	tar -czf $@ -C $(RELEASE_DIR) .

release: $(RELEASE_TAR)

# Deploy straight over SSH. /Applications/AppleTV.app/Appliances holds a
# symlink like Kodi's (beigelist needs a link, not a directory copy).
# The TV's scp cannot canonicalize through the /Applications symlink, so stream
# a tar instead (tar writes through it fine).
TV_SSH_TARGET ?= tv
deploy: $(BIN)
	tar -C build -cf - MoonlightTest.frappliance | ssh "$(TV_SSH_TARGET)" 'rm -rf /Applications/MoonlightTest.frappliance && tar -xf - -C /Applications && chmod 755 /Applications/MoonlightTest.frappliance/MoonlightTest && ln -sf /Applications/MoonlightTest.frappliance /Applications/AppleTV.app/Appliances/MoonlightTest.frappliance && ls -la /Applications/MoonlightTest.frappliance /Applications/AppleTV.app/Appliances/'

clean:
	rm -rf build

.PHONY: all deploy release udpbridge clean
