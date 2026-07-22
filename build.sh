#!/bin/bash
# Build UIDiffCapture.app from main.swift — no Xcode project required.
set -euo pipefail
cd "$(dirname "$0")"

APP="UIDiffCapture.app"
BIN="UIDiffCapture"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"

echo "Compiling…"
swiftc -O -o "$APP/Contents/MacOS/$BIN" main.swift -framework Cocoa

# Ad-hoc sign so macOS keeps a stable identity for the Screen Recording grant
# (otherwise every rebuild re-prompts for permission).
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "Built $PWD/$APP"
echo "Run it with:  open \"$PWD/$APP\""
