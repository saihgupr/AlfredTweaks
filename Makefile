CC      ?= clang
ARCH    ?= arm64
BUILD   := build
DYLIB   := $(BUILD)/libAlfredDepthFilter.dylib
UI_DYLIB := $(BUILD)/libAlfredTweaksUI.dylib
MIN_OS  := -mmacosx-version-min=12.0
WARN    := -Wall -Wextra -Wno-unused-parameter

# Prefer the SDK bundled with the selected Xcode; the CLT SDK can be newer
# than the linker and fail to parse.
SDK ?= $(shell sdk=$$(xcode-select -p)/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk; \
	if [ -d "$$sdk" ]; then echo "$$sdk"; else xcrun --sdk macosx --show-sdk-path; fi)
SYSROOT := -isysroot $(SDK)

all: $(DYLIB) $(UI_DYLIB)

$(BUILD):
	@mkdir -p $(BUILD)

$(BUILD)/df_path.o: src/df_path.c src/df_config.h | $(BUILD)
	$(CC) -arch $(ARCH) -c -O2 $(WARN) $(SYSROOT) $(MIN_OS) -o $@ $<

$(BUILD)/df_mdquery.o: src/df_mdquery.c src/df_mdquery.h src/df_config.h | $(BUILD)
	$(CC) -arch $(ARCH) -c -O2 $(WARN) $(SYSROOT) $(MIN_OS) -o $@ $<

$(BUILD)/depthfilter.o: src/depthfilter.m src/df_config.h | $(BUILD)
	$(CC) -arch $(ARCH) -c -O2 $(WARN) $(SYSROOT) $(MIN_OS) -fobjc-arc -fmodules -o $@ $<

$(DYLIB): $(BUILD)/df_path.o $(BUILD)/df_mdquery.o $(BUILD)/depthfilter.o
	$(CC) -arch $(ARCH) -dynamiclib $(SYSROOT) $(MIN_OS) \
		-install_name @rpath/libAlfredDepthFilter.dylib \
		-framework Foundation -framework CoreServices -o $@ $^

$(BUILD)/at_ui.o: src/at_ui.m | $(BUILD)
	$(CC) -arch $(ARCH) -c -O2 $(WARN) $(SYSROOT) $(MIN_OS) -fobjc-arc -fmodules -o $@ $<

$(UI_DYLIB): $(BUILD)/at_ui.o
	$(CC) -arch $(ARCH) -dynamiclib $(SYSROOT) $(MIN_OS) \
		-install_name @rpath/libAlfredTweaksUI.dylib \
		-framework AppKit -framework Foundation -o $@ $^

$(BUILD)/test_path: tests/test_path.c src/df_path.c src/df_config.h | $(BUILD)
	$(CC) -O1 $(WARN) $(SYSROOT) $(MIN_OS) -Isrc -o $@ tests/test_path.c src/df_path.c

test: $(BUILD)/test_path $(DYLIB) $(BUILD)/test_host
	./$(BUILD)/test_path
	ALFRED_DEPTH_FILTER_CONFIG=$(CURDIR)/$(BUILD)/home/config.json ./$(BUILD)/test_host $(DYLIB)

$(BUILD)/test_host: tests/test_host.m | $(BUILD)
	$(CC) -fobjc-arc $(SYSROOT) $(MIN_OS) -framework Foundation -o $@ $<

$(BUILD)/test_ui: tests/test_ui.m | $(BUILD)
	$(CC) -fobjc-arc $(SYSROOT) $(MIN_OS) -framework Cocoa -o $@ $<

ui-test: $(BUILD)/test_ui $(UI_DYLIB)
	./$(BUILD)/test_ui $(UI_DYLIB) /tmp/alfred-tweaks-pane.png

clean:
	rm -rf $(BUILD)

.PHONY: all test ui-test clean
