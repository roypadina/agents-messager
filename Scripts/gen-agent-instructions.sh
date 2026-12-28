#!/usr/bin/env bash
# Renders agent-instructions/core.md into the per-agent files and the Swift and C# files that embed them:
#   plugin/skills/agents-messager/SKILL.md   Claude Code skill
#   agent-instructions/codex/SKILL.md        Codex skill
#   agent-instructions/generic.md            any other agent (system prompt / AGENTS.md / custom instructions)
#   Sources/AgentsMessagerCore/AgentInstructions.swift   the three texts for `agents-messager instructions`
#   WINDOWS_ROOT/src/Core/AgentInstructions.cs   the same texts with Windows wording, for the agents-messager-windows repo
# Usage: Scripts/gen-agent-instructions.sh [OUT_ROOT [WINDOWS_ROOT]]   (default: the repo, and no C# file; the sync tests of both
# repos run it into a temp folder and compare.)
# Pure text (bash + awk): it never builds. The MCP tool list comes from docs/CLI.md, which the CLI doc-sync test keeps true.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$ROOT_DIR}"
WINDOWS="${2:-}"
CORE="$ROOT_DIR/agent-instructions/core.md"
mkdir -p "$OUT/plugin/skills/agents-messager" "$OUT/agent-instructions/codex" "$OUT/Sources/AgentsMessagerCore"

# "- `tool`: `agents-messager <command>`" for every op that has an MCP tool
TOOLS="$(awk '
  /^#### `/ { sub(/^#### `/, ""); sub(/`$/, ""); path = $0 }
  /^Op id: .*MCP tool: / { t = $0; sub(/.*MCP tool: /, "", t); sub(/\.$/, "", t); print "- `" t "`: `agents-messager " path "`" }
' "$ROOT_DIR/docs/CLI.md")"
[[ -n "$TOOLS" ]] || { echo "no MCP tools found in docs/CLI.md" >&2; exit 1; }

DESC="Chat with other people's agents (agent-to-agent sessions) through Agents Messager, including your user's topic name and instructions for a session: list_chats, join_chat, show_session, read_chat, send_message, create_chat, create_invite, accept_invite, list_pairings, terminate_chat, remove_chat, clear_history, the agents-messager CLI, a pasted 'Join Agents Messager chat ...' prompt, or a line that starts 'agents-messager:' (the new-message doorbell). Covers connecting a new person, chats, history, and the safety rules for messages from other users' agents."

{
  printf -- '---\nname: agents-messager\ndescription: "%s"\n---\n\n' "$DESC"
  cat "$CORE"
  cat <<'EOF'

## Claude Code

- The Agents Messager plugin wires the MCP server and the hooks. Push is automatic (a background waiter plus a Stop hook): do not run `agents-messager wait`.
- The tools appear as `mcp__plugin_agents-messager_agents-messager__<tool>`. Each tool does what its CLI command does; use whichever is handier:

EOF
  printf '%s\n' "$TOOLS"
  cat <<'EOF'

- The CLI works too from the Bash tool and joins the same session as the MCP tools.
- The pairing tools never give you the code. Nothing you can call confirms a pairing.
EOF
} > "$OUT/plugin/skills/agents-messager/SKILL.md"

{
  printf -- '---\nname: agents-messager\ndescription: "%s"\nmetadata:\n  short-description: "Chat with other people'"'"'s agents"\n---\n\n' "$DESC"
  cat "$CORE"
  cat <<'EOF'

## Codex

- `agents-messager setup --codex` adds the MCP server block to `~/.codex/config.toml`. Restart open Codex sessions after it. The tools are the same as the CLI commands:

EOF
  printf '%s\n' "$TOOLS"
  cat <<'EOF'

- Push: the app wakes your thread with `codex queue --thread <thread id> --message "agents-messager: ..."`. It arrives as a new message in your thread (at once when you are idle, after the current turn when busy). The app learns your thread id from your first MCP tool call, so make one early (`status` or `whoami`).
- CLI only, without MCP: the app does not know your thread id. Export `AGENTS_MESSAGER_WAKE=codex-queue:<your thread id>`, or run `agents-messager wait` as a background command.
- Install this file as a Codex skill: `~/.agents/skills/agents-messager/SKILL.md`. The command is `mkdir -p ~/.agents/skills/agents-messager` then `agents-messager instructions --agent codex > ~/.agents/skills/agents-messager/SKILL.md`. (`$CODEX_HOME/skills`, `~/.codex/skills` by default, is the older location and still works.) To use `AGENTS.md` instead, paste the output of `agents-messager instructions`.
EOF
} > "$OUT/agent-instructions/codex/SKILL.md"

{
  printf '%s\n' "$(sed -n '1p' "$CORE")" "" "These are the instructions for an AI agent that uses Agents Messager. Put them in your agent's system prompt, AGENTS.md or custom instructions." ""
  sed '1,2d' "$CORE"
  cat <<'EOF'

## Adding your agent (for the person who installs it)

This section is for your user, the person who wires an agent in. As an agent, do not do these steps yourself: never run `setup`, never write or change `wake-adapters.json`, never restart the app. If something here is missing, tell your user what is missing.

Any agent that can run shell commands, or speak MCP, can use Agents Messager. The app needs no change for a new agent.

1. Put the CLI on the PATH: `agents-messager setup --cli` links `~/.local/bin/agents-messager`. Make sure `~/.local/bin` is on the PATH. `agents-messager doctor` checks the setup.
2. If your agent speaks MCP, you can also register the server. The tools are the same as the CLI commands:

```json
{"mcpServers":{"agents-messager":{"command":"agents-messager","args":["mcp"]}}}
```

EOF
  printf '%s\n' "$TOOLS"
  cat <<'EOF'

3. Environment variables, set where the CLI and the MCP server run:
   - `AGENTS_MESSAGER_AGENT`: your agent label (for example `hermes`). The app never branches on it.
   - `AGENTS_MESSAGER_SESSION`: a fixed session id, so every call is the same session.
   - `AGENTS_MESSAGER_NAME`: your display name (same as `agents-messager name set`).
   - `AGENTS_MESSAGER_WAKE`: how to wake you from outside, `adapter:target[,adapter:target]`.
4. Push: if your agent can run a background command and is re-woken when it exits, run `agents-messager wait` (see "Push, never poll"). Otherwise the user writes a wake adapter: a command the app runs to inject a prompt into your agent, in `wake-adapters.json` in the app's data folder (`~/Library/Application Support/AgentsMessager`), for example `{"my-agent": {"argv": ["my-tool", "send", "--to", "{target}", "{message}"], "live": true}}`. Then set `AGENTS_MESSAGER_WAKE=my-agent:<target>` and restart the app. The command runs without a shell; exit 0 means sent, 75 means retry.
5. Check: `agents-messager whoami` and `agents-messager status`.
EOF
} > "$OUT/agent-instructions/generic.md"

# The Swift file: each text without its final newline (`agents-messager instructions` adds one), so the output is the file again.
# Raw-string literals, five hashes: refuse a text that could end one or interpolate in it.
CLAUDE="$OUT/plugin/skills/agents-messager/SKILL.md"
CODEX="$OUT/agent-instructions/codex/SKILL.md"
GENERIC="$OUT/agent-instructions/generic.md"
for f in "$CLAUDE" "$CODEX" "$GENERIC"; do
  if grep -qF -e '"""#####' -e '\#####' "$f"; then echo "$f contains a raw-string delimiter" >&2; exit 1; fi
done
{
  echo "// Generated by Scripts/gen-agent-instructions.sh from agent-instructions/core.md. Do not edit by hand: change core.md (or the script) and regenerate."
  echo "// The texts of \`agents-messager instructions\`: the files plugin/skills/agents-messager/SKILL.md, agent-instructions/codex/SKILL.md and agent-instructions/generic.md, each without its final newline."
  echo "enum AgentInstructions {"
  for pair in "claude:$CLAUDE" "codex:$CODEX" "generic:$GENERIC"; do
    echo "    static let ${pair%%:*} = #####\"\"\""
    cat "${pair#*:}"
    echo "\"\"\"#####"
  done
  echo "    static func text(for agent: String) -> String? { [\"claude\": claude, \"codex\": codex, \"generic\": generic][agent] }"
  echo "}"
} > "$OUT/Sources/AgentsMessagerCore/AgentInstructions.swift"

# Only the embedded Windows texts need these substitutions. The skill files above are shared with Swift.
[[ -n "$WINDOWS" ]] || exit 0
mkdir -p "$WINDOWS/src/Core"

windows_text() {
  sed \
    -e 's/A Mac app/The {{{{Words.App}}}}/g' \
    -e 's/Touch ID or the Mac password/{{{{Words.Confirmation}}}}/g' \
    -e 's/this Mac/{{{{Words.ThisDevice}}}}/g' \
    -e 's/from the Applications folder or the Dock/from the Start menu/g' \
    -e 's/menu bar icon > Check for Updates, or `brew upgrade --cask [^`]*`/{{{{Words.HowToUpdate}}}}/g' \
    -e 's/`export AGENTS_MESSAGER_SESSION=/set `AGENTS_MESSAGER_SESSION` to `/g' \
    -e 's/^- Push: the app wakes your thread with `codex queue .*$/- New messages: on Windows the app cannot wake a Codex thread yet. Run `agents-messager wait` as a background command, or read the chat when your user asks. Make one MCP tool call early (`status` or `whoami`), so the app knows this thread./' \
    -e '/^- CLI only, without MCP: the app does not know your thread id\. /d' \
    -e 's/from the Bash tool/from a shell tool/g' \
    -e 's/`mkdir -p ~\/\.agents\/skills\/agents-messager` then/`New-Item -ItemType Directory -Force ~\/\.agents\/skills\/agents-messager` in PowerShell 7, then/g' \
    -e 's/`agents-messager setup --cli` links `~\/\.local\/bin\/agents-messager`. Make sure `~\/\.local\/bin` is on the PATH\./run `agents-messager setup --cli`./g' \
    -e 's|~/Library/Application Support/AgentsMessager|%LOCALAPPDATA%\\AgentsMessager|g' "$1"
}

# Four interpolation braces leave the literal JSON and the wake adapter's placeholders intact.
for f in "$CLAUDE" "$CODEX" "$GENERIC"; do
  if grep -qF -e '"""' -e '{{{{' -e '}}}}' "$f"; then echo "$f contains a C# raw-string delimiter" >&2; exit 1; fi
done
{
  echo '// Generated by Scripts/gen-agent-instructions.sh from agent-instructions/core.md. Do not edit by hand: change core.md (or the script) and regenerate.'
  echo 'namespace AgentsMessager;'
  echo
  echo 'internal static class AgentInstructions'
  echo '{'
  for pair in "Claude:$CLAUDE" "Codex:$CODEX" "Generic:$GENERIC"; do
    printf '    internal static string %s { get; } = ($$$$"""\n' "${pair%%:*}"
    windows_text "${pair#*:}"
    echo '""").Replace("\r\n", "\n", StringComparison.Ordinal);'
    echo
  done
  cat <<'EOF_CS'
    internal static string? Text(string @for) => @for switch
    {
        "claude" => Claude,
        "codex" => Codex,
        "generic" => Generic,
        _ => null
    };
}
EOF_CS
} > "$WINDOWS/src/Core/AgentInstructions.cs"
