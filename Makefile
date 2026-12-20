# Apple's SDK/Clang compile the AppKit boundary; Zig owns the executable.
ZIG ?= $(shell command -v zig || for z in /opt/homebrew/opt/zig@0.16/bin/zig /usr/local/opt/zig@0.16/bin/zig /opt/homebrew/opt/zig/bin/zig /usr/local/opt/zig/bin/zig; do if test -x "$$z"; then echo "$$z"; break; fi; done)
SDK := $(shell xcrun --sdk macosx --show-sdk-path)
CACHE := --cache-dir build/zig-cache --global-cache-dir build/zig-global-cache
# Use the same signing identity across rebuilds to keep Accessibility grants.
SIGN_IDENTITY ?= -
# Release builds use a separate build directory per architecture. Local
# previews keep their native host target unless ARCH is set explicitly.
ifneq ($(ARCH),)
ifeq ($(ARCH),arm64)
ZIG_ARCH := aarch64
else ifeq ($(ARCH),x86_64)
ZIG_ARCH := x86_64
else
$(error ARCH must be arm64 or x86_64)
endif
CLANG_TARGET := -arch $(ARCH) -mmacosx-version-min=14.0
ZIG_TARGET := -target $(ZIG_ARCH)-macos.14.0
endif
APP := build/ZigDock.app
APP_LICENSE := $(APP)/Contents/Resources/LICENSE
BIN := $(APP)/Contents/MacOS/zig-dock
FULLSCREEN_BIN := $(APP)/Contents/Helpers/zig-dock-fullscreen
DESKTOP := build/ax_windows.o build/desktops.o build/desktop_controls.o build/video_client.o
NATIVE := build/workspace.o build/bar.o build/bar_visibility.o build/position_menu.o build/keys.o build/switcher_panel.o $(DESKTOP)
LINK := $(ZIG_TARGET) -lc -lobjc --sysroot "$(SDK)" -F"$(SDK)/System/Library/Frameworks" -L/usr/lib -framework AppKit -framework Foundation -framework CoreGraphics -framework ApplicationServices -framework Carbon -O ReleaseSmall -fstrip

.DELETE_ON_ERROR:
.PHONY: all run test test-installer release clean check-zig
all: $(BIN)

check-zig:
	@test -n "$(ZIG)" || { echo 'Zig 0.16.x required (or set ZIG=/path/to/zig)' >&2; exit 1; }
	@case "$$('$(ZIG)' version)" in 0.16.*) ;; *) echo 'Zig 0.16.x required (or set ZIG=/path/to/zig)' >&2; exit 1;; esac

build/%.o: src/%.m src/dock.h
	@mkdir -p build
	xcrun --sdk macosx clang -Os -Wall -fobjc-arc -fblocks $(or $(CLANG_TARGET),$(MIN_OS)) -c "$<" -o "$@"

build/bar.o build/bar_visibility.o: src/bar_visibility.h
$(DESKTOP) build/workspace.o build/bar.o build/position_menu.o: src/desktops.h src/position.h
build/desktops.o build/ax_windows.o: src/ax_windows.h

# The media frameworks and capture buffers live only in the on-demand viewer.
ifneq ($(wildcard $(SDK)/System/Library/Frameworks/ScreenCaptureKit.framework/Headers/SCContentSharingPicker.h),)
VIEWER := $(APP)/Contents/Helpers/ZigDockVideo.app
VIDEO_BIN := $(VIEWER)/Contents/MacOS/zig-dock-video
VIDEO_NATIVE := build/video_stream.o build/video_panel.o
$(VIDEO_NATIVE): MIN_OS := -mmacosx-version-min=14.0
$(VIDEO_NATIVE): src/video.h

$(VIEWER)/Contents/Info.plist: VideoInfo.plist
	@mkdir -p "$(@D)"
	cp "$<" "$@"

$(VIDEO_BIN): src/video_main.zig src/VideoGeometry.zig $(VIDEO_NATIVE) $(VIEWER)/Contents/Info.plist | check-zig
	@mkdir -p "$(@D)"
	"$(ZIG)" build-exe src/video_main.zig $(VIDEO_NATIVE) $(LINK) -framework ScreenCaptureKit -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework QuartzCore -femit-bin="$@" $(CACHE)
	/usr/bin/codesign --force --sign "$(SIGN_IDENTITY)" --timestamp=none "$(VIEWER)"
endif

$(APP)/Contents/Info.plist: Info.plist
	@mkdir -p "$(@D)"
	cp "$<" "$@"

$(APP_LICENSE): LICENSE
	@mkdir -p "$(@D)"
	cp "$<" "$@"

# launchd hosts the fullscreen endpoint separately from the AppKit launcher.
build/bar_visibility.o: src/fullscreen_notice.h
$(FULLSCREEN_BIN): src/fullscreen.m src/fullscreen_notice.h
	@mkdir -p "$(@D)"
	xcrun --sdk macosx clang $(CLANG_TARGET) -Os -Wall -fobjc-arc -fblocks $< -framework Foundation -framework ApplicationServices -o "$@"
	/usr/bin/codesign --force --sign "$(SIGN_IDENTITY)" --timestamp=none "$@"

$(BIN): src/main.zig src/Store.zig src/Strip.zig src/Model.zig src/Switcher.zig src/Workspaces.zig src/desktop_bridge.zig $(NATIVE) $(VIDEO_BIN) $(FULLSCREEN_BIN) $(APP)/Contents/Info.plist $(APP_LICENSE) | check-zig
	@mkdir -p "$(@D)"
	"$(ZIG)" build-exe src/main.zig $(NATIVE) $(LINK) -femit-bin="$@" $(CACHE)
	/usr/bin/codesign --force --sign "$(SIGN_IDENTITY)" --timestamp=none "$(APP)"

run: $(BIN)
	"$(BIN)"

test: | check-zig
	"$(ZIG)" test src/model_test.zig -lc -O ReleaseSafe $(CACHE)

test-installer:
	@mkdir -p build
	xcrun swiftc -swift-version 5 -parse-as-library installer/DockMigration.swift installer/test/MigrationTests.swift -o build/test-migration
	build/test-migration
	scripts/test/selftest --installer

release:
	SIGN_IDENTITY="$(SIGN_IDENTITY)" scripts/release "$(VERSION)"

clean:
	rm -rf build
