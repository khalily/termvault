SHELL := /bin/bash
ROOT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
CORE_DIR := $(ROOT_DIR)/core
APP_DIR := $(ROOT_DIR)/app
BUILD_DIR := $(ROOT_DIR)/build

.PHONY: all build build-core build-app test test-core test-app install clean

all: build

build: build-core build-app

build-core:
	@mkdir -p "$(BUILD_DIR)" "$(CORE_DIR)/bin"
	cd "$(CORE_DIR)" && go build -o "$(CORE_DIR)/bin/vaultcore" ./cmd/vaultcore
	cd "$(CORE_DIR)" && go build -o "$(CORE_DIR)/bin/tv" ./cmd/tv
	cp "$(CORE_DIR)/bin/tv" "$(BUILD_DIR)/tv"

build-app: build-core
	bash "$(ROOT_DIR)/scripts/package-app.sh"

test: test-core test-app

test-core:
	cd "$(CORE_DIR)" && go test -race -v ./...

test-app:
	cd "$(APP_DIR)" && swift test

install: build
	bash "$(ROOT_DIR)/scripts/install.sh"

clean:
	rm -rf "$(BUILD_DIR)" "$(CORE_DIR)/bin" "$(APP_DIR)/.build"
