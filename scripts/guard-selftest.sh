#!/bin/zsh
# With --list: only prints how the guard would sort what is running now; touches nothing.
# Builds and runs the Performance Guard mechanism self-test (spawns and kills its own `yes` processes).
set -e
cd "$(dirname "$0")/.."
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
out=$(mktemp -d)/guard-selftest
swiftc -O -swift-version 5 -sdk $SDK -target arm64-apple-macos14 \
  Sources/MacMaster/Features/Guard/{GuardThrottle,GuardPolicy,GuardModels,GuardScan}.swift \
  Sources/MacMaster/Core/System/Shell.swift scripts/guard-selftest/Stubs.swift scripts/guard-selftest/main.swift -o $out
$out "$@"
