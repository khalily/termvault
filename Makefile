SHELL := /bin/bash
ROOT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
CORE_DIR := $(ROOT_DIR)/core
APP_DIR := $(ROOT_DIR)/app
BUILD_DIR := $(ROOT_DIR)/build

.PHONY: all build build-core build-app test test-core test-app fmt lint check setup-hooks install clean

all: build

build: build-core build-app

build-core:
	@mkdir -p "$(BUILD_DIR)" "$(CORE_DIR)/bin"
	cd "$(CORE_DIR)" && go build -o "$(CORE_DIR)/bin/vaultcore" ./cmd/vaultcore
	cd "$(CORE_DIR)" && go build -o "$(CORE_DIR)/bin/tv" ./cmd/tv
	cp "$(CORE_DIR)/bin/tv" "$(BUILD_DIR)/tv"

build-app: build-core
	bash "$(ROOT_DIR)/scripts/package-app.sh"

fmt:
	gofmt -w "$(CORE_DIR)"

lint:
	bash "$(ROOT_DIR)/scripts/check-hygiene.sh"
	cd "$(CORE_DIR)" && go vet ./...

test: test-core test-app

test-core:
	cd "$(CORE_DIR)" && go test -race -v ./...

test-app:
	cd "$(APP_DIR)" && swift test

check: lint test

setup-hooks:
	@echo "[setup-hooks] 配置本地 git core.hooksPath=.githooks（注意：将优先于 .git/hooks）"
	git config --local core.hooksPath .githooks
	chmod +x .githooks/pre-commit .githooks/commit-msg

install: build
	bash "$(ROOT_DIR)/scripts/install.sh"

clean:
	rm -rf "$(BUILD_DIR)" "$(CORE_DIR)/bin" "$(APP_DIR)/.build"
