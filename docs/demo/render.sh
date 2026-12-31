#!/bin/bash
# Regenerates the Agents Messager demo: builds the app's real engine, the test relay (in memory) and the app's real views, drives two
# invented people through them, renders every frame offscreen and encodes. No window is shown, nothing is clicked or captured, no relay or
# app network is used (the first run clones the pinned PadinaDesignSystem), and the installed app and its data are never touched.
# One command: ./render.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
APP="${APP_SRC:-$HERE/../..}"
GIF="${GIF:-$HERE/../demo.gif}"
BUILD="${BUILD:-${TMPDIR:-/tmp}/agents-messager-demo}"   # never inside the repo (hundreds of MB of frames)
mkdir -p "$BUILD"
SWIFTC=(swiftc -swift-version 5 -parse-as-library -suppress-warnings -I "$BUILD" -L "$BUILD")
lib() { local name="$1"; shift; "${SWIFTC[@]}" -O -enable-testing -emit-library -static -module-name "$name" -emit-module -emit-module-path "$BUILD/$name.swiftmodule" -o "$BUILD/lib$name.a" "$@"; }

# The look: PadinaDesignSystem at the version Package.swift pins.
PDS="$BUILD/PadinaDesignSystem"; PDS_VERSION=0.1.9
PDS_COMMIT="$(awk '/"identity" : "padinadesignsystem"/{f=1} f&&/"revision"/{gsub(/[",]/,"",$3); print $3; exit}' "$APP/Package.resolved")"
[ -d "$PDS" ] || git clone -q --depth 1 --branch "$PDS_VERSION" https://github.com/roypadina/PadinaDesignSystem "$PDS"
[ "$(git -C "$PDS" rev-parse HEAD)" = "$PDS_COMMIT" ] || { echo "PadinaDesignSystem is not the pinned commit" >&2; exit 1; }
"$PDS/Scripts/build-module.sh" "$BUILD" "$(uname -m)-apple-macos14"

lib AgentsMessagerCore "$APP"/Sources/AgentsMessagerCore/*.swift
lib AgentsMessagerTestSupport "$APP"/Tests/AgentsMessagerTestSupport/*.swift
# Every app view and model file; the three left out start the app or need Sparkle.
FILES=(); for f in "$APP"/Sources/AgentsMessager/*.swift; do case "${f##*/}" in main.swift|AgentsMessagerApp.swift|Updates.swift|UpdateChoice.swift|UpdateNotice.swift|UpdateNoticePanel.swift) ;; *) FILES+=("$f") ;; esac; done
lib MessagerApp "${FILES[@]}" "$HERE/stubs.swift"
"${SWIFTC[@]}" -O -lMessagerApp -lAgentsMessagerTestSupport -lAgentsMessagerCore -lPadinaDesignSystem -o "$BUILD/demo" "$HERE/DemoKit.swift" "$HERE/scene.swift"

rm -rf "$BUILD/frames"
APP_ICON="$APP/docs/AppIcon-1024.png" "$BUILD/demo" "$BUILD/frames" 30 -AppleLocale en_US -AppleLanguages "(en)"
POSTER=${POSTER:-185}   # the menu-bar panel with the agent waiting for approval
"$HERE/encode.sh" "$BUILD/frames" "$GIF" "${MP4:-}" "${WEBP:-}" "${POSTER:-}"
rm -rf "$BUILD/frames"
