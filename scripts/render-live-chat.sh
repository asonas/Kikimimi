#!/usr/bin/env bash
# Renders the live-chat column (App/Chat/LiveChatColumn.swift) to PNGs so it can be looked at without building the app:
# the column alone, 421 x 680, in each state it has (empty, waiting for the agent, thinking, tool calls, a streamed answer,
# a kept memo, a failure, a stopped answer, a queued input, asking for consent, no agent, a long conversation), and the
# widened window with the column beside a stand-in for the recording column, in light and dark at 2x. Exits 1 if the list
# does not open at its newest turn, follow a growing answer, stay where the user scrolled it to, or go to a new input, or
# if drawing or the composer's key-event checks fail. The scrolling checks are skipped, and say so, while the display
# is asleep or the screen is locked.
#
#   scripts/render-live-chat.sh <output-dir>
#
# How: RecorderCore and RecorderSummary are built with SwiftPM; the asset catalog is compiled with actool into a
# throwaway .app, because Color("Kikimimi/...") looks its colours up in Bundle.main; the harness and the views are
# compiled with swiftc against those and run from inside the .app. Windows are drawn by AppKit (a ScrollView and a
# TextField cannot be drawn by ImageRenderer).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:?usage: scripts/render-live-chat.sh <output-dir>}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
# swift test and actool need Xcode, not the Command Line Tools. Respect a toolchain the caller already chose.
if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" != *.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
cd "$root"

swift build --package-path core --target RecorderCore --target RecorderSummary
bin="$(swift build --package-path core --show-bin-path)"
# SwiftPM's native build system leaves the objects under <Target>.build; the Xcode one links them into one file.
objects=()
for target in RecorderCore RecorderSummary; do
  if [[ -f "$bin/$target.o" ]]; then
    objects+=("$bin/$target.o")
  else
    while IFS= read -r object; do objects+=("$object"); done < <(find "$bin/$target.build" -name '*.o')
  fi
done

work="$(mktemp -d "${TMPDIR:-/tmp}/render-live-chat.XXXXXX")"
trap 'command rm -rf "$work"' EXIT
app="$work/render-live-chat.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
command cp scripts/render-live-chat/Info.plist "$app/Contents/Info.plist"

xcrun actool App/Assets.xcassets \
  --compile "$app/Contents/Resources" \
  --platform macosx \
  --minimum-deployment-target 15.0 \
  --output-partial-info-plist "$work/partial.plist" >"$work/actool.log" 2>&1 || { cat "$work/actool.log" >&2; exit 1; }

swiftc -swift-version 6 -target arm64-apple-macos15.0 -I "$bin" -I "$bin/Modules" \
  -o "$app/Contents/MacOS/render-live-chat" \
  scripts/render-live-chat/main.swift App/Chat/LiveChatColumn.swift App/Chat/AgentPrimitives.swift \
  App/Main/StreamingText.swift App/Main/MarkdownLinesView.swift App/Design/StatusIndicator.swift \
  App/Design/KikimimiButtons.swift App/Design/KikimimiTheme.swift "${objects[@]}"

"$app/Contents/MacOS/render-live-chat" "$out"
