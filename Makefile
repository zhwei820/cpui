EXAMPLE ?= gallery
EXAMPLES := $(basename $(notdir $(wildcard crates/cpui/examples/*.rs)))
PUBLISHED := -p cpui-icons -p cpui-render -p cpui -p cpui-notify -p cpui-desktop

# i18n is gated by required-features in crates/cpui/Cargo.toml.
FEATURES_i18n := --features i18n

.PHONY: help example example-debug examples web fmt fmt-check clippy test check doc ios android

help: ## list the targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-14s %s\n", $$1, $$2}'

example: ## run an example, release build: make example [EXAMPLE=hello]
	cargo run --release -p cpui --example $(EXAMPLE) $(FEATURES_$(EXAMPLE))

example-debug: ## run an example, debug build: make example-debug [EXAMPLE=hello]
	cargo run -p cpui --example $(EXAMPLE) $(FEATURES_$(EXAMPLE))

examples: ## list the examples
	@echo $(EXAMPLES) | tr ' ' '\n'

web: ## build an example for the browser into target/web/<example>/ and serve it on :8000
	scripts/web.sh $(EXAMPLE)
	python3 -m http.server -d target/web/$(EXAMPLE) 8000

fmt: ## format the workspace
	cargo fmt --all

fmt-check: ## check formatting, as CI does
	cargo fmt --all --check

clippy: ## Clippy on every target and feature, as CI does
	cargo clippy --workspace --all-targets --all-features

test: ## all tests and features, as CI does
	cargo test --workspace --all-features

check: ## pre-commit checks (scripts/check.sh)
	scripts/check.sh

doc: ## API docs of the published crates, opened in the browser
	cargo doc --no-deps --all-features $(PUBLISHED) --open

ios: ## gallery on the booted iOS simulator (scripts/ios-sim.sh)
	scripts/ios-sim.sh

android: ## gallery on a running Android emulator or device (scripts/android.sh)
	scripts/android.sh
