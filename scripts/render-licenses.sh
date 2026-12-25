#!/usr/bin/env bash
# Draws license documents, errors and voices help at 2x in light and dark.
# Usage: scripts/render-licenses.sh [output-directory]
# Compiles real catalog/UI sources and assets into a dedicated AppKit harness.
# In restricted environments pass SWIFTC_FLAGS=-disable-sandbox for compiler plugins.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/build/licenses}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export CLANG_MODULE_CACHE_PATH="$root/build/clang-cache"
cd "$root"
work="$root/build/render-licenses-work"
mkdir -p "$work"
app="$work/render-licenses.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
command cp scripts/render-licenses/Info.plist "$app/Contents/Info.plist"
xcrun actool App/Assets.xcassets --compile "$app/Contents/Resources" --platform macosx \
  --minimum-deployment-target 15.0 --output-partial-info-plist "$work/partial.plist" >"$work/actool.log" 2>&1
# The catalog and Track have no dependencies; compile their real sources without resolving model packages.
swiftc -swift-version 6 -emit-module -emit-library -module-name RecorderCore \
  core/Sources/RecorderCore/Licenses/LicenseCatalog.swift core/Sources/RecorderCore/Domain/Track.swift \
  -emit-module-path "$work/RecorderCore.swiftmodule" -o "$work/libRecorderCore.dylib"
swiftc ${SWIFTC_FLAGS:-} -swift-version 6 -I "$work" -L "$work" -lRecorderCore -Xlinker -rpath -Xlinker "$work" \
  scripts/render-licenses/main.swift App/LicensesWindow.swift App/Design/HelpPopover.swift \
  App/Design/Notice.swift App/Design/KikimimiTheme.swift App/Design/KikimimiButtons.swift \
  -o "$app/Contents/MacOS/render-licenses"
"$app/Contents/MacOS/render-licenses" "$root" "$out"
