#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc Shared/*.swift Tests/main.swift -o build/power-tests
build/power-tests
