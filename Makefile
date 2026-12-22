# Command Line Tools ship Swift Testing outside the default search path.
# With full Xcode selected these flags are unnecessary and skipped.
CLT_FW := /Library/Developer/CommandLineTools/Library/Developer/Frameworks
CLT_LIB := /Library/Developer/CommandLineTools/Library/Developer/usr/lib
ifeq ($(shell xcode-select -p 2>/dev/null),/Library/Developer/CommandLineTools)
TEST_FLAGS := -Xswiftc -F$(CLT_FW) -Xlinker -F$(CLT_FW) \
	-Xlinker -rpath -Xlinker $(CLT_FW) -Xlinker -rpath -Xlinker $(CLT_LIB)
endif

VERSION ?= dev
PREFIX ?= /Applications

.PHONY: build test app install clean stats

build:
	swift build -c release

# The end-to-end tests start sshd on the main thread, which the unit tests share;
# together on a slow CI runner they starved each other past their time limits.
test:
ifeq ($(strip $(TEST_ARGS)),)
	swift test $(TEST_FLAGS) --skip IntegrationTests
	swift test $(TEST_FLAGS) --skip-build --filter IntegrationTests
else
	swift test $(TEST_FLAGS) $(TEST_ARGS)
endif

app: build
	VERSION=$(VERSION) PREVIEW="$(PREVIEW)" scripts/bundle.sh

install: app
	rm -rf "$(PREFIX)/fwd.app"
	cp -R build/fwd.app "$(PREFIX)/fwd.app"
	mkdir -p "$(HOME)/.local/bin"
	ln -sf "$(PREFIX)/fwd.app/Contents/Resources/bin/fwd" "$(HOME)/.local/bin/fwd"

stats:
	scripts/stats.sh

clean:
	rm -rf .build build
