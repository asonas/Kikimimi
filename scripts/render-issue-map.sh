#!/usr/bin/env bash
# Renders the in-app 論点マップ (App/Main/IssueMapView.swift) to PNGs so it can be looked at without building the app:
# whole maps of the 18-node and the ~60-node fixture, and the viewports a user sees first (the mini window's summary card,
# a larger window), in light and dark, at a few zoom levels, and the card's content and the larger window's content as
# the app draws them. Exits 1 if a card's text is taller than the card, if a fitted map is not drawn at the scale
# that shows all of it as its cards and its window change, or if the map does not scroll to the newest card
# as it should: on opening, as it grows, until the user scrolls, and on 新しい論点へ.
#
#   scripts/render-issue-map.sh <output-dir>
#
# How: RecorderCore is built with SwiftPM; the asset catalog is compiled with actool into a throwaway .app, because
# Color("Kikimimi/...") looks its colours up in Bundle.main; the harness, the view and the theme are compiled with swiftc
# against that RecorderCore and run from inside the .app.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:?usage: scripts/render-issue-map.sh <output-dir>}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
# swift test and actool need Xcode, not the Command Line Tools. Respect a toolchain the caller already chose.
if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" != *.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
cd "$root"

swift build --package-path core --target RecorderCore
bin="$(swift build --package-path core --show-bin-path)"
# SwiftPM's native build system leaves the objects under RecorderCore.build; the Xcode one links them into one file.
objects=()
if [[ -f "$bin/RecorderCore.o" ]]; then
  objects=("$bin/RecorderCore.o")
else
  while IFS= read -r object; do objects+=("$object"); done < <(find "$bin/RecorderCore.build" -name '*.o')
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/render-issue-map.XXXXXX")"
trap 'command rm -rf "$work"' EXIT
app="$work/render-issue-map.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
command cp scripts/render-issue-map/Info.plist "$app/Contents/Info.plist"

xcrun actool App/Assets.xcassets \
  --compile "$app/Contents/Resources" \
  --platform macosx \
  --minimum-deployment-target 15.0 \
  --output-partial-info-plist "$work/partial.plist" >"$work/actool.log" 2>&1 || { cat "$work/actool.log" >&2; exit 1; }

swiftc -swift-version 6 -target arm64-apple-macos15.0 -I "$bin" -I "$bin/Modules" \
  -o "$app/Contents/MacOS/render-issue-map" \
  scripts/render-issue-map/main.swift App/Main/IssueMapView.swift App/Main/LiveSummaryContent.swift \
  App/Design/KikimimiButtons.swift App/Design/KikimimiTheme.swift "${objects[@]}"

"$app/Contents/MacOS/render-issue-map" core/Tests/RecorderCoreTests/Fixtures "$out"
echo "PNGs: $out"
