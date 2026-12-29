#!/bin/bash
# Build once, then either open TesseraMotion.app or run the same test here.
# Usage: macos/test-motion.sh [seconds [new-report-directory]] | --build-only
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
if (( $# > 2 )) || [[ $# -gt 0 && $1 != --build-only && ! $1 =~ ^[1-9][0-9]{1,3}$ ]] ||
  [[ $# -gt 0 && $1 != --build-only && $1 -gt 3600 ]] ||
  [[ $# -gt 1 && $1 == --build-only ]]; then
  echo 'Usage: macos/test-motion.sh [seconds 10-3600 [new-report-directory]] | --build-only' >&2
  exit 2
fi
if [[ $# -eq 2 && $2 != /* ]]; then set -- "$1" "$PWD/$2"; fi
cd "$ROOT"
ARCH=$(uname -m)
[[ $ARCH == arm64 || $ARCH == x86_64 ]] || exit 2
TARGET=$([[ $ARCH == arm64 ]] && echo aarch64-apple-darwin || echo x86_64-apple-darwin)
BUNDLE="$ROOT/macos/build/TesseraMotion.app"
[[ -d macos/build/web && -f target/$TARGET/release/libtessera_macos.a ]] ||
  { echo 'Run macos/build.sh first' >&2; exit 1; }
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
PLIST="$BUNDLE/Contents/Info.plist"
cp macos/Info.plist "$PLIST"
plutil -replace CFBundleIdentifier -string io.github.haikuotiankong114514.tessera.macos.motion "$PLIST"
plutil -replace CFBundleName -string TesseraMotion "$PLIST"
plutil -replace CFBundleDisplayName -string "Tessera Motion" "$PLIST"
rm -rf -- "$BUNDLE/Contents/Resources/web"
cp -R macos/build/web "$BUNDLE/Contents/Resources/"
cp app/src-tauri/icons/icon.png "$ROOT"/LICENSE-{MIT,APACHE} "$BUNDLE/Contents/Resources/"
xcrun swiftc -parse-as-library -swift-version 5 -O -D TESSERA_TEST -target "$ARCH-apple-macos14.0" \
  -import-objc-header macos/include/TesseraCore.h macos/Sources/*.swift macos/Tests/MotionTests.swift \
  -L "target/$TARGET/release" -ltessera_macos -framework Cocoa -framework SwiftUI -framework Quartz -framework WebKit \
  -framework CoreServices -framework Security -framework SystemConfiguration -liconv \
  -o "$BUNDLE/Contents/MacOS/Tessera"
codesign --force --sign - "$BUNDLE"
if [[ $# -eq 1 && $1 == --build-only ]]; then echo "$BUNDLE"; exit 0; fi
exec "$BUNDLE/Contents/MacOS/Tessera" "$@"
