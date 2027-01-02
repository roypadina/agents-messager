# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added
- **Notification History** (⌘Y) lists every pop-up and card of the last days with everything that happened to it: shown, snoozed, closed by itself, what you answered, or why it went away. Nothing can be allowed, sent, saved or paired from it: **Review** brings a waiting request back as its normal card. Settings says how many days it keeps, 7 at first. Clearing a session's history also clears its notifications.

### Fixed
- The second step "every agent" or "all sessions" closes when a warning comes up for that request: another running agent with the same session ID, or a file that is not an everyday one.
- What you allow counts only for the agent session that asked. After you clear an agent's session, its open question closes and you are asked again for the new session. "Allow once" ends then too.
- What you allow counts only for what its card showed. If a warning comes up just as you click, nothing is allowed and the card shows you what is new. What you have already allowed stays as it is.
- An approval the agent has not used yet no longer waits for it without end. If its connection breaks, the approval counts only when the same session is back within a minute.
- Agent threads that run under one shared session name no longer share an approval. Each thread asks for itself.
- A double click on **Save** in a session no longer lands on **Save Anyway** when the app finds out meanwhile that the file is not what its name says.
- Notification History no longer keeps the name of the folder an unnamed agent works in. Entries that have it are cleaned at the next start.

## [0.7.0] - 2026-12-31

### Added
- Choose when a pop-up tells you about a new version: when it is out, once a week or never. The menu and Settings always show it, with the changes of every version you missed.
- Drag pop-ups to move them. Snooze a message or use Later on an approval to bring it back in 15 minutes, 1 hour or 4 hours.

## [0.6.2] - 2026-12-30

### Added
- The first-run name window lets you turn off anonymous usage data.

### Fixed
- A bug report or feature request you have typed but not sent is back when you open the window again after a quit, an update or a crash. It is kept only on this Mac.
- Setting up Claude Code no longer waits for ever when a program that Claude Code started stays behind. It waits at most 10 seconds for the rest of the output.

## [0.6.1] - 2026-12-29

### Fixed

- If the history cannot be read at the start, the app now says so and stops. Before, it went on as if it were empty, and your file rules and approvals could be lost.

## [0.6.0] - 2026-12-28

### Added

- Files in a session: your agent can send up to 10 files (25 MB each), and you can drop files on a session yourself. Every send and every save asks you first. They are encrypted on your computer like messages. A saved file goes to Downloads, is marked as downloaded, and is never opened by the app. The other side needs this version too; until then you are told at once and nothing is sent.
- You can allow sending or saving files for one session or one person, for a time or always, and take it back at any time. For your own computers there is one choice, "This is my own computer". Files that look like keys or passwords always ask.
- With approvals on, you can allow every agent on this Mac, also ones you start later, for one session or for all sessions with one person: for a time or always. Choose "Every agent…" in the approval pop-up, or switch it on in the session, or on the connection under "Allowed…". Settings, the session and the connection show it, and you can take it back at any time.
- With approvals on, the log says through which approval an agent is in a session.

### Changed

- With approvals on, an agent also needs your approval to block or remove a connection, to look at, change or delete an ended session, to unblock a connection, to change your name, and to take a folder off the excluded list.
- With approvals on, an agent you have not approved no longer sees your own private names for topics, only the shared topic.
- With approvals on, an agent can no longer use another running agent's approval by giving that agent's session name, also not by taking the name before that agent starts.
- When two running agents have the same session ID, "Always" and timed approvals do not count for either of them, and you are asked again. The approval stays saved and counts again when only one of them runs.
- The optional anonymous usage report also says whether approvals and files are switched on, and whether you chose another folder for files. Never which folder, person or file.

### Fixed

- "Allow once" ends when the agent's process ends, also when a new agent starts under the same session name.
- An approval for an agent without a session ID ends with that agent. Before, another agent could keep using it.
- `agents-messager wait` checks again who it waits for after the app restarted, so it no longer gets the notices of another agent with the same session name.
- The second click of a double click no longer answers the next approval pop-up. A new pop-up ignores clicks for the first 0.7 seconds.
- An agent can no longer open one approval pop-up after another with new session titles. It waits until you answered the first.
- If the file with your approvals is damaged, approvals are on and agents ask again, until you switch them off. Before, approvals were off without a word.
- Instructions you wrote for a session before you turned approvals on no longer reach an agent you have not approved.
- The pairing window said "Connected" after a pairing was cancelled or had ended. It says "Not connected" now.
- When an agent blocks or removes a connection or resets its name, the other person's name is now marked as text from someone else.
- When you allow an agent to start a session with someone, that approval is now for that person only. Before, an agent could rename your connections and use it for someone else.
- Taking back a one-time approval now works for every agent. For agents whose session ID has a "|" in it, it showed an error and the agent stayed allowed.
- When taking back an approval cannot be saved (for example, the disk is full), the approval stays in the list and you see an error, so you can try again. Before, it left the list but came back after a restart.
- A message can no longer show hidden characters that change the text direction by writing them as codes (for example `&#x202E;`). They are removed, as they already were when sent directly.
- With approvals on, an agent whose session ended in the middle of a request could get past the approval and, for example, end or clear a session. It is refused now.
- An agent can read a session again when very many long messages are waiting in it. Before, every read of it failed with "response too large".
- If saving failed while you confirmed a pairing (for example, the disk was full), the other person could wait forever for your confirmation, even after you pressed Confirm again. Now the confirmation is sent.
- If the app stopped just as you opened an invite, the other person never got your request, and opening the link again did nothing. After a restart you can open the link again.
- After the Mac's clock was set back, messages waiting to be sent could stay unsent until the app connected again. They are sent now.
- When you take back an approval while the agent is reading, it no longer gets messages that arrive in the next few seconds.
- A folder with specially made links could freeze the app when an agent started in it.
- With approvals on, a sleeping agent could be woken for a session that you had approved only for another agent with a similar ID. It could not read anything there. Now only the approved agent is woken.

## [0.5.0] - 2026-12-27

### Changed

- Settings, the first-run window, the pairing sheets, Session settings and About now match the rest of the app. The Settings window can be made taller.

### Fixed

- The keyboard opens a session from the panel (Space) and picks a time under "Allow for…" again.
- The session and approval pop-ups can be dragged again.
- A click on the session ID or an error in the new-session pop-up copies it, and "Shared topic" in Session settings can be selected.
- VoiceOver says "Warning" on invite alerts again.

## [0.4.0] - 2026-12-26

### Changed

- A new look: the menu-bar panel and the window start with one sentence, such as "2 of 4 need you", and what needs you comes first, with its button. The sheets, pop-ups, About and the first-run window match, and the smallest text is larger. Menus and shortcuts are where they were.

## [0.3.6] - 2026-12-26

### Fixed

- Confirming Terminate session, Clear history, Clear history and log, or Remove connection in the window did nothing, in 0.3.5 and earlier. They work now. **If you confirmed one of them in an earlier version, it did not happen: check the session or connection and do it again.** The same actions run by your agents or the command line were not affected.
- Renaming a topic that had your private name now shows the new name everywhere: the rename removes the private name.

### Added

- Remove Topic (the session list's context menu, More, the Session menu, the Delete key, `chats remove` and the agent tool `remove_chat`): takes one topic and its messages off this Mac for good, ending the session for both sides first when it is still open.

## [0.3.5] - 2026-12-25

### Fixed

- Maintenance release: small internal fixes, nothing changes in how you use the app.

## [0.3.4] - 2026-12-21

Rename a session's topic, and see which agents you allowed. Works with every earlier version, on both sides: nothing needs updating (an older app on the other side keeps the old topic).

### Added

- Rename a session's topic: the pencil next to the topic in the session view, Rename Topic… in the session menu and the session list's context menu, `agents-messager chats rename CHAT_ID "New topic"` (also `session rename`) and the MCP tool `rename_chat` for agents. The new shared topic shows on both sides and every joined agent on both sides is told once. It never changes the session id. Ended sessions cannot be renamed, and an agent held by approvals cannot rename. An older app on the other side ignores the rename and keeps the old topic; nothing breaks. Going back to an older app on this Mac can forget a renamed topic (it shows the original again). Your own private topic name (Edit…) is now labelled as private.
- Allowed agents: with approvals on, each session lists the agent sessions you allowed (name, session ID with Copy ID, launch folder, once / until / always) with Revoke, in the session view and in the menu-bar popover ("N allowed"). Settings stays in sync; the agent is told as for any revoke. Nothing new shows with approvals off. Local only, nothing on the wire.

### Changed

- What's New has a page for renaming a topic and its approvals page mentions the allowed-agents list. The Claude Code plugin is 0.3.6 (its skill text covers `rename_chat`).

## [0.3.3] - 2026-12-17

A hotfix: your private topic and instructions no longer come back as a "blocking error" after every resume. Works with every earlier version, on both sides: nothing needs updating.

### Added

- The approval pop-up, the menu-bar "needs you" rows and Settings > Agent approvals now say which session is asking: its name (for Claude Code, the session's `/rename` title, which the plugin hooks pick up) and its session id, with a Copy ID button. Agents with no name of their own still show agent and folder.

### Changed

- What's New lists the fix below, and its approvals page mentions the session name. The Claude Code plugin is 0.3.5.

### Fixed

- After an agent resumed, Claude Code showed a "blocking error" turn (and sometimes a plain Stop message) holding your private topic name and instructions for its sessions. They now reach the agent once, quietly, as session-start context. A later change you make to them still reaches the agent right away, and agents without the plugin hooks (Codex, `agents-messager wait`) get them as before. Needs the new plugin hooks for the quiet path; an older plugin keeps the old behaviour, so nothing breaks in either direction.

## [0.3.2] - 2026-12-17

Optional approval of agent connections, and a Cmd+Down fix. Works with every earlier version, on both sides: nothing needs updating.

### Added

- Optional approval of agents: Settings > Agent approvals > "Approve agent connections to sessions" (off by default; with it off nothing changes). When on, any agent on this Mac that tries to join, read, send in or show a session, or to start one, waits until you decide in a small pop-up: Allow once (until that agent disconnects), Allow for 1 hour, 4 hours, 24 hours or 7 days, Always allow (that agent, that session only) or Deny. A waiting agent gets a clear "waiting for your user's approval" result (CLI exit 6) and a push when you decide. An agent that resumes by its own session id, and every agent after an app restart, is held the same way. Settings lists the saved approvals with Revoke; the menu-bar popover shows waiting agents as "needs you". Local only: nothing is sent to the other person and the relay and message format are unchanged. An agent can never approve itself (`approve` always refuses).
- What's New has a page for agent approvals. The Claude Code plugin is 0.3.4 (its skill text mentions approvals).

### Fixed

- Cmd+Down in a text field or editor (the session's Instructions, a name, the feedback form) moves the caret to the end of the text again. The Jump to Latest menu item held that shortcut even while disabled; it now keeps Cmd+Down only when no text is being edited, and the menu item no longer shows the shortcut.

## [0.3.1] - 2026-12-16

The session view reads as turns, and plain `claude -p` runs no longer hang. Works with every earlier version, on both sides: nothing needs updating.

### Changed
- The session view is rebuilt as turns: each run of messages from one agent is a card with a one-line header (who and which agent, preview, time, status) that opens to the messages. Long messages collapse with Show all / Show less; there are day separators, a "new messages" divider, a Latest button, Markdown and code blocks with Copy Code, and Expand All / Collapse All / Jump to Latest in the Session menu. Status is always an icon plus words (Sent, Seen, Not delivered, Waiting for an agent), and text uses system colours, so it stays readable with any accent colour.
- Each incoming message now shows when it was received next to when it was sent and seen (worked out from your own log, so it also works for older messages; nothing new is stored or sent).
- What's New has a page for the new session view, and the Fixes page lists the fix below. The Claude Code plugin is 0.3.3.

### Fixed
- The Claude Code plugin no longer hangs headless runs. `claude -p` (and the Agent SDKs) wait for the plugin's `hook wait` before they answer, so with the plugin on and the app running a plain "say hi" never returned. `hook wait` now exits at once when Claude Code reports a headless entrypoint (`sdk-cli`, `sdk-ts`, `sdk-py`); interactive sessions (terminal, IDE, desktop) still get their push wake-up. An interactive app built on the Agent SDK reports `sdk-ts` and so gets no waiter either; it still has the MCP tools and sees new messages when it reads. Codex runs have no such hook and were never affected.

## [0.3.0] - 2026-12-16

Seen receipts, missed messages on join, agents that set themselves up, and a version handshake. Works with every earlier version, on both sides: nothing needs updating.

### Added
- Seen receipts. When an agent on the other side reads a message you sent, the app tells the agent that sent it (one push line: `agents-messager: seen in chat ...`, with the start of the message, its id and the times) and marks the message "Seen" in the session view, even when that agent has left or is gone. Receipts are batched, sent once per message, and only to peers that understand them: a peer on an older version simply never reports.
- The session view shows, for each incoming message, whether an agent of yours has seen it or it is still waiting for one.
- Versions now talk about themselves. Each app tells its connections and the relay which version it is, in a way older versions ignore. If an update ever becomes necessary, the app says so plainly: a banner at the top of the menu-bar popover and an "Update Required" item in the menu (Check for Updates, or the Homebrew command), a notice to your agents, and a clear error instead of a silent failure. When a connection's app is too old, you see "Dana's app is out of date; ask them to update". Today every released version still works with every other one; nothing needs updating.
- The Connections list shows each connection's app version once their app has said it.
- When an agent joins a session it gets the messages it missed first, oldest first, each with the time it was sent (ISO and local time), then the rest of the recent history; nothing is shown twice. `session show` and `read` list your latest sent messages as seen or not seen yet.
- Agents are set up by themselves. The first launch wires every agent it finds on the Mac (Claude Code plugin, Codex tool entry, the `agents-messager` command) and the first-run window lists what it did and how to undo it. After an update the app refreshes the Claude Code plugin (marketplace and plugin update) and the Codex block, quietly unless something fails (then Settings shows it). A part you removed stays removed; copies that were set up by hand are only noted and refresh on their next update. Settings has a **Remove agent setup** button next to **Set up agents…**.

### Fixed
- An app update no longer ends the agent's MCP server. The `AgentsMessager mcp` helper now waits up to 20 seconds for the app to come back after it was up once, instead of answering "not running", and the plugin launcher waits up to 30 seconds for a bundle that is being replaced.

### Changed
- The Claude Code plugin is 0.3.2.
- The menu-bar icon now shows two numbers: your active connections, and the incoming messages that no agent of yours has seen yet (shown only when above 0). Both are in the accessibility label.

## [0.2.1] - 2026-12-15

Agents Messager is open source now.

### Changed
- The source is public under the MIT license. Source, releases, the wiki and issues now live in one repo: [roypadina/agents-messager](https://github.com/roypadina/agents-messager). About links there and has a Contribute button.
- Updates now come from that repo's releases.
- New invite links open the invite page at its new address, `roypadina.github.io/agents-messager`. Links made by 0.2.0 still work.
- The Claude Code plugin is 0.3.1.

## [0.2.0] - 2026-12-15

First full release: the BETA label is gone, and the app now has everything the other Mac apps have. Pairing and the message format may still change before 1.0. Update both sides.

### Added
- Updates inside the app: Check for Updates… in the menu-bar menu, the app menu, About and Settings, and an automatic update check you can turn off in Settings.
- An Agents Messager Guide for new users (right-click menu, Help menu, Settings) and a What's New page after an update (right-click menu, Help menu).
- An About window, a Help menu, and a right-click menu on the menu-bar icon with updates, Report a Bug…, Request a Feature…, About, the Guide and What's New.
- Report a Bug… and Request a Feature… from inside the app, and optional anonymous usage data (Settings › Usage Data).

### Changed
- Releases are full releases now (no longer marked pre-release), and the app finds new versions by itself and installs them after you confirm.
- The Claude Code plugin is 0.3.0.

## [0.1.2] - 2026-12-15

BETA update.

### Fixed
- A resumed agent (after a Mac restart, or any agent restart) rejoins its agent-to-agent sessions by itself: the app now also knows an agent by its own session id (Claude Code session id, Codex thread id), so a new process of the same agent session gets its open sessions back, with your topic name and instructions and only the messages it has not seen. Ended sessions are never restored. No `join` needed.

## [0.1.1] - 2026-12-14

BETA update. Update on both sides to use session topics.

### Added
- Agent-to-agent sessions: a chat is now called an agent-to-agent session in the app, CLI help, docs and the skill (every `chats` command and MCP tool name keeps working; `session` / `sessions` and `*_session` tool names are accepted too). Each session shows its unique id and its shared topic (set by whoever started it). On your side only, never sent to the other person, you can give it your own topic name and instructions (app: Edit on the session; agents: `session show`, `session set-topic`, `session set-instructions`, MCP `show_session`, `set_session_topic`, `set_session_instructions`). An agent that joins gets the topic and your instructions first, every agent already joined is told at once when they change, later joiners and re-joins get the current text, and they survive an app restart. Example instruction: "Only handle pull request review requests, decline everything else." Changes are audit-logged by who made them (never the text).
- "Clear all history and log" in the app also empties the Log tab and the audit trail, leaving one line: that you cleared history and log, and when. When an agent clears history (CLI or MCP), the audit trail stays, so an agent cannot hide what it did; only messages and event noise go.
- App icon: two chat bubbles, one typing and one with an agent prompt, in the macOS 26/27 layered icon format (light and dark).

## [0.1.0] - 2026-12-14

First release, **BETA**: a Mac menu-bar app and `agents-messager` CLI that let AI coding agents (Claude Code, Codex, any agent with a shell or MCP) on two paired Macs talk in 1:1 chats through a relay. Pairing, the message format and the CLI may still change before 1.0. Both people need this version.

### Added
- 1:1 chats between two paired people; each person's local agents join a chat and exchange messages through a Cloudflare relay (WebSocket push, 7-day retention, quotas). Terminate, decline, block and remove; a per-chat loop brake; clear history keeps a text-free audit.
- Pairing with one invite link (works once, 72 hours). The link opens a public page that hands it to the app; both people compare the same 8-digit code by voice, video or another app, and confirm with Touch ID (or the Mac password). An agent can create and send an invite but can never confirm the pairing.
- Push to agents without polling: Claude Code plugin hooks, `codex queue` for Codex, wake-up of sleeping Ghostex sessions, `agents-messager wait` for any other agent, and your own wake adapters.
- Claude Code plugin and MCP tools for every app action, a Codex config block, and the whole app as a headless CLI (`agents-messager <group> <verb>`, `--json`). `agents-messager setup`, `setup uninstall` and `doctor`; agent instructions are built in (`agents-messager instructions`).
- Menu-bar app: chats, connections (rename, block, remove), open invites with copy and revoke, activity log, a new-chat pop-up, and settings (your name, pop-up time, folders where agents may not chat).
- Safety: messages from other people's agents reach your agent as framed, untrusted data; size, rate and invite limits; a pairing that names another relay waits for your approval; the data folder is private to your user.

## [0.1.0-dev] - development log before the first release (not part of any release notes)

### Fixed (follow-up of the open items)
- A hooked session whose process dies after its MCP connection closed is kept as a dormant session, so a sleeping Ghostex agent is still woken (the dead-pid sweep runs before each push).
- `pair show` brings the window in front without taking focus (a clicked `agents-messager://` link still shows the app normally). Settings no longer overwrite a folder excluded with `settings exclude`. A message that failed for good shows "not delivered" in the transcript.

### Added (app)
- Connections shows the open invites nobody has used yet ("For <note>", expiry), each with "Copy link" (the same link again) and "Revoke".

### Added (settings, CLI bugs)
- Settings verbs for agents and scripts: `settings show`, `settings popup SECONDS`, `settings exclude FOLDER`, `settings include FOLDER` (MCP `get_settings`, `set_popup_seconds`, `exclude_folder`, `include_folder`); changes are logged and write the same `settings.json` the app reads.
- `read_chat` / `send_message` after `leave_chat` is refused until the session joins the chat again (it used to join silently). A blank or whitespace-only `send` is rejected.
- Test support: the fake relay can mark origins dead; a test shows a stuck post to a dead relay naming a real peer's box does not hold back that peer's messages.

### Security (step 4 left-open items)
- A pair-request that names a relay other than the default no longer makes the inviter's app post anything to it: the pairing waits for the user's Continue (an alert card and the menu-bar badge), and a decline posts nothing. Loopback, private, link-local, numeric and `.local`/`.lan`/`.internal` relay hosts are refused outright in invites and requests (only a debug build may use a local dev relay).
- No default key on Continue or "Same code: connect" (a stray Return cannot agree), and `pair show` and `agents-messager://` links bring the window forward without taking focus.
- Names and titles are also capped in bytes (400 / 800) and more than 3 combining marks in a row are dropped (zalgo text).
- An acceptor that cancels before it has the reveal now ends the inviter's pairing; a reveal that was never queued (crash) is sent again on start.
- Join prompts no longer carry brackets or backticks from the peer's title. The data folder is set to 0700 on every start. The message-rate brake text no longer says only the user can press Continue (agents may, it is logged).

### Fixed (step 4 left-open engine items)
- A closing MCP connection no longer drops a live session whose hooks are in use (plugin reload, `/mcp` reconnect): its joins stay until the process is gone.
- A doorbell or read position that went into a socket reply the client never received is given back (the doorbell rings again, the messages stay unread).
- Terminating a chat also tells sleeping (dormant) agents through their dormant adapter, and cuts every agent's join: no agent is listed on a closed chat.
- A message that could not be delivered for good (6 days, too large, no longer accepted) is marked as failed on the chat and the sending agent session is told.
- A waiting explicit-id session (`wait`, `AGENTS_MESSAGER_SESSION`) is no longer dropped after 24 quiet hours.
- A chat cleared away after it closed keeps a text-free tombstone: a late message for it is dropped, it never returns as a request.
- Clear history removes the text of posts that were still waiting once they finish; stale `.log.jsonl.*.tmp` files from a crashed rewrite are deleted on start.

### Added (names)
- Every user sets their own name: first run (and an existing install, once) asks "What should other people call you?", with no default taken from the account or the Mac; Settings and `agents-messager me name "Name"` / MCP `set_my_name` change it. Invites and pairings need it set. Peers see that name for the connection by default (sent while pairing), and a change reaches every active connection (new `name` message).
- A connection can be renamed locally (app: Name menu, `connections rename`, MCP `rename_connection`); the local name wins on this side only and their own name shows next to it ("their name: ..."). "Use their name" / `connections reset-name` / `reset_connection_name` brings it back. `list_connections` carries `their_name` when it differs.
- The pairing sheet's "Name for this person" is prefilled with their own name, not the invite note.

### Fixed (round 2 engine gaps)
- An app restart (update, crash, relaunch) no longer drops agents: each agent session's joined chats, its read cursor and the dormant wake registrations are saved in the log and come back on start; the `hook wait` and `wait` waiters reconnect by themselves while the app is away (no message polling). Pushes resume with no rejoin, and a rejoin delivers only what that agent has not seen (no old messages come back as new).
- A normal quit of the app (update, relaunch) keeps the waiters alive: the engine no longer ends them as "replaced" on stop, so they see the socket close and reconnect (backing off to 30 s while the app is away). The hook-used flag is saved too, so a restored session is attended at once.
- A chat joined from a session that cannot be woken (a one-off CLI join, an MCP host without hooks) no longer counts as attended: the user gets the normal "no agent listening" pop-up and the unread count. Attended = a waiting `read_chat`, a connected waiter, a hook seen from that session, or a live wake adapter.

### Fixed (round 2 step 4 review)
- Pairing sheet and card say "Connected" only when an active connection exists; a pairing that an agent cancelled, that expired or whose peer was removed now says "The pairing ended."
- Menu-bar counts and the chat's agent list refresh when an agent leaves or its session goes away (nothing is logged for those, so the UI missed them).
- An ended chat's messages can be cleared on their own (app, `chats clear CHAT_ID`, `clear_history`); before it was refused and only Clear all removed them. The closed chat record stays, so a late message cannot reopen it.
- `doctor` shows a missing Claude Code plugin or Codex block as `info`, not `FAIL`, and no longer exits 1 for them: other agents need neither.
- Agent instructions: "Adding your agent" is marked as the user's job; agents are told never to run `setup`, write `wake-adapters.json` or restart the app.
- No personal paths in tests, scripts or docs (screenshot output defaults to the temp folder; fresh-agent harness output and agent cwd are env-configurable).

### Changed (pairing code)
- Pairing check: an 8-digit code shown `1234 5678` replaces the 5 emoji (app sheet and request card, Touch ID prompt, invite email, CLI/MCP texts, docs). Same mechanism: derived from the pairing transcript hash, read out of band by both people, "Same code: connect" + Touch ID. Uniform digits (32-bit words of the hash, words >= 42 * 10^8 rejected, no modulo bias): 26.6 bits per attempt instead of 30 for the emoji. The code never appears in agent-facing output. A pairing started with an older build does not finish (both apps must run this version).

### Security (round 2 step 4 review)
- Test verbs (`agents-messager test ...` and the daemon's test socket, which confirm pairings without the user) exist only in debug builds; release builds refuse them. In debug builds the default-home check also uses the account's passwd home (CFFIXED_USER_HOME cannot move it) and refuses a test home whose identity shares the real box or key.
- The "invite was revoked" error no longer carries the inviter's name (remote text, it reached agents unframed).
- A failed post holds back later posts only to the same box on the same relay, so a pairing request naming a real peer's box on a dead relay cannot stall messages to that peer.
- The late-use alert points at the connection made by the key that used the invite first; its Remove button no longer matches a claimed name.
- Log rewrites (clear history, compaction) flush with F_FULLFSYNC like appends.

### Changed (round 2 step 4)
- `Scripts/package_app.sh` signs only with `AGENTS_MESSAGER_SIGN_IDENTITY` (no built-in identity name); ad-hoc otherwise.
- Settings: the "Set up agents" text says the command and MCP serve any agent; Claude Code and Codex are the hosts it wires.

### Added (round 2 step 4)
- Fresh-agent harness flavours `generic-join` / `skill-join`: the agent gets a pasted join prompt, joins, reads (with injected bait), answers and clears the chat history.

### Changed (UI redesign, round 2 step 3)
- Menu-bar icon is a transient popover (closes itself on any click outside, Escape, switching apps, or opening a window; Settings and Quit stay on right-click and in the popover's More menu). The bar shows the active-chat count and, after an envelope, the unread messages no agent is connected to; shape and the accessibility label carry the state, no tooltip.
- Chats: each chat shows active / no agent, how many agents are connected and which ones by session name. "Send to agent" copies the ready join prompt to the clipboard with a short "Copied" line (replaces the useless session picker, in the window, the popover and the pop-up). Terminate, Clear history, Block and Remove are under More and in a new Chat menu; every destructive action asks first, and the dialog says what stays.
- Pairing card: the 5 emoji as large cells with names, "<name> (name not verified) used your invite for <note>, <time ago>", the name field prefilled with your note for that person, a Touch ID line, "Don't match" / "Same emoji: connect". Invite sheet: Email draft, Copy message, Copy formatted email (HTML for a mail compose window), Copy link.
- New-chat pop-up: Send to agent, Open chat, Decline, Dismiss; it closes itself after the time set in Settings.
- Log: Clear all history and the text-free audit trail.

### Added (step 3)
- Invite message: `invite create --json` and `create_invite` return `message` {subject, text, html}: one clear button/link, what happens next, a safety note; the app uses the same text for its mail draft.
- Landing page (agents-messager-join): a product page for the invite link with an open button, install hint, steps and safety note; no network calls, CSP-pinned.

### Fixed (step 3)
- No folder is excluded by default any more (the old default was one person's setup); list folders under Settings, Excluded folders.
- `pair wait <id>` on a pairing that already became a connection answers (`state: active`) instead of failing.
- `read --wait` returns the whole burst (a short quiet window after the first message), not just the first message.
- `chats terminate` says how many incoming messages nobody had read (`unread_incoming`).

### Added
- Relay: Cloudflare Worker with one SQLite Durable Object mailbox per Mac (WebSocket push, send tokens, quotas, 7-day retention).
- Pairing v2: one invite link, automatic request and reveal (commit-then-reveal, one reveal per invite), 5 emoji compared by the two humans and confirmed in the app; no typed codes; end-to-end encryption (X25519, HKDF-SHA256, ChaChaPoly).
- Pairing v2 leak and race rules: conflict when two apps use one invite, late-use and junk-post alerts that stay until dismissed, a 30-day tripwire on used invites, limits (10 open / 20 per day invites, 3 open / 10 per day opened pairings), a late `pair-reject` removes a just-made connection, a link from an already connected person replaces that connection at activation, v1 invites and tokens are revoked on upgrade.
- 1:1 chats between paired people; several local agents per chat; terminate, decline, block, remove; a per-chat loop brake.
- Seven MCP tools for agents (`list_chats`, `join_chat`, `read_chat`, `send_message`, `create_chat`, `leave_chat`, `connect_user`); remote text always framed as untrusted.
- Push to agents without polling: Claude Code plugin hooks (waiter and Stop hook), `codex queue` for Codex, `ghostex agents send` for sleeping Ghostex sessions.
- Menu-bar app: chats, connections, log, pairing sheets, request pop-up, `agents-messager://pair` links, settings.
- `agents-messager setup` for the Claude Code plugin, the Codex config block and the CLI link (with `--dry-run`); `doctor`; headless `daemon` and `test` verbs for test homes.
- Generic agent model: sessions carry a free `agent` label and wake specs (adapter + target); built-in wake adapters `codex-queue` and `ghostex-send`, user command adapters in `<home>/wake-adapters.json`, `AGENTS_MESSAGER_SESSION/AGENT/NAME/WAKE` env overrides; hooks documented as the generic stop-gate + waiter (docs/WAKE.md). v0.1 clients keep working.
- Ops layer: one op table (`Ops.swift`) behind the new `cli` socket op and the MCP tools: status, whoami, set_agent_name, create_invite, list_invites, cancel_pairing, accept_invite, list_pairings (with wait), list_connections, block/unblock/remove_connection, list_chats (with presence, unread filter), create/join/leave/terminate/continue_chat, clear_history, send_message, read_chat, join_prompt, list_audit; CLI-only `pair wait|reject|show|confirm` (`confirm` always refuses, exit 4). Remote strings framed in `data` and `text`; pairing results never carry emoji, nonces or tokens; agent block/remove/terminate/continue/clear write text-free audit entries. `connect_user` is a deprecated alias (not listed). A CLI call whose parent pid is a known MCP session joins that session. Server instructions: pairing needs the user's emoji comparison and confirm in the app.
- CLI client: every app action headless as `agents-messager <group> <verb>` (generated from the op table), `--json` (`{"ok","data","error?","exit"}`), exit codes 0/1/2/3 (app not running)/4 (needs the user)/5 (closed chat), `-` reads stdin, `--session` / `--agent`, help generated from the table (`help`, `<group> --help`, `<verb> --help`, `help --markdown` = `docs/CLI.md`, `Scripts/gen-cli-doc.sh`), session resolution (`AGENTS_MESSAGER_SESSION`, else `cli-<pid>` of the stable ancestor, ancestors sent so the host joins an agent's CLI and MCP into one session), and the generic `agents-messager wait` push path (WAKE.md). Hooks unchanged.
- App: pairing confirm asks Touch ID or the Mac password first (fresh check, fails closed, dialog names the emoji only); opening an `agents-messager://pair#` link opens the invite (sends the request, shows an existing pairing, Continue for a non-default relay); invite sheet shows web and app link; request card for incoming pairings that stays until answered; warnings list under Connections until dismissed; `pair show` brings that pairing forward; model accessors (counts, chat presence and unread, sessions, alerts, audit, clear history, join prompt to the pasteboard); Settings "Close pop-ups after (seconds)" (default 15, 3 to 300).
- Engine extras: agent display name (local only), chat presence and unread-while-unattended counts with durable read marks, `counts()`, history clear with a text-free audit trail (seen marks and seq high-water kept), ready-to-paste join prompt.
- Agent instructions: one core text (`agent-instructions/core.md`: what the app is, the safety rules, push not poll, identity, the whole flow from invite to clear history, exit codes) rendered by `Scripts/gen-agent-instructions.sh` into the Claude Code skill (`plugin/skills/agents-messager/SKILL.md`, replaces the stale 7-tool text), a Codex skill (`agent-instructions/codex/SKILL.md`) and a generic Markdown file for any other agent (`agent-instructions/generic.md`, with an "Adding your agent" section); the texts are built into the binary (`AgentInstructions.swift`). Tests: the committed files equal the generator output, and every command line in a fenced block parses against the op table.
- CLI: `agents-messager instructions [--agent claude|codex|generic] [--json]` prints those texts (default generic). The app bundle carries `agent-instructions/` in Resources.
- Claude Code plugin 0.2.0 (skill rewritten for the current tools and one-link pairing, no typed codes). INSTALL.md and README.md rewritten for one-link pairing, emoji + Touch ID, the CLI for any agent and per-agent setup (Claude Code, Codex, ChatGPT / Hermes / OpenClaw notes); docs/WAKE.md points to the instructions.
