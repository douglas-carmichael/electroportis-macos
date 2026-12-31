# ElectroPortis for macOS. Needs Xcode (for the Metal compiler).
#   make          build the screen saver
#   make install  install it for the current user
#   make run      try it in a window (f: full screen, o: options, q: quit)
#   make -j test  check the animation against the original
#   make bench    time each style on this Mac's GPU
#   make release  sign, notarize and zip it for other people's Macs

BUILD    := build
SAVER    := $(BUILD)/ElectroPortis.saver
DEST     := $(HOME)/Library/Screen Savers
MINIMUM  := 14.0
ARCHS    := arm64 x86_64
# Ad hoc: good for this Mac only. `make release` signs with a Developer ID.
SIGN     := -
RELEASE_SIGN := Developer ID Application
# Credentials saved in the keychain by: xcrun notarytool store-credentials electroportis
NOTARY_PROFILE := electroportis
VERSION  := $(shell /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
RELEASE  := $(BUILD)/release

SWIFTC   := xcrun swiftc -O -swift-version 5 -warnings-as-errors
HOST     := -target $(shell uname -m)-apple-macos$(MINIMUM)
TYPES    := Sources/Renderer/ShaderTypes.h
ENGINE   := $(wildcard Sources/Engine/*.swift)
RENDERER := $(wildcard Sources/Renderer/*.swift)
SOURCES  := $(ENGINE) $(RENDERER) $(wildcard Sources/Saver/*.swift)
METALLIB := $(BUILD)/default.metallib
SNAPSHOT := $(BUILD)/ep-snapshot
SEEDS    := 1 2 3 1234567 4294967295

.PHONY: all install uninstall run test bench release clean $(SEEDS:%=test-%)
.DELETE_ON_ERROR:

all: $(SAVER)

$(BUILD):
	mkdir -p $@

$(METALLIB): Sources/Renderer/Shaders.metal $(TYPES) | $(BUILD)
	xcrun -sdk macosx metal -std=metal3.1 -mmacosx-version-min=$(MINIMUM) -Wall -Wextra -o $@ $<

$(BUILD)/ElectroPortis-%: $(SOURCES) $(TYPES) | $(BUILD)
	$(SWIFTC) -target $*-apple-macos$(MINIMUM) -module-name ElectroPortis -emit-library -Xlinker -bundle \
		-import-objc-header $(TYPES) $(SOURCES) -o $@

$(SNAPSHOT): Sources/Viewer/snapshot.swift $(ENGINE) $(RENDERER) $(TYPES) | $(BUILD)
	$(SWIFTC) $(HOST) -parse-as-library -import-objc-header $(TYPES) $(filter %.swift,$^) -o $@

$(BUILD)/ep-viewer: Sources/Viewer/host.swift | $(BUILD)
	$(SWIFTC) $(HOST) -parse-as-library $< -o $@

$(BUILD)/thumbnail@2x.png: $(SNAPSHOT) $(METALLIB)
	$(SNAPSHOT) $(METALLIB) $@ size=180x116 seed=6 step=4100 frames=60

$(BUILD)/thumbnail.png: $(SNAPSHOT) $(METALLIB)
	$(SNAPSHOT) $(METALLIB) $@ size=90x58 seed=6 step=4100 frames=60

$(SAVER): $(ARCHS:%=$(BUILD)/ElectroPortis-%) $(METALLIB) $(BUILD)/thumbnail.png $(BUILD)/thumbnail@2x.png Resources/Info.plist LICENSE.md
	rm -rf $@
	mkdir -p $@/Contents/MacOS $@/Contents/Resources
	lipo -create $(ARCHS:%=$(BUILD)/ElectroPortis-%) -output $@/Contents/MacOS/ElectroPortis
	cp Resources/Info.plist $@/Contents/
	cp $(METALLIB) $(BUILD)/thumbnail.png $(BUILD)/thumbnail@2x.png LICENSE.md $@/Contents/Resources/
	codesign --force --options runtime --sign "$(SIGN)" $@

install: $(SAVER)
	mkdir -p "$(DEST)"
	rm -rf "$(DEST)/ElectroPortis.saver"
	cp -R $(SAVER) "$(DEST)/"
	@echo "Installed. Choose ElectroPortis in System Settings > Screen Saver, under Other."

uninstall:
	rm -rf "$(DEST)/ElectroPortis.saver"

run: $(SAVER) $(BUILD)/ep-viewer
	$(BUILD)/ep-viewer $(SAVER)

$(BUILD)/engine-test: Tests/main.swift $(ENGINE) | $(BUILD)
	$(SWIFTC) $(HOST) $^ -o $@

# One target per seed, so that make -j runs them side by side.
test: $(SEEDS:%=test-%)

$(SEEDS:%=test-%): test-%: $(BUILD)/engine-test
	@$< $*

bench: $(SNAPSHOT) $(METALLIB)
	@for style in classic luminous mirror; do \
		$(SNAPSHOT) $(METALLIB) $(BUILD)/bench-$$style.png style=$$style size=3840x2160 frames=300; done

# Works on a copy, so the everyday build keeps its own signature. The notary's
# ticket is stapled on, so the saver also opens on a Mac that is offline.
release: $(SAVER) test
	@security find-identity -v -p codesigning | grep -q "$(RELEASE_SIGN)" || \
		{ echo "No \"$(RELEASE_SIGN)\" certificate in the keychain. See README.md."; exit 1; }
	@xcrun notarytool history --keychain-profile "$(NOTARY_PROFILE)" >/dev/null 2>&1 || \
		{ echo "Can't use the notary profile \"$(NOTARY_PROFILE)\". See README.md."; exit 1; }
	rm -rf $(RELEASE)
	mkdir -p $(RELEASE)
	cp -R $(SAVER) $(RELEASE)/
	codesign --force --options runtime --timestamp --sign "$(RELEASE_SIGN)" $(RELEASE)/ElectroPortis.saver
	codesign --verify --strict $(RELEASE)/ElectroPortis.saver
	ditto -c -k --keepParent $(RELEASE)/ElectroPortis.saver $(RELEASE)/upload.zip
	xcrun notarytool submit $(RELEASE)/upload.zip --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple $(RELEASE)/ElectroPortis.saver
	xcrun stapler validate $(RELEASE)/ElectroPortis.saver
	rm $(RELEASE)/upload.zip
	ditto -c -k --keepParent $(RELEASE)/ElectroPortis.saver $(RELEASE)/ElectroPortis-$(VERSION).zip
	@echo "Ready: $(RELEASE)/ElectroPortis-$(VERSION).zip"

clean:
	rm -rf $(BUILD)
