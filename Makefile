SHELL := /bin/bash
ROOT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
CORE_DIR := $(ROOT_DIR)/core
APP_DIR := $(ROOT_DIR)/app
BUILD_DIR := $(ROOT_DIR)/build
TERMVAULT_ARCH ?= $(shell uname -m)
ifeq ($(TERMVAULT_ARCH),arm64)
GOARCH := arm64
else ifeq ($(TERMVAULT_ARCH),x86_64)
GOARCH := amd64
else
$(error 不支持的 TERMVAULT_ARCH: $(TERMVAULT_ARCH)（仅支持 arm64 或 x86_64）)
endif

.PHONY: all build build-core build-app build-e2e-fixture test test-core test-app test-e2e-unit test-hooks test-scripts test-e2e-headless e2e-l2-headless e2e-l2-bg-hud e2e-l2-bg-auto e2e-l3-live e2e-l3-check e2e-preflight e2e-select-suite e2e-prepare e2e-cleanup e2e-orca-check e2e-orca-auto e2e-orca-hud e2e-orca-dryrun diag-runtime fmt lint check pre-merge pre-merge-fast pre-merge-strict setup-hooks install clean

all: build

build: build-core build-app

build-core:
	@mkdir -p "$(BUILD_DIR)" "$(CORE_DIR)/bin"
	cd "$(CORE_DIR)" && CGO_ENABLED=0 GOOS=darwin GOARCH="$(GOARCH)" go build -o "$(CORE_DIR)/bin/vaultcore" ./cmd/vaultcore
	cd "$(CORE_DIR)" && CGO_ENABLED=0 GOOS=darwin GOARCH="$(GOARCH)" go build -o "$(CORE_DIR)/bin/tv" ./cmd/tv
	codesign --force --sign - --identifier io.termvault.app.cli "$(CORE_DIR)/bin/tv"
	cp "$(CORE_DIR)/bin/tv" "$(BUILD_DIR)/tv"

build-e2e-fixture:
	@mkdir -p "$(CORE_DIR)/bin"
	cd "$(CORE_DIR)" && go build -o "$(CORE_DIR)/bin/tv-e2e-fixture" ./cmd/tv-e2e-fixture

build-app: build-core
	TERMVAULT_ARCH="$(TERMVAULT_ARCH)" bash "$(ROOT_DIR)/scripts/package-app.sh"

fmt:
	gofmt -w "$(CORE_DIR)"

lint:
	bash "$(ROOT_DIR)/scripts/check-hygiene.sh"
	cd "$(CORE_DIR)" && go vet ./...

test: test-core test-app test-e2e-unit test-hooks test-scripts

test-core:
	cd "$(CORE_DIR)" && go test -race -v ./...

test-app:
	cd "$(APP_DIR)" && swift test

test-e2e-unit:
	python3 -B -m unittest discover -s "$(ROOT_DIR)/e2e" -p "test_*.py" -v

test-hooks:
	bash "$(ROOT_DIR)/scripts/test-pre-push.sh"

test-scripts:
	bash "$(ROOT_DIR)/scripts/test-pre-merge.sh"

test-e2e-headless:
	python3 -B "$(ROOT_DIR)/e2e/harness.py" headless

e2e-l2-headless: test-e2e-headless

e2e-l2-bg-hud: e2e-orca-hud

e2e-l2-bg-auto: e2e-orca-auto

e2e-l3-live:
	bash "$(ROOT_DIR)/scripts/run-live-l3.sh"

e2e-l3-check:
	bash "$(ROOT_DIR)/scripts/run-live-l3.sh" --check-only

e2e-preflight:
	python3 -B "$(ROOT_DIR)/e2e/harness.py" preflight

e2e-select-suite:
	python3 -B "$(ROOT_DIR)/e2e/harness.py" select-suite

e2e-orca-check:
	python3 -B "$(ROOT_DIR)/e2e/orca_l3.py" check-env

e2e-orca-dryrun:
	python3 -B "$(ROOT_DIR)/e2e/orca_l3.py" run --suite auto --dry-run

e2e-orca-hud:
	python3 -B "$(ROOT_DIR)/e2e/orca_l3.py" run --suite terminal_hud --allow-locked-defer

e2e-orca-auto:
	python3 -B "$(ROOT_DIR)/e2e/orca_l3.py" run --suite auto --allow-locked-defer

e2e-prepare:
	python3 -B "$(ROOT_DIR)/e2e/harness.py" prepare

e2e-cleanup:
	@test -n "$(RUN_DIR)" || (echo "用法: make e2e-cleanup RUN_DIR=/path/to/termvault-e2e.XXXXXX" >&2; exit 2)
	python3 -B "$(ROOT_DIR)/e2e/harness.py" cleanup --run-dir "$(RUN_DIR)"

diag-runtime:
	bash "$(ROOT_DIR)/scripts/diag-runtime.sh"

check: lint test

pre-merge:
	bash "$(ROOT_DIR)/scripts/pre-merge.sh"

pre-merge-fast:
	bash "$(ROOT_DIR)/scripts/pre-merge.sh" --fast

pre-merge-strict:
	bash "$(ROOT_DIR)/scripts/pre-merge.sh" --strict

setup-hooks:
	@echo "[setup-hooks] 配置本地 git core.hooksPath=.githooks（注意：将优先于 .git/hooks）"
	git config --local core.hooksPath .githooks
	chmod +x .githooks/pre-commit .githooks/commit-msg .githooks/pre-push

install: build
	bash "$(ROOT_DIR)/scripts/install.sh"

clean:
	rm -rf "$(BUILD_DIR)" "$(CORE_DIR)/bin" "$(APP_DIR)/.build"
