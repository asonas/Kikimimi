#!/usr/bin/env bash
# Render production timeline views with isolated fixtures at 2x.
# Usage: SWIFT_BUILD_FLAGS=--disable-sandbox scripts/render-timeline.sh [output-dir]
# TIMELINE_STATES and TIMELINE_WIDTHS accept comma-separated filters. Checks may exit 1.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/build/timeline}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
python3 "$root/scripts/render-timeline/prepare.py" "$root"
work="$root/build/render-timeline-work"
swift build --package-path "$work/pkg" --product RenderTimeline ${SWIFT_BUILD_FLAGS:-}
bin="$(swift build --package-path "$work/pkg" --show-bin-path ${SWIFT_BUILD_FLAGS:-})"
app="$work/RenderTimeline.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
command cp "$root/scripts/render-timeline/Info.plist" "$app/Contents/Info.plist"
xcrun actool "$root/App/Assets.xcassets" --compile "$app/Contents/Resources" --platform macosx --minimum-deployment-target 15.0 --output-partial-info-plist "$work/partial.plist" > "$work/actool.log" 2>&1
# SwiftPM records the deployment target as the SDK, which makes AppKit draw its older look and title bar.
vtool -set-build-version macos 15.0 "$(xcrun --sdk macosx --show-sdk-version)" -replace -output "$app/Contents/MacOS/RenderTimeline" "$bin/RenderTimeline"
codesign --force --sign - "$app/Contents/MacOS/RenderTimeline"
"$app/Contents/MacOS/RenderTimeline" "$out"
