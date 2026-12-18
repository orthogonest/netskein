.PHONY: help build _building clean _cleaning test _testing test-linux build-apple build-watchos coverage _prepare-cov docs docs-preview docs-preview-testing

# --- Colors ---

GREEN := \033[0;32m
CYAN := \033[0;36m
YELLOW := \033[1;33m
RED := \033[0;31m
RESET := \033[0m

# --- Help ---

## Display this help menu with descriptions of each command
help:
	@echo "$(YELLOW)NetSkein Makefile Commands:$(RESET)"
	@awk '/^[a-zA-Z\-_0-9\s]+:/ { \
		helpMessage = match(lastLine, /^## (.*)/); \
		if (helpMessage) { \
			helpCommand = substr($$1, 0, index($$1, ":")-1); \
			helpMessage = substr(lastLine, RSTART + 3, RLENGTH); \
			printf "  $(GREEN)%-20s$(RESET) %s\n", helpCommand, helpMessage; \
		} \
	} \
	{ lastLine = $$0 }' $(MAKEFILE_LIST)
	@echo ""

# --- Build ---

## Build the Swift package using Debug configuration
build:
	@clear
	@$(MAKE) _building

_building:
	@echo "$(CYAN)>>> Building Swift Package in Debug Configuration...$(RESET)"
	@swift build

# --- Clean ---

## Clean the Swift package build artifacts (Derived Data)
clean:
	@clear
	@$(MAKE) _cleaning

_cleaning:
	@echo "$(YELLOW)>>> Cleaning Swift Package Derived Data...$(RESET)"
	@swift package clean
	@echo "$(GREEN)>>> Success Cleaning Swift Package Derived Data...$(RESET)"

# --- Test ---

## Run all Tests in Release configuration
test: 
	@clear
	@$(MAKE) _testing

_testing:
	@echo "$(CYAN)>>> Running All Tests...$(RESET)"
	@swift test

_testing-cov:
	@echo "$(CYAN)>>> Running All Tests with Code Coverage...$(RESET)"
	@swift test --enable-code-coverage

# --- Linux ---

LINUX_SWIFT ?= 6.2

## Run all Tests on Linux in Docker (LINUX_SWIFT=6.2 by default)
test-linux:
	@echo "$(CYAN)>>> Running All Tests on Linux with Swift $(LINUX_SWIFT)...$(RESET)"
	@docker run --rm \
	  -v "$(CURDIR)":/src:ro \
	  -v netskein-linux-build-$(LINUX_SWIFT):/work/.build \
	  swift:$(LINUX_SWIFT) bash -c '\
	    find /work -mindepth 1 -maxdepth 1 ! -name .build -exec rm -rf {} + && \
	    cd /src && tar --exclude=./.build --exclude=./Examples/.build --exclude=./.git -cf - . | (cd /work && tar -xf -) && \
	    cd /work && swift test --parallel'

# --- watchOS ---

## Build for watchOS devices (arm64 and 32-bit arm64_32); tests do not run on watchOS
build-watchos:
	@echo "$(CYAN)>>> Building for watchOS...$(RESET)"
	@xcodebuild build \
	  -scheme NetSkein \
	  -destination 'generic/platform=watchOS' \
	  -derivedDataPath .build/watchos \
	  -quiet
	@echo "$(GREEN)>>> Success Building for watchOS$(RESET)"

## Build for iOS, tvOS, watchOS and visionOS devices, as CI does; tests run on macOS only
build-apple:
	@for platform in iOS tvOS watchOS visionOS; do \
	  echo "$(CYAN)>>> Building for $$platform...$(RESET)"; \
	  xcodebuild build \
	    -scheme NetSkein \
	    -destination "generic/platform=$$platform" \
	    -derivedDataPath ".build/apple-$$platform" \
	    -quiet || exit 1; \
	done
	@echo "$(GREEN)>>> Success Building for Apple platforms$(RESET)"

# --- Coverage ---

COV_BINARY   := .build/out/Products/Debug/NetSkeinTests.xctest/Contents/MacOS/NetSkeinTests
COV_PROFILE  := .build/out/Products/Debug/codecov/default.profdata
COV_OUT_DIR  := .build/coverage-report

## Generate HTML code coverage report
coverage: 
	@clear
	@$(MAKE) _prepare-cov
	@$(MAKE) _testing-cov
	@echo "$(CYAN)>>> Generating Coverage Report...$(RESET)"
	@xcrun llvm-cov show \
	  $(COV_BINARY) \
	  -instr-profile=$(COV_PROFILE) \
	  -format=html -output-dir=$(COV_OUT_DIR) \
	  Sources
	@echo "$(GREEN)>>> Report generated at: $(COV_OUT_DIR)/index.html$(RESET)"

## Generate terminal-based summary code coverage report
cov:
	@$(MAKE) _testing-cov
	@./Scripts/check-coverage.sh

_prepare-cov:
	@mkdir -p $(COV_OUT_DIR)

# --- Documentation ---

## Build the DocC documentation and fail on warnings
docs:
	@echo "$(CYAN)>>> Building Documentation...$(RESET)"
	@./Scripts/build-docs.sh

## Preview the NetSkein documentation in the browser, rebuilding on changes
docs-preview:
	@./Scripts/build-docs.sh --preview NetSkein

## Preview the NetSkeinTesting documentation in the browser, rebuilding on changes
docs-preview-testing:
	@./Scripts/build-docs.sh --preview NetSkeinTesting
