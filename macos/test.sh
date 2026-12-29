#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
CARGO_BIN=${CARGO:-cargo}
if [[ ${1:-} != --list-only && ${1:-} != --local-only ]]; then
  "$CARGO_BIN" test -p tessera-core -p tessera-cli -p tessera-macos
fi
"$CARGO_BIN" build --release -p tessera-macos
mkdir -p macos/build
xcrun swiftc -parse-as-library -swift-version 5 -Onone -import-objc-header macos/include/TesseraCore.h \
  macos/Sources/BrowserPreferences.swift macos/Sources/QuickLook.swift \
  macos/Sources/Core.swift macos/Sources/ChangeMonitor.swift macos/Sources/TouchBar.swift macos/Sources/FileList.swift \
  macos/Sources/MapState.swift macos/Sources/LayoutDiagnostics.swift macos/Sources/Treemap.swift \
  macos/Tests/MapStateTests.swift macos/Tests/MapBridgeTests.swift macos/Tests/SearchTests.swift \
  macos/Tests/FileListTests.swift macos/Tests/CoreTests.swift macos/Tests/VolumeTests.swift \
  -L target/release -ltessera_macos -framework Cocoa -framework SwiftUI -framework Quartz -framework WebKit -framework CoreServices \
  -framework Security -framework SystemConfiguration -liconv -o macos/build/native-tests
if [[ ${1:-} == --list-only || ${1:-} == --local-only ]]; then exec macos/build/native-tests "$1"; fi
macos/build/native-tests
TESSERA_PANEL_LIB="$ROOT/target/release" macos/test-panels.sh
python3 -B macos/Tests/test_layout_summary.py
(cd app && npm run check && npm test)
