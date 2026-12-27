#!/bin/sh
# Puts the Windows claude-marketplace folder together: make-plugin.sh <folder>
# Texts come from the Mac's plugin files (one source); windows/plugin holds only what Windows does differently.
# Only files that differ are written. Nothing is removed, and plugin/bin/agents-messager.exe is the packaging step's.
set -eu
[ $# -eq 1 ] || { echo "usage: make-plugin.sh <folder>" >&2; exit 2; }
out=$1
win=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$win/.." && pwd)
version=$(sed -n 's:.*<Version>\(.*\)</Version>.*:\1:p' "$win/Directory.Build.props")
[ -n "$version" ] || { echo "make-plugin: no <Version> in Directory.Build.props" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Every word of the Mac's texts that is not true on Windows, in this one place.
windows_words() {
  sed \
    -e 's/A Mac app does the pairing/A Windows app does the pairing/g' \
    -e 's/Touch ID or the Mac password/Windows Hello or your Windows password/g' \
    -e "s/this Mac's app/this PC's app/g" \
    -e 's/this Mac/this PC/g' \
    -e 's/from the Applications folder or the Dock/from the Start menu/g' \
    -e 's/menu bar icon > Check for Updates, or `brew upgrade --cask [^`]*`/install the newest version from https:\/\/github.com\/roypadina\/agents-messager\/releases/g'
}

# put <source> <path in the output> [filter]
put() {
  mkdir -p "$(dirname "$out/$2")"
  "${3:-cat}" < "$1" > "$tmp/file"
  cmp -s "$tmp/file" "$out/$2" || cp "$tmp/file" "$out/$2"
}
versioned() { sed "s/\"version\": *\"[^\"]*\"/\"version\": \"$version\"/"; }
readme() { windows_words | sed "s/version [0-9][0-9.]*[0-9]\\./version $version./"; }

put "$repo/.claude-plugin/marketplace.json" .claude-plugin/marketplace.json versioned
put "$repo/plugin/.claude-plugin/plugin.json" plugin/.claude-plugin/plugin.json versioned
put "$repo/plugin/README.md" plugin/README.md readme
(cd "$repo/plugin" && find skills -type f ! -name '.*') > "$tmp/skills"
while IFS= read -r f; do
  put "$repo/plugin/$f" "plugin/$f" windows_words
  # A new Mac-only word in the source must get its line above, not reach a PC.
  if grep -nwE 'Mac|macOS|Touch ID|menu bar|Dock|brew|/Applications' "$out/plugin/$f" >&2; then
    echo "make-plugin: Mac-only words left in plugin/$f (add them to windows_words)" >&2; exit 1
  fi
done < "$tmp/skills"
put "$win/plugin/.mcp.json" plugin/.mcp.json
put "$win/plugin/hooks/hooks.json" plugin/hooks/hooks.json
