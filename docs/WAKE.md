# Waking an agent: the generic contract

One contract for every agent host. What an agent itself should do (instructions it can read): `agents-messager instructions` (`agent-instructions/core.md`, rendered per agent; section "Adding your agent" in the generic text).

The engine knows only: a session has an `agent` label and a list of wake specs
(`adapter` name + `target`). Everything per-agent lives in `Sources/AgentsMessagerCore/Adapters.swift`.

## 1. Stop-gate + waiter (hosts with hooks)
Any host with a stop/idle hook and a background command that re-wakes the agent when it exits can use the `hook` verbs
(PROTOCOL.md section 6, `hook-start|stop|wait`):
- start hook: `agents-messager hook start` (stores the session; prints the user's session settings once, exit 0: Claude Code's `additionalContext` JSON when stdin is its SessionStart event, plain text otherwise. They are never rung through the stop hook or the waiter).
- stop hook: `agents-messager hook stop` prints `{"decision":"block","reason":"<doorbell>"}` when a doorbell is due, else nothing.
- waiter: `agents-messager hook wait` in the background; it exits 2 with the doorbell on stderr when one is due (the host re-wakes
  the agent with it), exits 0 when replaced by a newer waiter or when its parent agent exits.
Hook input is JSON on stdin (`cwd` is read). The session id is `claude-<ppid>` unless `AGENTS_MESSAGER_SESSION` is set.

### Generic waiter without hooks: `agents-messager wait`
An agent that can run a background command and is re-woken when that command exits (but has no hook files) uses `agents-messager wait
[--session ID] [--agent LABEL] [--json]` (docs/CLI.md): it resolves the session like every CLI call, asks the app which session speaks
for that caller (so it waits as the agent's own MCP session when there is one), then blocks on `hook-wait`. A doorbell is printed on
stdout and the command exits 2; it exits 0 when a newer waiter of the same session replaced it or when the process that started it is
gone; 3 when the app is not running. Run it again after each ring. The Claude Code hooks do not use it.

CLI session identity (docs/CLI.md): `--session ID`, else `AGENTS_MESSAGER_SESSION`, else `cli-<pid>` of the stable ancestor (the process
just below the first login shell or launchd, found by walking the parent chain; no `ps`). Agent label: `--agent`, else
`AGENTS_MESSAGER_AGENT`, else the detected host, else `agent`. The CLI always sends its parent pids, so the app joins the call to the
agent's own MCP or hook session when one of them is that session's pid (that match wins over `--session` and the env id). For a stable session whatever the process tree, set
`AGENTS_MESSAGER_SESSION` once in the agent's environment (while the user approves agents, the id of a running agent works only below its own process).

## 2. Command adapters (hosts without hooks, or sleeping sessions)
`<home>/wake-adapters.json` (read when the app starts; a regular file owned by you, not group/world-writable, else ignored and logged):
```json
{"my-agent": {"argv": ["my-tool", "send", "--to", "{target}", "{message}"], "live": true, "dormant": false, "timeoutSec": 20}}
```
- name `^[a-z0-9-]{1,32}$`; target `^[A-Za-z0-9][A-Za-z0-9:._@/-]{0,199}$`. Built-in names (`codex-queue`, `ghostex-send`) cannot be replaced.
- `{target}` and `{message}` are substituted inside argv elements after the first (the tool); no shell. The tool is found on PATH, in
  `/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`, or is an absolute path. Env is HOME PATH USER LANG only.
- Exit code 0 = sent, 75 = retry (30 s later, at most 5 in a row), anything else, a missing binary or a bad target = give up (logged once);
  a timeout = retry.
- `live: true`: used to ring a running session that has no connected waiter. `dormant: true`: when a session carrying this spec
  disconnects with joined chats, a later message calls the adapter (the session's process is gone); a new session with an identical spec
  inherits the joins.

## 3. Env overrides (win over detection; set them on the MCP server and the hooks)
`AGENTS_MESSAGER_SESSION` (id, 1..200), `AGENTS_MESSAGER_AGENT` (label), `AGENTS_MESSAGER_NAME` (display name),
`AGENTS_MESSAGER_WAKE` (`adapter:target[,adapter:target]`, replaces detected specs; invalid entries skipped).

## 4. Add a new agent with no app change
1. Register `agents-messager mcp` as an MCP server in the agent, with the env above.
2. Hooks available: point start/stop/wait at `agents-messager hook ...` (section 1). No hooks: write a `wake-adapters.json` entry whose
   command injects a prompt into that agent, set `AGENTS_MESSAGER_WAKE=<name>:<target>`, restart the app.
3. Check: `agents-messager doctor`; `test sessions` (test homes) lists each session's agent label and wake specs.
