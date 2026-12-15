#!/usr/bin/env bash
# Regenerates docs/CLI.md from the op table and the help text (CLIHelp.swift). The CLITests doc-sync test fails when it is stale.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
swift build --product AgentsMessager >&2
# with arguments the executable is the CLI (it never opens the app)
"$(swift build --product AgentsMessager --show-bin-path)/AgentsMessager" help --markdown > docs/CLI.md
