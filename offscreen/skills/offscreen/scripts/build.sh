#!/bin/sh
# Builds offscreen into the skill's bin/ (macOS, Xcode command-line tools).
# The binary is built under a temporary name and moved into place, so a
# daemon or recorder running the old one keeps going.
set -e
cd "$(dirname "$0")/.."
mkdir -p bin
# macOS 14 is the oldest it supports (ScreenCaptureKit's screenshot API).
swiftc -O -suppress-warnings -target "$(uname -m)-apple-macos14" scripts/src/*.swift -o bin/.offscreen.new
mv -f bin/.offscreen.new bin/offscreen
echo "built $(pwd)/bin/offscreen"
