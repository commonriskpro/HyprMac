# HyprMac Native Build System
# Builds hypr-inject (Mach injector) and libhyprserver.dylib (WindowServer hook)
# This is parallel to the Swift Package Manager build for HyprMac.app

CC = clang
AS = clang

ARCH_FLAGS = -arch arm64e -target arm64e-apple-macos27.0
PAC_FLAGS = -fptrauth-calls -fptrauth-intrinsics
CFLAGS = $(ARCH_FLAGS) $(PAC_FLAGS) -std=c11 -Wall -Wextra -Werror -O2 -fvisibility=hidden -DNDEBUG -Wl,-dead_strip
DYLIB_FLAGS = -dynamiclib -install_name @rpath/libhyprserver.dylib

# Code signing identity
# Automatically detects valid Developer ID Application or Apple Development certificate; falls back to ad-hoc (-)
AUTO_IDENTITY := $(shell security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application:" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
ifeq ($(strip $(AUTO_IDENTITY)),)
AUTO_IDENTITY := $(shell security find-identity -v -p codesigning 2>/dev/null | grep "Apple Development:" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
endif

SIGN_IDENTITY ?= $(if $(strip $(AUTO_IDENTITY)),$(AUTO_IDENTITY),-)
AUTO_INSTALLER_IDENTITY := $(shell security find-identity -v -p basic 2>/dev/null | grep "Developer ID Installer:" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
INSTALLER_IDENTITY ?= $(AUTO_INSTALLER_IDENTITY)

CODESIGN_FLAGS = --force --options runtime
ifneq ($(SIGN_IDENTITY),-)
CODESIGN_FLAGS += --timestamp
endif

BUILD_DIR = build

.PHONY: all clean hook injector client build-hooks test test-swift test-ipc install install-daemon uninstall-daemon app install-app install-agent uninstall package pkg notarize sign

VERSION ?= 0.24.2
PKG_IDENTIFIER ?= com.hyprmac.pkg
PKG_PATH ?= dist/HyprMac-$(VERSION).pkg
NOTARY_PROFILE ?= hyprmac-notary
WALLPAPERS_SOURCE ?= $(HOME)/Downloads/backup-extraido/wallpapers/Wallpapers/MaximRichter

install: install-daemon install-agent

install-agent: app
	@mkdir -p $(HOME)/Library/LaunchAgents
	launchctl bootout gui/$$(id -u)/com.hyprmac.daemon 2>/dev/null || true
	rm -f $(HOME)/Library/LaunchAgents/com.hyprmac.daemon.plist
	launchctl bootout gui/$$(id -u)/com.hyprmac.agent 2>/dev/null || true
	cp -f native/agent/com.hyprmac.agent.plist $(HOME)/Library/LaunchAgents/com.hyprmac.agent.plist
	launchctl bootstrap gui/$$(id -u) $(HOME)/Library/LaunchAgents/com.hyprmac.agent.plist 2>/dev/null || \
	launchctl load -w $(HOME)/Library/LaunchAgents/com.hyprmac.agent.plist
	@sudo ln -sf /Applications/HyprMac.app/Contents/MacOS/HyprMac /usr/local/bin/hyprmac
	@sudo ln -sf /Applications/HyprMac.app/Contents/MacOS/HyprMac /usr/local/bin/HyprMac

uninstall:
	@./uninstall.sh

package: sign
	@mkdir -p dist/package/build dist/package/native/injector dist/package/native/agent
	@cp -R /Applications/HyprMac.app dist/package/build/HyprMac.app
	@cp $(BUILD_DIR)/hypr-inject dist/package/build/hypr-inject
	@cp $(BUILD_DIR)/libhyprserver.dylib dist/package/build/libhyprserver.dylib
	@cp $(BUILD_DIR)/libhyprclient.dylib dist/package/build/libhyprclient.dylib
	@cp native/injector/com.hyprmac.inject.plist dist/package/native/injector/
	@cp native/agent/com.hyprmac.agent.plist dist/package/native/agent/
	@cp install.sh dist/package/
	@cp uninstall.sh dist/package/
	@tar -czf dist/HyprMac-arm64e.tar.gz -C dist/package .
	@rm -rf dist/package
	@echo "✓ Distribution bundle packaged at dist/HyprMac-arm64e.tar.gz"

pkg: sign
	@rm -rf dist/pkgroot dist/pkgscripts
	@mkdir -p dist/pkgroot/Applications
	@mkdir -p dist/pkgroot/Library/LaunchDaemons
	@mkdir -p dist/pkgroot/usr/local/bin
	@mkdir -p dist/pkgroot/usr/local/lib
	@mkdir -p dist/pkgroot/usr/local/share/hyprmac
	@mkdir -p dist/pkgroot/usr/local/share/hyprmac/defaults
	@mkdir -p dist/pkgscripts
	@cp -R /Applications/HyprMac.app dist/pkgroot/Applications/HyprMac.app
	@if [ -d "$(WALLPAPERS_SOURCE)" ]; then \
		echo "Bundling wallpapers from $(WALLPAPERS_SOURCE)"; \
		mkdir -p dist/pkgroot/Applications/HyprMac.app/Contents/Resources/Wallpapers; \
		cp -R "$(WALLPAPERS_SOURCE)"/. dist/pkgroot/Applications/HyprMac.app/Contents/Resources/Wallpapers/; \
	else \
		echo "Warning: wallpaper source not found at $(WALLPAPERS_SOURCE); continuing without bundled wallpapers."; \
	fi
	@cp $(BUILD_DIR)/hypr-inject dist/pkgroot/usr/local/bin/hypr-inject
	@cp $(BUILD_DIR)/libhyprserver.dylib dist/pkgroot/usr/local/lib/libhyprserver.dylib
	@cp $(BUILD_DIR)/libhyprclient.dylib dist/pkgroot/usr/local/lib/libhyprclient.dylib
	@cp native/injector/com.hyprmac.inject.plist dist/pkgroot/Library/LaunchDaemons/com.hyprmac.inject.plist
	@cp native/agent/com.hyprmac.agent.plist dist/pkgroot/usr/local/share/hyprmac/com.hyprmac.agent.plist
	@cp uninstall.sh dist/pkgroot/usr/local/share/hyprmac/uninstall.sh
	@cp packaging/defaults/* dist/pkgroot/usr/local/share/hyprmac/defaults/
	@cp packaging/scripts/preinstall packaging/scripts/postinstall dist/pkgscripts/
	@chmod +x dist/pkgscripts/preinstall dist/pkgscripts/postinstall dist/pkgroot/usr/local/share/hyprmac/uninstall.sh
	@ln -sf /Applications/HyprMac.app/Contents/MacOS/HyprMac dist/pkgroot/usr/local/bin/hyprmac
	@ln -sf /Applications/HyprMac.app/Contents/MacOS/HyprMac dist/pkgroot/usr/local/bin/HyprMac
	pkgbuild --root dist/pkgroot \
		--identifier $(PKG_IDENTIFIER) \
		--version $(VERSION) \
		--scripts dist/pkgscripts \
		--install-location / \
		$(PKG_PATH)
	@if [ -n "$(INSTALLER_IDENTITY)" ]; then \
		productsign --sign "$(INSTALLER_IDENTITY)" --timestamp "$(PKG_PATH)" "$(PKG_PATH).signed"; \
		mv "$(PKG_PATH).signed" "$(PKG_PATH)"; \
	else \
		echo "Warning: Developer ID Installer identity not found; package remains unsigned."; \
	fi
	@rm -rf dist/pkgroot dist/pkgscripts
	@echo "✓ Installer package built at $(PKG_PATH)"

notarize: pkg
	xcrun notarytool submit $(PKG_PATH) --keychain-profile $(NOTARY_PROFILE) --wait
	xcrun stapler staple $(PKG_PATH)
	xcrun stapler validate $(PKG_PATH)

all: hook injector client app

sign: all
	@codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) $(BUILD_DIR)/libhyprserver.dylib
	@codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) $(BUILD_DIR)/libhyprclient.dylib
	@codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) --entitlements native/injector/entitlements.plist $(BUILD_DIR)/hypr-inject
	@codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) /Applications/HyprMac.app/Contents/MacOS/libhyprclient.dylib
	@codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) /Applications/HyprMac.app/Contents/MacOS/HyprMac
	@codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) /Applications/HyprMac.app

build-hooks: hook client injector

test: test-swift test-ipc

test-swift:
	swift test

test-ipc:
	$(MAKE) -C tests
	./tests/test_ipc --self-test

app: client
	swift build -c release
	@mkdir -p /Applications/HyprMac.app/Contents/MacOS
	@mkdir -p /Applications/HyprMac.app/Contents/Resources
	@mkdir -p /Applications/HyprMac.app/Contents/Resources/scripts
	@/usr/libexec/PlistBuddy -c "Add :NSLocationWhenInUseUsageDescription string HyprMac uses your location to list nearby Wi-Fi networks and show the current network name." /Applications/HyprMac.app/Contents/Info.plist 2>/dev/null || \
		/usr/libexec/PlistBuddy -c "Set :NSLocationWhenInUseUsageDescription HyprMac uses your location to list nearby Wi-Fi networks and show the current network name." /Applications/HyprMac.app/Contents/Info.plist
	rm -f /Applications/HyprMac.app/Contents/MacOS/HyprMac
	rm -f /Applications/HyprMac.app/Contents/MacOS/libhyprclient.dylib
	@cp .build/release/HyprMac /Applications/HyprMac.app/Contents/MacOS/HyprMac
	@cp $(BUILD_DIR)/libhyprclient.dylib /Applications/HyprMac.app/Contents/MacOS/libhyprclient.dylib
	@cp assets/fonts/SymbolsNerdFontMono-Regular.ttf /Applications/HyprMac.app/Contents/Resources/
	@cp assets/fonts/LICENSE /Applications/HyprMac.app/Contents/Resources/LICENSE-SymbolsNerdFont
	@rm -rf /Applications/HyprMac.app/Contents/Resources/scripts/python
	@mkdir -p /Applications/HyprMac.app/Contents/Resources/scripts/python
	@cp -R vendor/pywal16/pywal /Applications/HyprMac.app/Contents/Resources/scripts/python/
	@cp -R vendor/pywal16/hyprmac-templates /Applications/HyprMac.app/Contents/Resources/scripts/python/
	@cp vendor/pywal16/pywal16-3.8.10.dist-info/licenses/LICENSE.md /Applications/HyprMac.app/Contents/Resources/scripts/python/LICENSE-pywal16.md
	@cp scripts/wallset.sh scripts/extract_accents.py /Applications/HyprMac.app/Contents/Resources/scripts/
	@chmod +x /Applications/HyprMac.app/Contents/Resources/scripts/wallset.sh /Applications/HyprMac.app/Contents/Resources/scripts/extract_accents.py
	codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) /Applications/HyprMac.app/Contents/MacOS/libhyprclient.dylib
	codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) /Applications/HyprMac.app/Contents/MacOS/HyprMac
	codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) /Applications/HyprMac.app

install-app: app
	launchctl kickstart -k gui/$$(id -u)/com.hyprmac.agent

hook: $(BUILD_DIR)/libhyprserver.dylib

injector: $(BUILD_DIR)/hypr-inject

client: $(BUILD_DIR)/libhyprclient.dylib

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/libhyprclient.dylib: native/client_hook/client.m | $(BUILD_DIR)
	$(CC) $(ARCH_FLAGS) -fobjc-arc -O2 -fvisibility=hidden -DNDEBUG -Wl,-dead_strip -dynamiclib \
		-framework AppKit -framework Foundation -framework QuartzCore \
		-o $@ native/client_hook/client.m
	codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) $@

$(BUILD_DIR)/libhyprserver.dylib: native/server_hook/hook.c native/shared/protocol.h | $(BUILD_DIR)
	$(CC) $(CFLAGS) $(DYLIB_FLAGS) \
		-framework CoreFoundation \
		-o $@ native/server_hook/hook.c
	codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) $@

$(BUILD_DIR)/hypr-inject: native/injector/main.c native/shared/protocol.h native/injector/entitlements.plist | $(BUILD_DIR)
	$(CC) $(CFLAGS) \
		-o $@ native/injector/main.c
	codesign -s "$(SIGN_IDENTITY)" $(CODESIGN_FLAGS) --entitlements native/injector/entitlements.plist $@

install-daemon: $(BUILD_DIR)/hypr-inject $(BUILD_DIR)/libhyprserver.dylib
	sudo cp $(BUILD_DIR)/hypr-inject /usr/local/bin/
	sudo cp $(BUILD_DIR)/libhyprserver.dylib /usr/local/lib/
	sudo cp native/injector/com.hyprmac.inject.plist /Library/LaunchDaemons/
	sudo launchctl load /Library/LaunchDaemons/com.hyprmac.inject.plist

uninstall-daemon:
	-sudo launchctl unload /Library/LaunchDaemons/com.hyprmac.inject.plist
	-sudo rm /Library/LaunchDaemons/com.hyprmac.inject.plist
	-sudo rm /usr/local/bin/hypr-inject
	-sudo rm /usr/local/lib/libhyprserver.dylib

clean:
	rm -rf $(BUILD_DIR)

