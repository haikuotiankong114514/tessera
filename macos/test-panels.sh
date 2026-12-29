#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
if [[ -z ${TESSERA_PANEL_LIB:-} ]]; then
  "${CARGO:-cargo}" build --release -p tessera-macos
  TESSERA_PANEL_LIB="$ROOT/target/release"
fi
TEST=$(mktemp -d "${TMPDIR:-/tmp}/tessera-panels.XXXXXXXX")
trap 'rm -rf -- "$TEST"' EXIT
# Only the temporary sources use the test entry point and stand-in map.
sed -e 's/^@main struct TesseraApp/struct TesseraApp/' \
  -e 's/Treemap(store: store)/PanelTestMap(store: store)/' \
  macos/Sources/App.swift > "$TEST/App.swift"
sources=("$TEST/App.swift")
for path in macos/Sources/*.swift; do
  case "$path" in
    */App.swift) continue ;;
  esac
  sources+=("$path")
done
xcrun swiftc -parse-as-library -swift-version 5 -Onone \
  -module-cache-path "${SWIFT_MODULE_CACHE_PATH:-$TEST/cache}" \
  -import-objc-header macos/include/TesseraCore.h "${sources[@]}" macos/Tests/PanelTests.swift \
  -L "$TESSERA_PANEL_LIB" -ltessera_macos -framework Cocoa -framework SwiftUI -framework Quartz -framework WebKit \
  -framework CoreServices -framework Security -framework SystemConfiguration -liconv \
  -o "$TEST/panel-tests"
"$TEST/panel-tests"
