#!/usr/bin/env bash
# Renders the live 論点マップ (App/Main/IssueBoardView.swift) to PNGs so it can be looked at without building the app:
# the recording window's card, which shows the topic talked about now, and the larger window, which shows every topic,
# in light and dark, for a meeting with summaries and labels, the same meeting earlier on, and two maps without them.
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
  scripts/render-issue-map/main.swift App/Main/IssueBoardView.swift App/Main/LiveSummaryContent.swift \
  App/Design/KikimimiButtons.swift App/Design/KikimimiTheme.swift "${objects[@]}"

"$app/Contents/MacOS/render-issue-map" core/Tests/RecorderCoreTests/Fixtures "$out"
echo "PNGs: $out"
