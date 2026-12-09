#!/bin/zsh
# Builds and runs the Performance Guard mechanism self-test (spawns and kills its own `yes` processes).
set -e
cd "$(dirname "$0")/.."
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
out=$(mktemp -d)/guard-selftest
swiftc -O -swift-version 5 -sdk $SDK -target arm64-apple-macos14 \
  Sources/MacMaster/Features/Guard/GuardThrottle.swift scripts/guard-selftest/main.swift -o $out
$out
