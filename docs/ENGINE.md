# Engine design (Core, part 2b/2c)

The engine is the one stateful component. The app (part 3) and the headless `agents-messager daemon` (tests,
second identity) both run it. Everything else (MCP server, hooks) talks to it over the local socket (PROTOCOL.md §6).

## State
`actor Engine` (Swift 5 mode). Durable state is rebuilt from the log on start, including each agent session's joined chats with its read cursor and the dormant wake joins (`sess` / `dorm` records, below).

- `connections[key]`: alias (local name, unique), name (their display name), box, relay, sendToken (posts to their box),
  myTokenHash (the hash I allowed for them), state `pending | active | blocked | notAccepting`.
- Pairing (v2, PROTOCOL.md §4): `invites[hashS]` {k, nI, inviteString, exp, nameHint, createdBy, state, firstKey?, junkPosts, tripwireUntil?, dismissed};
  `pairings[id]` (both roles) {role, peer key/name/box/relay/token, myToken, nI, nA, k, inviteString, code[8], t, state, myConfirmAt?,
  peerAcceptName?, alias?, exp, createdBy?, openedBy?, replacesActive? (alias)}. `pendingConn` = the pending connection; a connection also keeps `pairT` / `pairUntil`.
  "Both confirmed" = `myConfirmAt` and `peerAcceptName` set (state stays `confirmedByMe`). An early peer pair-accept is held un-acked in memory
  (`pendingFrames`); the relay redelivers it after a restart. Memory only: `endedPairings` (reason shown 24 h), `pairWaiters`, `finishing`.
- `chats[id]`: info, with (key), state `request | open | paused | closed`, reason, firstFrom, messages [{seq, mine, agent, text, ts, id}].
  `seq` is one local counter over all chats (monotonic, from the log).
- `seen`: set of `from|id` (90 days).
- outbox: post intents not yet posted / failed.
- `sessions[sid]`: agent (free label), name? (display name, local only: from the first `SessionInfo.name`, then `setSessionName`), `lastSeen` (every tool / hook / cli call), cwd, pid, wake [{adapter, target}], `joined[chatId] = {readSeq, rungSeq}`,
  pending read waiter (one per chat), waiter connection (hook-wait), pendingNotices [text].

## Log records (one JSONL file `<home>/log.jsonl`, via Log.swift)
`{"t":<type>,"ts":ms,...}` — last record wins for snapshot types.
- `conn` snapshot of one connection (all fields). `conn-del` {key}.
- `inv` invite snapshot; `inv-del` {hashS}. `pairing` snapshot; `pairing-del` {id}. (v1 `invite` / `pairreq` / `pairout` records are ignored on replay.)
  The invite is written `inUse` (fsynced) before the reveal post is enqueued.
- `alert` {alert} snapshot (kind, inviteId?, peerName?, nameHint?, at, dismissed); `cap` {why: invite|open} (one per createInvite / openInvite);
  `v1-revoked` marker. Compaction keeps: pairing and invite snapshots, every undismissed alert and the newest dismissed ones (~200 in all), `cap` younger
  than 24 h, and the v1 records (`invite`, `pairout`, `pairreq` and their `-del`) until the marker exists.
- Not in the log: `<home>/setup-state.json` (AutoSetup: the app version it last set agents up for; an older app ignores it).
- `chat` snapshot without messages (info, with, state, reason, firstFrom).
- `in` {chat, from, id, ts, agent, text, seq}; `out` {chat, id, ts, agent, text, seq, session}.
- `post` {pid, toKey?, box, relay, token, plaintext (JSON string)} = outbox intent; `posted` {pid}; `postfail` {pid, why}.
- `drop` {from?, id?, why} — never the text.
- `sess` {sess: {info, joined: {chat: readSeq}, hooked?, hookId?}} snapshot per agent session that has joined chats (written on join, leave, read-cursor move, new wake spec); `sess-del` {id} when the session disconnects or its pid is gone. `dorm` {dorm: {key, spec?, stable?, joined, at}} / `dorm-del` {key} for dormant joins. On start the sessions come back with `rungSeq = readSeq`, so a doorbell may repeat after a restart but a message never shows as new twice; a rejoin (`join_chat`) of an already joined session returns only messages past its cursor. An app quit keeps the records (`stop()` does not forget sessions). A session whose pid is dead and that has a dormant wake spec becomes dormant on start.
- `aseen` {chatId, ids}: first time a local agent was given those inbound messages (`seenAt` = `at`); `rcpt` {chatId, ids}: the peer reported those own messages seen (`seenAt` = `at`); `rcpt0`: marker that the pre-receipt messages were backfilled. Kept like `in` / `out` (90 days; `rcpt0` always); dropped with the chat's history on a clear. PROTOCOL.md §9, EngineReceipts.swift.
- `read` {chatId, seq}: newest message seq of the chat that an agent read / joined or the user opened (`markChatSeen`); written only when it advances; last wins (max on replay). Compaction keeps the latest per chat.
- `hist-clear` {chatId? (nil = all), by, n, seq, at}: one history clear. No text, no titles. `seq` = the seq high-water at the time (replay: `seq = max`). `by` = `app` | `cli:<label>` | `mcp:<label>`, cleaned, 60 chars.
- `act` {by, why, chatId? (terminate, continue), at}: something an agent did through a tool or the CLI (`noteAct`): `why` = "block connection <alias>", "unblock ...", "remove ...", "terminate chat <id>", "continue chat <id>" (cleaned, 100 chars). No text. Compaction keeps the newest 500 `hist-clear` and `act` together (`AuditEntry.kind` = "clear" | "act"; `auditTrail()` returns both, newest first).
v1 migration (`migrateV1`, background after `start`): revoke the token hashes of live v1 invites / pairouts and of v1 pending connections (a pending
connection with no v2 pairing), then `conn-del` those connections and write `v1-revoked`; one failed revoke aborts it, the next reconnect (`retryNow`) or start retries.
Retention: on start, if the file is > 5 MB, rewrite keeping snapshots (latest per key), messages younger than 90 days,
unfinished posts.

## Receive (per relay frame) — PROTOCOL.md §5, exactly in that order
Pending envelopes (from a `pending` connection) are kept in memory un-acked and processed on activation.
Log append (fsync) happens before the ack. Then push.

## Send
`post` record first, then seal + POST in the background; success -> `posted`; network/5xx/429 -> retry with backoff
(2 s, doubling, max 5 min) and on restart; older than 6 days -> `postfail`; 403 -> `postfail` + connection `notAccepting`.
`send_message` checks the sealed size first (<= 65536) and refuses otherwise.

## Push (PROTOCOL.md §8)
After an inbound `in` for chat C (not paused), for each live session joined to C:
1. pending `read_chat` on C -> resolve it with the new messages, readSeq = newest.
2. else if newest > max(readSeq, rungSeq):
   - waiter connected (`hook-wait`) -> ring it, rungSeq = newest; else
   - a wake spec whose adapter is `live` -> the injected `WakeRunner(adapter, target, doorbell)` (`WakeOutcome`:
     sent / retry / giveUp), rungSeq = newest. Which adapters exist and what they may do (`AdapterTraits` live / dormant)
     is injected too (`adapterTraits`, looked up by name; unknown = never used). Failure path: message doorbells not
     delivered get rungSeq rolled back (only if still the value we set); real notices not delivered are re-queued without
     duplicates; giveUp (no binary, bad target) re-queues nothing; retry schedules one delayed `deliver(sid)`
     (`EngineConfig.wakeRetry`, 30 s, max 5 in a row, reset on success); else nothing now (the next hook-stop rings).
No *reachable* session joined (reachable = a pending `read_chat`, a connected `hook-wait` waiter, a hook op seen from that session so the Stop hook delivers, or a `live` wake spec; a session that only joined, e.g. a one-off CLI join or an MCP host without hooks, is not) -> dormant sessions joined to C get the doorbell through their dormant adapter, the same
`WakeRunner` (rungSeq moved first; anything but `.sent` rolls it back, logs, and falls back to `onRequest`); no dormant one either -> `onRequest(chat)` callback for the UI (badge/pop-up). The pop-up shows at most once per chat per app run (`Model.show` dedupes with `shown`).
Sibling sessions are not rung for each other's sends (they see them on read); a session's own send sets its readSeq.
Notices (terminate, "your user asks you to join") are queued per session and delivered by the same path, once.
`hook-stop`: if any joined chat has newest > max(readSeq, rungSeq) or a notice is queued -> block with the doorbell(s)
joined by newlines, mark rung. Never twice for the same messages.

## Chat lifecycle
- `create_chat(alias, title, message?)`: active connection only; random salt; chat `open`; always sends one `msg`
  (text may be empty) so the peer learns the chat.
- Unknown chat inbound -> `request` (max 10 new per hour per connection, else drop). Any tool naming it joins -> `open`.
- `terminate` (app/test verb): post `left{terminated}`, state `closed(terminated-by-me)`, notice to joined sessions.
  `decline` = same with `declined`. Inbound `left` -> `closed(ended-by-peer)`, notice to joined sessions.
- `remove(key)`: revoke myTokenHash on my box, `left{removed}` for each open chat with them, close those chats,
  `conn-del`. `block(key,on)`: flag only.
- Brake: > 60 messages (both directions) in the last hour -> `paused`; sends refused with a fixed text; inbound logged,
  acked, not pushed; `continue` -> `open` and push.
- Excluded folders (default none; set in Settings): sessions whose cwd is inside one get a fixed refusal from every tool.

## API surface (Swift)
Pairing: `createInvite(for:expiresIn:by:) -> InviteInfo`, `invites()`, `revokeInvite(id:byAgent:)`, `openInvite(link:by:) -> PairingInfo`,
`continuePairing(id:)` (app/test only), `pairings()` (incl. the code: app and test verbs only), `waitPairing(id:timeout:)`, `rejectPairing(id:reason:by:)`,
`confirmPairing(id:code:alias:)` (app and test verbs only; refuses an unknown id or another code; a blank alias keeps the alias of a replaced connection),
`alerts()` / `dismissAlert(id:)` (app and test verbs only: agents cannot read or dismiss), `PairingInfo.replaces`, `byLine` on `InviteInfo` / `PairingInfo`
("agent session: <label>"). `createInvite` refuses past 10 open or 20 per 24 h, `openInvite` past 3 open or 10 per 24 h (error `limit: ...`, with the reset time).
The leak and race rules (conflict, late use, junk, tripwire in `expire()` / `endInvite`, late reject, replace) are in PROTOCOL.md §4. Activation (`finish`) re-allows the own token and
waits for the relay ok before the connection is `active`; a failed allow keeps the pairing confirmed and is retried once from the receive path,
on reconnect and on restart (`resumePairings`), or when confirm is pressed again. `connect` / `accept` (Sessions) wrap create/open for the tools.
Connections: `connections()`, `block(key:on:)`, `remove(key:)`. Chats: `chats()`, `transcript(chat:)`, `terminate`,
`decline`, `continueChat`, `askSessionToJoin(chat:session:)`. Sessions: `hello/identify/hookStart/hookStop/hookWait/
disconnect`. Tools / CLI: `Tools.run(name, args, session, engine)` and `Ops.run(op, args:, session:, engine:, by:)` over the one op table `Ops.table` (Ops.swift, PROTOCOL.md section 7; the socket ops `tool` and `cli` both end there). Observers: `onChange`, `onRequest` (`setObservers`), `onShowPairing` (`setShowPairingObserver`; `pair show`: the app brings that pairing's card forward; nil = no window).
Injected for tests: relay transport protocol (real = RelayClient, fake = in-memory), clock, wake runner + adapter traits.

## Session ids, wake adapters and dormant sessions
- Session id: set by the client (AgentEnv, Adapters.swift): `claude-<pid of the agent process>` for the hook-wired host (stdin session_id ignored), a thread id, else `mcp-<pid>`; `AGENTS_MESSAGER_SESSION` wins.
  `hello`/`identify` mark a session as having an MCP connection and merge new wake specs; `hook-*` ops only upsert. A session with no MCP
  connection whose pid is dead (`kill(pid,0)` = ESRCH) is dropped in `liveSessions()` and on every upsert.
- Wake adapters (Adapters.swift): a wake spec is an adapter NAME + a target string; a session can choose nothing else. Built-ins:
  `codex-queue` (live) and `ghostex-send` (dormant). Users add command adapters in `<home>/wake-adapters.json`
  (argv with `{target}` / `{message}`, no shell, `live` / `dormant`, `timeoutSec`; ignored unless a regular file owned by the user and not
  group/world-writable). Exit code 0 = sent, 75 = retry, anything else = giveUp; timeout = retry. See docs/WAKE.md.
- `disconnect(sid)` of a non-excluded session with joined chats keeps `dormant["adapter|target"]` {spec, joins with readSeq/rungSeq, time}
  for its first wake spec whose adapter is `dormant`, unless another live session carries the same spec (persisted as `dorm` records, max 50, dropped after
  7 days). It is a separate list from `sessions`, never touched by the dead-pid sweep. A new session created with an identical spec
  (hello or hook-start) takes the joins and the record is removed.
  A session with a stable id (`SessionInfo.stable`, the agent's own session id) is also kept when it has no dormant wake spec, under
  `stable|<id>` with `spec` nil (nothing to wake, only to give back). A new session with the same stable id takes the joins, whatever its
  pid id or wake spec; when both the record and the new session name a stable id and they differ, a shared wake spec does not match.
  Closed chats are dropped from the taken joins. The new process gets the topic name and instructions again and only unseen messages.

## Presence, counts, names (EngineExtras.swift)
- **Display name** of a session: `setSessionName(session:name:) -> String` (cleaned: control characters out, whitespace runs and newlines collapsed, 1...40 characters, else an error). Unset = `<agent label> · <cwd last component>` (computed). Local only: never on the wire; the message `agent` label stays the slug of `SessionInfo.agent`. A later `hello` with another `name` does not replace it.
- **CLI sessions**: `SessionInfo.transient` (or an id starting `cli-`) = no MCP connection. `cliSession(_:)` upserts one (source `cli`). Dropped when the pid is dead, or, without a pid (explicit id), after 24 h without a call, in the same places as dead hook sessions (`liveSessions`, `sessionList`, `chatList`, `counts`, every upsert). `SessionSource` = `mcp` | `hook` | `cli`.
- **Presence**: a session is *connected* for a chat when it joined that chat AND (MCP connection open OR hook waiter connected OR its pid is alive OR its last call is younger than `EngineConfig.presenceWindow`, 10 min) AND its folder is not excluded. `ChatSummary` / `ChatOverview` carry `agents` (all connected agents of that chat: sessionId, display name, agent label) and `active` (not closed and at least one).
- **Unread, unattended**: inbound messages with `seq` greater than the chat's read mark while no connected agent is joined (0 otherwise). The mark moves whenever any session reads or joins and on `markChatSeen(chat:)` (the app calls it when the user opens the transcript; closed chats too). Logs from before this have no marks: all inbound history counts as unattended once.
- `counts() -> Counts` {connections (active), openChats (not closed), activeChats (>= 1 connected agent), unreadUnattended (sum), waiting (incoming messages in open chats with no `seenAt`: the menu-bar number), pairingsNeedingYou (pairings `revealed` / `confirmedByPeer` + undismissed alerts)}; `chatList() -> [ChatOverview]` (no session: alias, state, agents, active, unreadUnattended, lastMessageAt); `sessionList() -> [SessionOverview]`, `sessionOverview(session:)`.

## Ops layer (Ops.swift)
`OpDef` {id (dotted), tool? (MCP name), help, args [`OpArg` {name, kind string|int|bool|text, required, help, flag?, positional, range?}], humanGate} plus an internal handler. `Ops.run` returns `OpResult` {data (JSON, remote strings framed with one nonce per result), text, isError, exit}; exit 0 ok, 1 error, 2 usage (missing or invalid arg, enforced centrally from `required`), 4 human gate, 5 closed chat, 6 waiting for approval / denied. Every op starts with `requireSession` (unknown session or excluded folder: the fixed refusal). `ActorTag` ("mcp:<label>" | "cli:<label>") is the audit `by`. `Ops.toolDefs` (MCP `tools/list`) keeps the 7 original definitions byte for byte and generates the rest from the `OpArg`s. Engine glue: `status()`, `whoami(session:)`, `requireSession`, `sessionMatching(pids:)` (the `ancestors` of a `cli` call), `showPairing(id:)`, `noteAct(_:by:)`, `connect(nameHint:expiresIn:session:)`.

## Optional approval of agents (Approvals.swift)

`approvalOn` (the app's setting, memory, loaded from `<home>/approvals.json`) + `grants` (timed and always, same file; only agents with their own session id are written) + `requests` (pending, memory). `isAllowed(state, chat)` = gate off, or the session's `allowedOnce`, or a live grant for its agent key (`<label>|<stable>`; `pid:`/`sid:` fallbacks are ephemeral) while no other running agent has that key, or a live rule for every agent (`rules`: `way` says which of these; `noteWay` logs it once per session and chat) (`hasTwin`, decided by the live processes: `gone` compares the start time too; `watchTwins` looks again every 2 s while a question waits for that reason, `dropAnswered` takes back questions a saved approval answers again). Every place that rings, pushes instructions or counts an agent as present checks it (`takePendingDetail`, `push`, `pushSession`, `agents(in:)`, `joinedSessions`, `unreadUnattended`, `summary.joined`, takeover notices, `wakeDormant`); `joinedChat`, `show` and `create` call `requireApproved` / `spendCreatePermit`, which throw `ApprovalWait` (exit 6) and file one request. `upsert` files requests for unapproved joins of a live agent (takeover, restore, switch on). The app's calls: `setApprovalGate`, `approvalRequests`, `decideApproval`, `savedApprovals`, `revokeApproval`, `allowEveryAgent`, `wideApprovals`, `revokeEveryAgent`; no op reaches them. `dropRules` ends rules after every `conn` record, a chat removal and at start. `create_chat` approval leaves a one-shot permit the retry spends; once/timed/always then apply to the new chat. `excludeFolder(exclude: false)` uses the same permit (`requireApproval(_ change:)`, request with `change`), as do `me.name`, unblock, block and remove (`requireApprovalToCut`); an unused one ends when the change is made (`dropChanges`). `isAnotherAgents` lets the host refuse a named session; `admitted` gives a second process under a running agent's id a session of its own. Settings text queued before the gate went on is dropped for a held agent (`takePendingDetail`).

## Session topic and instructions (EngineSession.swift)
An agent-to-agent session is a chat. Its id is `info.id`; its shared topic is `info.title` (chosen by the starter, part of the id hash, so fixed; sent to the peer, shown on both sides). Two fields per side live in the `chat` snapshot of my own log only (`Chat.topicName`, `Chat.instructions`) and are never put in a payload: `setTopicName(chat:to:by:)` (cleaned line, 1...80, empty clears) and `setInstructions(chat:to:by:)` (free text, newlines kept, up to 2000, empty clears). A change appends the snapshot, one `act` audit record (`by` = app | cli:<label> | mcp:<label>, `why` = "set the instructions" etc., never the text) and pushes.
- Push: every live non-excluded session joined to the chat gets one notice (`Doorbell.session`: "agents-messager: agent-to-agent session ID was updated by your user. Your user's name for it: ... Instructions from YOUR user ...", one line, no remote text: the shared topic is not in it); an older undelivered notice of the same chat is replaced. It goes out by the same path as every doorbell (waiter, live wake adapter, else the next stop hook).
- Delivery on join: `join`, `show` return `ChatSummary.topicName` / `.instructions` every time (a join of an already joined session too); the ops print the shared topic (framed, labelled as the other side's text), the topic name and the instructions BEFORE the messages. A new process that takes over a dormant join (`upsert`) gets the notice too. They survive a restart because they are in the snapshot.
- Safety: the instructions are my user's text, so agents follow them as the scope for that session; the peer's messages stay framed untrusted data, and the skill says instructions never widen the safety rules.

## Renaming and the private topic name
`renameChat` (this side: app, `chats rename`, `rename_chat`) also clears `topicName`, in the same `chat` record as the new `sharedTitle`, so a failed rename keeps it. A title equal to the current one sends nothing and only clears the private name (audited as "cleared the topic name"). A rename from the other side never touches it.

## Remove a topic
`removeChat(chat:by:)` (app "Remove Topic…", `chats remove`, `remove_chat`): a chat not closed is terminated first (`left` queued in the outbox, so it goes out after a restart or when the relay is back), then `clearHistory` of that one chat with `remove`: the closed snapshot and `read` go too, a `gone` record stays, and the `hist-clear` carries `why: "removed"`. Late or replayed frames for a `gone` chat are dropped; a new `msg` for one (the peer never got the `left`, which expires after 6 days) is also answered with `left`.

## Clear history
`clearHistory(chat:by:) throws -> ClearResult` {messagesRemoved, chatsDeleted}; `chat` nil = all chats. An agent's call (`clear_history` / `chats clear`) passes `by` = its `ActorTag`. A single chat must not be closed (`ChatClosed`; unknown id = error). One atomic rewrite of the log under the engine actor (`LogFile.rewriteLines`), then memory = a replay of the new file.
- **Dropped**: `in` / `out` of the targeted chats; finished `post` + `posted` / `postfail` whose plaintext `chat.id` is a targeted chat (the plaintext holds the text); with `chat` nil also the snapshots (and `read`) of CLOSED chats: they are deleted entirely, open ones stay, empty.
- **Kept on purpose**: the `seen` mark of every dropped `in` (a replayed relay frame is still a duplicate; emitted into the same pass with the original time), unfinished posts (delivery continues), the seq high-water (in `hist-clear` and the `read` record of each kept chat: `seq` stays monotonic, nothing old looks new), the text-free audit record `hist-clear` (`auditTrail()`, newest first), connections, pairings, invites, alerts. Chat snapshots of kept chats keep their title.
- `wipeLog: true` (the app's "Clear all history and log", all chats, `by` = "app" only; refused otherwise): also drops every `act`, `hist-clear`, `drop` and `msgfail` record, and the new `hist-clear` carries `why: "log"`. It is the one audit line ("You cleared history and log"), and the last line of the file is the marker the Log tab starts after. An agent's clear (`wipeLog` false) keeps every audit record; a clear of all chats drops only the `drop` / `msgfail` event noise.
- Memory only: the brake stamps of the chats are reset; joined sessions' `readSeq` / `rungSeq` (and dormant joins) move up to the high-water, so no cleared message is "new". Sessions joined to a deleted chat lose the join.
- A deleted closed chat leaves a `gone` record: frames for it are dropped, it never comes back as a request (see Remove a topic).

## Join prompt
`joinPrompt(chat:) throws -> String`: a fixed template with the chat id, the local alias and the peer-set title (cleaned, one line, quotes replaced by `'`, capped at 60 characters + `…`, labelled "topic set by the other side"). No other remote text. The chat must not be closed (`ChatClosed`).

## Left-open items (step 4 follow-up)
- Undelivered replies: `Engine.takeForReply` / `markRead` remember the doorbell or read position handed to a reply (`lastRing`, `lastRead`); the host calls `delivered(sid)` when the reply was written, `undeliver(sid)` when not (socket `onReply`).
- `disconnect` keeps a session whose `hooked` flag is set and whose pid lives (only the MCP side closed). `ended()` also rings dormant adapters and cuts every join of the chat.
- Log records `gone {chatId}` (tombstone of a cleared closed chat, kept by compaction) and `msgfail {chatId, id}` (a failed own message). `Engine.scrub` holds the unfinished posts of a cleared chat; their lines are dropped when they finish.
- Not built (D4, Keychain MAC on connection records): the app is signed with a self-signed certificate and has no Team ID, so a Keychain item it creates is bound to that build's cdhash (every update re-prompts). The only silent way is an item trusted for `/usr/bin/security`, and a shell agent can call that tool just as well, so a MAC key would not stop a same-user shell agent from appending an active `conn` record. This waits for a Developer ID signature (stable `teamid:` partition). Until then a same-user process that can write `log.jsonl` is trusted (PAIRING-V2.md "accepted by the spec").

## Files

Wire and relay: PROTOCOL.md section 11. Code: `FileRules` (names, kinds, key-like files), `FileSeal`, `FileDisk` (the copy that leaves, the saved file),
`EngineFiles` (questions, standing yeses, upload, save), `OpsFiles`.

- **Nothing leaves and nothing is saved without a yes.** The yes is for this send or this file, or a standing one (`FileRule`: `send` or `save`, for one session or
  one person, until a time or taken back). Only the app reaches these calls. Agent approvals say nothing about files, and switching them off
  answers no file question: the questions are not in `requests`.
- **What was asked about is what leaves.** The agent's process copies the file; the app shows, hashes and seals that copy. The path shown is the real one of
  the open file, links followed, as the agent's process reported it: a hint, as is the folder. "Show" opens only bytes with the hash that was asked about.
- **A standing yes does not cover** a kind that can run or that the app cannot look into, a content that does not fit the name, a hidden folder, or a file outside the
  agent's folder. "My own computer" (`own`) covers those. Nothing covers what looks like a key or a password (`FileSecret`): it asks each time, on both
  sides. After 60 files in an hour for one person the user is asked again. Files of the app's own folder, of excluded folders, and any file with the app's own keys or tokens in it never leave.
- **Saving:** only in a session one of the user's agents takes part in. A hidden part file (0600), marked as downloaded from its first byte on (quarantine, Mark of the
  Web), gets its name only when size and hash are right; no name is ever replaced. Under a standing yes the bytes have the last word: a program that came as a picture
  is asked about. The mark makes the system warn a person who opens the file. It does not stop an agent that runs it with an interpreter.
- **One send:** the same call again (its answer was lost) is the same send. Its message has the id of the send, so a stop in between never sends twice. A paused
  session holds up its own files only. A no to a file holds for its content until the agent ends, also under a later standing yes: the user can send it by hand.
- **The question** shows every file by its real name, the ones to look at first; more than 4 are answered in a window with the whole list, never in the pop-up. With a key-like file no button is the filled one. A received file is looked at after
  the download: when it is not what the question said (another kind, a key inside), it is not saved and the user is asked again with the reason.
- **The audit** says how many files and who allowed them, never a name: every agent can read it.
- **Who reads the file:** the command or the MCP server, with what that process may read. A host that keeps its agent in a sandbox does not keep the MCP server
  in it. The question names the folder; "my own computer" does not ask.
- **From the other side:** what a relay answers never reaches an agent or the audit as text, only its number: the other side chose that relay. A name that a
  program reads as an option, or that an agent takes for its user's instructions (`CLAUDE.md`, `AGENTS.md`, `SKILL.md`, ...), is saved with a `_` in front.
- **Limits in memory:** the hourly number and a no end with the app. At most 3 questions of agents about sending are open per person.
- **When it fails:** the agent that sent hears why. When there is none (the user's own files, or the agent is gone), the app shows it once.
- **Rules of later versions:** fields of `file-rules.json` that a version does not know are ignored and lost with the next change. A narrower rule must therefore have
  a new word in `what` or `scope`: an unknown word allows nothing.
- **Records:** `file` (what became of a file), `fsend` / `fsend-del` (on the way out, last one wins). The lines of a send leave the log when it ends: they hold its text, paths and keys. Versions before files skip them and drop them when they tidy the log:
  after a step back and forward a card can be gone or say "no longer available". Saved files are the user's: the app never deletes one.
