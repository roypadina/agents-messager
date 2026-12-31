#!/usr/bin/env bash
# Builds build/AgentsMessager.app (universal, signed). RELEASE=1 also writes dist/AgentsMessager.zip and prints its SHA-256.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="AgentsMessager"
BUNDLE_ID="com.padina.agentsmessager"
APP_DIR="$ROOT_DIR/build/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
RELEASE="${RELEASE:-}"
# Sparkle compares the build number, never the version string: an integer above the last release's (0.1.2 shipped "0.1.2", i.e. 0).
BUILD_NUMBER=16

cd "$ROOT_DIR"
VERSION="$(sed -n 's/^public let agentsMessagerVersion = "\(.*\)"$/\1/p' Sources/AgentsMessagerCore/Encoding.swift)"
[[ -n "$VERSION" ]] || { echo "version not found in Encoding.swift" >&2; exit 1; }

BUILD_ARGS=(-c release --arch arm64 --arch x86_64)
# Release builds must not embed the build machine's home path.
[[ -n "$RELEASE" ]] && BUILD_ARGS+=(-Xswiftc -file-prefix-map -Xswiftc "$PWD=.")
swift build "${BUILD_ARGS[@]}"
BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
awk '/^## \[0[.]1[.]0-dev\]/ { exit } { print }' CHANGELOG.md > "$RESOURCES_DIR/CHANGELOG.md"
cp "$BIN_DIR/$APP_NAME" "$MACOS_DIR/$APP_NAME"
# Sparkle (in-app updates): the framework SwiftPM puts next to the binary; ditto keeps its symlinks. The binary is also the
# agents-messager CLI (hooks, MCP), run through the bundle or the ~/.local/bin symlink: both find the framework through the rpath.
mkdir -p "$CONTENTS_DIR/Frameworks"
ditto "$BIN_DIR/Sparkle.framework" "$CONTENTS_DIR/Frameworks/Sparkle.framework"
cp Resources/Info.plist "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD_NUMBER" "$CONTENTS_DIR/Info.plist"
# Relay for Report a Bug + usage data: release builds only, never committed, so source builds post nowhere.
if [[ -n "${FEEDBACK_ENDPOINT:-}" ]]; then
    case "$FEEDBACK_ENDPOINT" in https://*) ;; *) echo "FEEDBACK_ENDPOINT must start with https://" >&2; exit 1;; esac
    /usr/libexec/PlistBuddy -c "Add :FeedbackEndpoint string '$FEEDBACK_ENDPOINT'" "$CONTENTS_DIR/Info.plist"
fi
echo "FeedbackEndpoint: ${FEEDBACK_ENDPOINT:-none (reports open GitHub in the browser, no usage data)}"

# App icon: Icon Composer file -> Assets.car + AppIcon.icns (CFBundleIconName/File are in Info.plist).
# Absolute paths only: Xcode 27 actool resolves relative ones in its shared daemon's cwd (another build's folder).
ICON_OUT="$(mktemp -d)"
xcrun actool "$ROOT_DIR/Resources/AppIcon.icon" --compile "$ICON_OUT" --platform macosx --minimum-deployment-target 14.0 --app-icon AppIcon \
    --output-partial-info-plist "$ICON_OUT/partial.plist" --output-format human-readable-text >/dev/null
cp "$ICON_OUT/Assets.car" "$ICON_OUT/AppIcon.icns" "$RESOURCES_DIR/"
rm -rf "$ICON_OUT"

# `claude plugin marketplace add <this folder>`: .claude-plugin/marketplace.json + plugin/ side by side, as in the repo root.
MARKET="$RESOURCES_DIR/claude-marketplace"
mkdir -p "$MARKET/.claude-plugin"
cp .claude-plugin/marketplace.json "$MARKET/.claude-plugin/"
ditto plugin "$MARKET/plugin"
# Agent instructions (core + per-agent skill files) for `agents-messager instructions` users and manual installs.
ditto agent-instructions "$RESOURCES_DIR/agent-instructions"

chmod +x "$MACOS_DIR/$APP_NAME"
# Strip before signing: strip invalidates a signature.
[[ -n "$RELEASE" ]] && strip -S -x "$MACOS_DIR/$APP_NAME"

# A stable identity (AGENTS_MESSAGER_SIGN_IDENTITY, a codesigning identity in your keychain) keeps grants across updates; ad-hoc otherwise.
SIGN_IDENTITY="${AGENTS_MESSAGER_SIGN_IDENTITY:-}"
SIGN_WITH="${SIGN_IDENTITY:--}"
# Inside-out: Sparkle's helpers and framework, then the app. No hardened runtime. (--deep --identifier would stamp the app's
# identifier on Sparkle's helpers.)
find "$CONTENTS_DIR" -depth \( -name '*.framework' -o -name '*.xpc' -o -name '*.app' -o -name '*.dylib' \
    -o \( -name Autoupdate -type f \) \) | while read -r nested; do
    codesign --force --preserve-metadata=identifier,entitlements,flags --sign "$SIGN_WITH" "$nested"
done
codesign --force --sign "$SIGN_WITH" --identifier "$BUNDLE_ID" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
if [[ -n "$SIGN_IDENTITY" ]]; then
    echo "signed with: $SIGN_IDENTITY"
else
    echo "stable signing identity not found: ad-hoc signed"
fi

if [[ -n "$RELEASE" ]]; then
    mkdir -p dist
    ZIP="$ROOT_DIR/dist/$APP_NAME.zip"
    rm -f "$ZIP"
    ditto -c -k --norsrc --noextattr --keepParent "$APP_DIR" "$ZIP"
    echo "SHA-256: $(shasum -a 256 "$ZIP" | awk '{print $1}')"
    echo "$ZIP"

    # Sparkle feed for this release only (uploaded next to the zip; the app reads the latest release's appcast.xml).
    # Written only with the key whose public half the app ships; any other key makes a feed every copy refuses.
    SPARKLE=.build/artifacts/sparkle/Sparkle/bin
    if [[ "$("$SPARKLE/generate_keys" -p 2>/dev/null || true)" == "$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "$CONTENTS_DIR/Info.plist")" ]]; then
        FEED_DIR=$(mktemp -d)
        cp "$ZIP" "$FEED_DIR/"
        awk -v v="## [$VERSION]" 'index($0, v) == 1 { f=1 } /^\[[^]]+\]:/ { exit } f' "$RESOURCES_DIR/CHANGELOG.md" > "$FEED_DIR/$APP_NAME.md"
        rm -f "$ROOT_DIR/dist/appcast.xml"  # generate_appcast merges into an existing file
        "$SPARKLE/generate_appcast" --embed-release-notes \
            --download-url-prefix "https://github.com/roypadina/agents-messager/releases/download/v$VERSION/" \
            -o "$ROOT_DIR/dist/appcast.xml" "$FEED_DIR"
        rm -rf "$FEED_DIR"
        echo "$ROOT_DIR/dist/appcast.xml"
    else
        echo "Sparkle signing key (matching SUPublicEDKey) not in the keychain: no appcast.xml"
        # A signed release without appcast.xml would 404 the feed (releases/latest/download) for every installed copy.
        [[ -z "${AGENTS_MESSAGER_SIGN_IDENTITY:-}" ]] || exit 1
    fi
fi

echo "$APP_DIR"
