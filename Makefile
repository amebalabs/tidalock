SHELL := /bin/bash
export MACOSX_DEPLOYMENT_TARGET = 14.0
APP := build/bundle
SPARKLE := -F build/sparkle -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks
CORE := Sources/Audio.swift Sources/Microphone.swift Sources/Pairing.swift Sources/Role.swift Sources/Clipboard.swift Sources/ClipboardImage.swift Sources/Transfer.swift Sources/Discovery.swift Sources/Transport.swift Sources/Frames.swift Sources/ScreenTiles.swift Sources/Input.swift Sources/Karabiner.swift Sources/DesktopSwipe.swift Sources/Maintenance.swift Sources/VirtualScale.swift Sources/ScalePicker.swift Sources/SettingsWindow.swift Sources/DockIcon.swift Sources/StatusIcon.swift Sources/MainDisplay.swift Sources/DisplayRecovery.swift Sources/SharingPower.swift
.PHONY: all test clean
all: build/app.stamp

build/AudioRing.o: Sources/AudioRing.c Sources/AudioRing.h Makefile
	@mkdir -p build
	clang -target arm64-apple-macos14.0 -Wall -Wextra -O3 -c $< -o $@

build/Tiles.o: Sources/Tiles.c Sources/Tiles.h Makefile
	@mkdir -p build
	clang -target arm64-apple-macos14.0 -Wall -Wextra -O3 -c $< -o $@

build/sparkle/.verified: Scripts/sparkle.sh
	bash Scripts/sparkle.sh

# Recheck the Keychain on each app build. Preserve the timestamp when the
# identity is unchanged so a no-op install doesn't recompile the app.
.PHONY: FORCE
FORCE:
build/development-identity: FORCE Scripts/development-identity.sh
	@mkdir -p build
	@set -e; identity=$$(bash Scripts/development-identity.sh); \
	if [[ ! -f "$@" || "$$(cat "$@")" != "$$identity" ]]; then \
		printf '%s\n' "$$identity" > "$@"; \
	fi

DRIVER := $(APP)/Contents/PlugIns/TidalockMicrophone.driver
$(DRIVER)/Contents/MacOS/TidalockMicrophone: Microphone/Driver.c Microphone/Info.plist Makefile
	@mkdir -p "$(@D)"
	cp Microphone/Info.plist "$(DRIVER)/Contents/"
	clang -target arm64-apple-macos14.0 -Wall -Wextra -Wno-unused-parameter -O2 -bundle -framework CoreFoundation $< -o "$@"

build/app.stamp: $(DRIVER)/Contents/MacOS/TidalockMicrophone AudioInput.entitlements build/sparkle/.verified build/development-identity Scripts/sign.sh build/AudioRing.o build/Tiles.o Sources/* Info.plist Makefile Icon.swift
	@mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	clang -target arm64-apple-macos14.0 -O2 -fobjc-arc -c Sources/Virtual.m -o build/Virtual.o
	swiftc -target arm64-apple-macos14.0 -swift-version 5 -whole-module-optimization -O -import-objc-header Sources/Virtual.h Sources/*.swift build/Virtual.o build/AudioRing.o build/Tiles.o $(SPARKLE) -o "$(APP)/Contents/MacOS/Tidalock"
	cp Info.plist "$(APP)/Contents/"
	swift Icon.swift
	iconutil -c icns build/App.iconset -o "$(APP)/Contents/Resources/App.icns"
	cp build/sparkle/LICENSE "$(APP)/Contents/Resources/Sparkle-LICENSE"
	@set -e; tmp=$$(mktemp -d "$${TMPDIR:-.}/tidalock-app.XXXXXXXX"); trap 'rm -r "$$tmp"' EXIT; \
	app="$$tmp/Tidalock.app"; \
	ditto --noextattr --norsrc "$(APP)" "$$app"; \
	ditto --noextattr --norsrc build/sparkle/Sparkle.framework "$$app/Contents/Frameworks/Sparkle.framework"; \
	bash Scripts/sign.sh "$$app" "$$(cat build/development-identity)" development; \
	stage=$$(mktemp -d build/.stage.XXXXXXXX); \
	trap 'rm -r "$$tmp" "$$stage"' EXIT; \
	ditto --noextattr --norsrc "$$app" "$$stage/Tidalock.app"; \
	if test -e "build/Tidalock.app"; then mv "build/Tidalock.app" "$$stage/old.app"; fi; \
	if ! mv "$$stage/Tidalock.app" build/; then \
		if test -e "$$stage/old.app"; then mv "$$stage/old.app" "build/Tidalock.app"; fi; \
		exit 1; \
	fi
	@touch $@

test: build/Tests build/DriverTests $(DRIVER)/Contents/MacOS/TidalockMicrophone
	build/DriverTests "$(DRIVER)"
	bash Tests/signing.sh
	build/Tests

build/DriverTests: Tests/DriverTests.c Makefile
	@mkdir -p build
	clang -target arm64-apple-macos14.0 -Wall -Wextra -O2 -framework CoreFoundation $< -o $@

TEST_SOURCES := $(CORE) Sources/StatusMenu.swift Sources/Presentation.swift Sources/Performance.swift Sources/ViewerShortcut.swift Sources/ConnectionStats.swift Sources/ViewerResolution.swift Sources/CursorShape.swift Sources/DisconnectLock.swift
build/Tests: build/AudioRing.o build/Tiles.o $(TEST_SOURCES) Tests/*.swift
	@mkdir -p build
	swiftc -target arm64-apple-macos14.0 -swift-version 5 -whole-module-optimization -O -import-objc-header Sources/Virtual.h $(TEST_SOURCES) build/AudioRing.o build/Tiles.o Tests/*.swift -o $@

clean:
	rm -rf build

.PHONY: benchmark
benchmark: build/Drag
	build/Drag

build/Drag: build/AudioRing.o build/Tiles.o $(CORE) Benchmarks/Drag.swift
	swiftc -target arm64-apple-macos14.0 -swift-version 5 -whole-module-optimization -O -import-objc-header Sources/Virtual.h $(CORE) build/AudioRing.o build/Tiles.o Benchmarks/Drag.swift -o $@

.PHONY: install package
install: all
	@mkdir -p "$$HOME/Applications"
	ditto build/Tidalock.app "$$HOME/Applications/Tidalock.app"
	codesign --verify --deep --strict "$$HOME/Applications/Tidalock.app"

package: all
	ditto -c -k --keepParent build/Tidalock.app build/Tidalock-macOS-arm64.zip
