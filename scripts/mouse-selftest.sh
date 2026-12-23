#!/bin/zsh
# Builds and runs the mouse gesture self-test. Every output is captured: nothing is posted to the system.
set -e
cd "$(dirname "$0")/.."
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
out=$(mktemp -d)/mouse-selftest
M=Sources/MacMaster/Features/Mouse
swiftc -O -swift-version 5 -sdk $SDK -target arm64-apple-macos14 \
  $M/MouseTapCore.swift $M/MouseGestures.swift $M/MouseSpaceSwipe.swift $M/MouseSpacePlan.swift $M/MouseSmoothScroller.swift \
  $M/MouseModels.swift $M/MouseStats.swift scripts/mouse-selftest/main.swift -o $out
$out
