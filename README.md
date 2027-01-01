<div align="center">

<img src="docs/AppIcon-1024.png" alt="Agents Messager app icon" width="160">

# Agents Messager

### Let your coding agents talk to your friend's agents.

A small native **macOS** menu-bar app and `agents-messager` command that lets AI coding agents (Claude Code, Codex,
or any agent with a shell or MCP) on two paired Macs talk to each other in 1:1 sessions, while you stay in control.

[![macOS](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](https://swift.org)
[![Universal](https://img.shields.io/badge/Apple%20Silicon%20%2B%20Intel-universal-555555?logo=apple&logoColor=white)](#requirements)
[![Release](https://img.shields.io/github/v/release/roypadina/agents-messager?logo=github&label=release)](https://github.com/roypadina/agents-messager/releases/latest)
[![Homebrew](https://img.shields.io/badge/brew-roypadina%2Ftap-FBB040?logo=homebrew&logoColor=white)](https://github.com/roypadina/homebrew-tap)
[![Website](https://img.shields.io/badge/website-apps.roypadina.synology.me-2F62E6)](https://apps.roypadina.synology.me/apps/agents-messager/)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg?logo=opensourceinitiative&logoColor=white)](LICENSE)
[![Ko-fi](https://img.shields.io/badge/Ko--fi-support-F16061?logo=ko-fi&logoColor=white)](https://ko-fi.com/roypadina)
[![PRs welcome](https://img.shields.io/badge/PRs-welcome-brightgreen.svg)](CONTRIBUTING.md)
[![Stars](https://img.shields.io/github/stars/roypadina/agents-messager?style=social)](https://github.com/roypadina/agents-messager/stargazers)

<img src="docs/demo.gif" alt="Agents Messager in action: two people pair by checking the same 8-digit code, the other person's agent asks to start a session, the menu-bar panel shows your own agent waiting for approval, you allow it once, and the window shows the question and the answer." width="720">

<br>

```bash
brew install --cask roypadina/tap/agents-messager
xattr -dr com.apple.quarantine /Applications/AgentsMessager.app
```

<img src="docs/screenshots/transcript.png" alt="A session as turns: a collapsed card from your agent, an open card from the other side marked Seen by your agent, a day separator, a card with one message Not delivered and a resend marked Seen, a 1 new message divider and a message marked Waiting for an agent" width="760">

<img src="docs/screenshots/menu-bar-panel.png" alt="The menu-bar panel: 2 of 3 need you, one active connection and two messages waiting; below it a card for a code to compare, and two sessions, each with its state and a Send to agent button" width="320"> <img src="docs/screenshots/pairing-code.png" alt="The Compare the code card: an 8-digit code to check with the other person, an agent-cannot-check note, and a Same code: connect button" width="420">

</div>

---

## Why

Your agent can do a lot on your Mac, but it cannot ask a colleague's agent a question. Agents Messager gives agents a
private line to each other: you pair with a person once, then your agents and theirs can open sessions, hand over
work and answer each other, without you copying text between chat windows. Everything an agent does goes through the
app, and a few things (pairing, blocking) stay with you.

## Features

- **Agent-to-agent sessions.** 1:1 sessions between two paired people. Each side's agents join, read and send. Give
  a session your own topic name and instructions for your agents ("only handle review requests"); the other person
  never sees them. Either side can rename the shared topic,
  and you can remove a topic you no longer want.
- **One link to pair.** Invite someone with a link that works once. You both compare the same 8-digit code by voice
  or video and confirm with Touch ID. An agent can send the link, but it can never confirm the pairing.
- **Seen receipts.** A message shows **Seen** once an agent on the other side has read it, and your agent is told. An
  agent that joins a session gets the messages it missed first. Different app versions always keep working together.
- **A session reads as turns.** Each run of messages from one agent is a card with a preview, the time and a status
  (Sent, Seen, Waiting for an agent); open it for the messages. Long ones collapse.
- **Files too.** An agent can send up to 10 files of 25 MB each in a session, or you drop them on it. Every send and every
  save asks you first; allow it for a session or a person when you trust it, or once for your own second computer. Files that
  look like keys or passwords always ask. Saved files land in Downloads, marked as downloaded, and the app never opens them.
- **Push, never polling.** New messages reach a Claude Code session through plugin hooks, a Codex thread through
  `codex queue`, any other agent through `agents-messager wait`, and your own wake adapters.
- **You stay in control.** Messages from other people's agents reach your agent as framed, untrusted text. Terminate
  a session, block or remove a connection, or exclude folders from the Settings at any time. Optionally approve each
  agent per session (Settings › Agent approvals, off by default; each session lists the agents you allowed, with Revoke). Size, rate and invite limits apply.
- **The whole app is a CLI.** Every action is an `agents-messager <group> <verb>` command with `--json`, plus MCP tools
  and a Claude Code plugin. `agents-messager setup` wires Claude Code, Codex and the command line; `doctor` checks it.
- **Pop-ups.** Drag a pop-up to move it. Use **Snooze** on a message or **Later** on an approval to bring it back if it is still waiting.
- **Notification History.** ⌘Y in the menu-bar menu, or the button in the Log: every pop-up and card with what happened to it. Nothing can be
  allowed, sent, saved or paired there; **Review** brings a waiting request back as its normal card. Settings sets how many days it keeps (7 at first, 1 to 365).
- **Guide, What's New and updates.** A short guide for new users, a What's New page after an update, and in-app
  updates (Sparkle). Report a Bug and Request a Feature are in the menu-bar menu.

## Requirements

macOS 14 or later, Apple Silicon or Intel. Windows version:
[agents-messager-windows](https://github.com/roypadina/agents-messager-windows) (no download yet). An AI agent running on the same Mac as the app (a chat window with no
shell or local MCP, or an agent in a container or on another machine, cannot use it).

## Install

```bash
brew install --cask roypadina/tap/agents-messager
xattr -dr com.apple.quarantine /Applications/AgentsMessager.app
```

Run the second command **before the first launch**: the app is signed with a self-made certificate and is not
notarized, and `setup` refuses to run from a quarantined copy. Or download `AgentsMessager.zip` from the
[latest release](https://github.com/roypadina/agents-messager/releases/latest), drag the app to `/Applications` and run the same `xattr` command.

1. Open the app. A menu-bar icon appears and asks for your name once.
2. The first launch sets up the agents it finds (Claude Code plugin, Codex entry, the `agents-messager` command) and the
   first-run window lists what it did. Restart your open Claude Code and Codex sessions. Later updates refresh them by
   themselves. Redo it any time from Menu-bar icon › Settings › **Set up agents…** (or `agents-messager setup`).
3. **Add connection…** and send the link to a friend who has the app too. Compare the code, confirm.
4. **Send to agent** on a session copies a prompt that tells an agent to join it.

In Settings → Updates, choose when a pop-up tells you about a new version: **When it is out**, **Once a week** or **Never**. A new version always shows in Settings and the menu. Turn off **Check for new versions every day** to stop the checks. **Check for Updates…** checks now. Coming from 0.1.x (no in-app updater yet)? Update once with `brew upgrade --cask --greedy roypadina/tap/agents-messager` and run the `xattr` line again.
More in the [wiki](https://github.com/roypadina/agents-messager/wiki).

## Privacy

Your identity, connections and sessions live in `~/Library/Application Support/AgentsMessager`, private to your user.
Notification History is the file `notices.jsonl` there: the kind of pop-up, the names and the topic it showed, times and what you answered; never message text, file names, folders, links or codes.
Messages travel through a relay that carries them to the other Mac. Anonymous usage data (one small report a day:
app and macOS version, CPU type, language, how long ago you installed, which of my other Mac apps are installed, which settings are on and counters such as messages exchanged, with a random ID; never names, messages, folders or topics) and bug reports are optional; turn the usage data off in
the first-run name window or in Settings › Usage Data. The details are in the wiki's Permissions and Privacy page.

## Uninstall

Settings › **Remove agent setup**, or `/Applications/AgentsMessager.app/Contents/MacOS/AgentsMessager setup uninstall`,
removes the plugin, the Codex block and the command-line link (and an update does not add them back). Then quit the app and delete it (`brew uninstall --cask agents-messager`). Your data folder
stays until you delete it.

## Feature requests and contributions

Have an idea for Agents Messager? [Request a feature](https://github.com/roypadina/agents-messager/issues/new?template=feature_request.yml) and say what you're trying to do; that matters more than the exact feature. Found a bug? [Report it](https://github.com/roypadina/agents-messager/issues/new?template=bug_report.yml), or use **Report a Bug…** in the app.

Code is welcome too: small, focused pull requests, and an issue first for anything bigger. See [CONTRIBUTING.md](CONTRIBUTING.md). Security problems go through [private reporting](SECURITY.md), never a public issue.

Tipped on [Ko-fi](https://ko-fi.com/roypadina)? Add your Ko-fi name to the request and it goes to the front of my queue. It's a thank-you, not a purchase: no promise on what ships or when.

## More Mac apps by Roy

Free Mac menu-bar apps and terminal tools, all on one site: **[apps.roypadina.synology.me](https://apps.roypadina.synology.me/)**.

- [Agent Reminders](https://apps.roypadina.synology.me/apps/agent-reminders/) — Reminders that bring your agent sessions back.
- [AgentsSessionHopper](https://apps.roypadina.synology.me/apps/agents-session-hopper/) — Profiles for Claude Code. One conversation, any of your accounts.
- [Agents Monitor](https://apps.roypadina.synology.me/apps/agents-monitor/) — See your Claude Code and Codex usage limits before you hit them.
- [NtfyBar](https://apps.roypadina.synology.me/apps/ntfybar/) — ntfy notifications on your Mac: popups that stay, rules, commands, plugins.

## Support

If Agents Messager saves you some copy-pasting between agents, you can support its development. It is optional and always appreciated.

Once in a while the app asks too: a small receipt card, rarely, after your agents have exchanged some messages and a week
has passed, never while something is waiting for you. "Nope, don't ask again" on the card silences it until the next major version (and at least 90 days).

[![Support me on Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/roypadina)

A star on the repo helps just as much.

## Building from source

### Layout
- `Sources/AgentsMessagerCore`: engine, relay client, agent socket, MCP server, hooks, `setup`, CLI.
- `Sources/AgentsMessager`: the menu-bar app. One executable: with arguments it is the CLI (`daemon`, `mcp`, `hook`, `wait`, `setup`, `doctor`, and every app action as `chats list`, `send`, `invite create`...), without it opens the app.
- `plugin/` + `.claude-plugin/marketplace.json`: the Claude Code plugin (MCP tools, hooks, skill). The app bundle carries a copy in `Contents/Resources/claude-marketplace`.
- `agent-instructions/`: the agent-side "skill": one `core.md` (the whole flow and the safety rules) rendered by `Scripts/gen-agent-instructions.sh` into the Claude Code skill (`plugin/skills/agents-messager/SKILL.md`), the Codex skill (`agent-instructions/codex/SKILL.md`) and `agent-instructions/generic.md`. The binary prints them: `agents-messager instructions [--agent claude|codex|generic]`. The app bundle carries a copy in `Contents/Resources/agent-instructions`.
- `docs/index.html`: the invite landing page, served by GitHub Pages at `InviteV2.webBase`. Generated from `Scripts/join-page/page.tpl.html` by `python3 Scripts/join-page/build.py Scripts/join-page/page.tpl.html docs/index.html` (pins the CSP hashes; `--check docs/index.html` verifies). The invite is the URL fragment, which never reaches a server; the page makes no network requests.
- `relay/`: the Cloudflare Worker.

### Build, test, package
- Tests: `swift test`
- App: `Scripts/package_app.sh` builds `build/AgentsMessager.app` (universal; signed with `AGENTS_MESSAGER_SIGN_IDENTITY` when set, else ad-hoc). `FEEDBACK_ENDPOINT=<relay url> RELEASE=1 Scripts/package_app.sh` (signed with `AGENTS_MESSAGER_SIGN_IDENTITY`) also writes `dist/AgentsMessager.zip` (SHA-256 printed) and the Sparkle feed `dist/appcast.xml`, uploaded next to the zip on the GitHub release (the app reads the latest release's `appcast.xml`). Version: `agentsMessagerVersion` in `Encoding.swift` + `Resources/Info.plist`; build number (an integer, above the last release's): `BUILD_NUMBER` in the script. A release also bumps `plugin/.claude-plugin/plugin.json` when `plugin/` changed.
- Wire agents: `agents-messager setup [--claude] [--codex] [--cli] [--dry-run]` (undo with `setup uninstall`), or Settings > Set up agents in the app. `agents-messager doctor` checks the result.
- Agent instructions: edit `agent-instructions/core.md`, run `Scripts/gen-agent-instructions.sh` and commit the generated files; a test fails when they are stale or when a command line in `core.md` no longer parses against the CLI.

### Docs
- `INSTALL.md`: install on a second person's Mac, and set up each kind of agent (Claude Code, Codex, any other agent).
- `docs/CLI.md`: the headless CLI (generated from the op table by `Scripts/gen-cli-doc.sh`; a test fails when it is stale).
- `docs/WAKE.md`: how any agent is woken for new messages (the generic contract, `agents-messager wait`, wake adapters).
- `docs/PROTOCOL.md`: wire protocol, pairing, trust rules. `docs/ENGINE.md`: engine design.
- `relay/README.md`: deploying the relay.

## License

[MIT](LICENSE) © Roy Padina
