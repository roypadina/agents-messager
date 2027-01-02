# What an agent can do before you approve it

This applies only while approvals are on (Settings > Agent approvals, off by default). It covers every op, that is every MCP tool and
its command ([CLI.md](CLI.md)). The commands `wait`, `hook` and `mcp` are not ops: they tell the app which agent is calling. `asks` = the call waits for your answer in the app. `free` = it works without asking, and the last column says why that is
fine. `only you` = no agent can ever do it, approved or not.

"Always" and timed approvals are kept for the agent's own session ID, which the agent's hook or MCP server gives. While another running
agent has the same ID, they count for neither, and the app asks again: only "Allow once" or "Deny". "Running" and "another" are decided by
the process: only the same process is the same agent. A new process of an agent whose old one ended (resume, another account, an app restart)
is the same agent. When the app cannot tell, it asks.

**Every agent.** You can also allow every agent on this computer, also ones you start later: for one session, or for every session with one
person (later ones too, and starting new ones), for a time or always. Each agent may then do in those sessions what an agent you approved
may do: also change their instructions, end them and delete them. Blocking or removing the connection is a question of its own. Excluded
folders stay excluded. Such an approval ends when you take it back, when the connection is blocked, removed by either side or paired again, and
when the session is removed. It is kept for the person's key, not for a name. The log says, once per agent and session, through which approval
an agent is in.

What approvals do not stop:

- **A question that is still open when the other agent ends.** Two running agents have one ID, so the app asks. When nobody answers and the approved
  one ends, its saved approval counts again and the other one gets in without a click. A new process of the same agent looks just like that.
- **An agent that is not running, or an ID it left** (after `/clear`). Another agent can give that ID and gets its saved approvals. The same goes for an agent that has not called
  the app since the app started.
- **A program the app does not know, started by an approved agent.** It counts as the agent that started it. That is also so for an agent
  whose own Agents Messager server ended, and for one that has not called the app since the app started.
- **Several agents in one process** (threads of one host). One of them can start `agents-messager mcp` with the ID of another, and the app
  cannot tell the two apart. Their commands share one session with its own approval.
- **A session name that only commands use** (`--session`). It belongs to whoever gives it.
- **An excluded folder that an agent leaves.** The app goes by the folder the agent's hook or MCP server gives. An agent that starts its own
  server in another folder is not excluded there. It is asked like any other agent, or let in when every agent is allowed.
- **A `wait` that started while approvals were off.** With approvals off an agent can wait under the name of another. Such a wait can still
  get one notice after you switch approvals on, then it ends.
- **A `wait` in the moment the app starts again.** If the agent of that name connects just between the two requests of the other one's `wait`,
  that `wait` can get one notice.
- **A program made to get around them.** Everything runs as your user, so it can speak to the app's local socket as someone else, or change the
  app's files.

A no lasts until the agent disconnects or ends, also when it goes on with another session of its own.

**A yes counts only for the agent's session that asked.** When the agent goes on with another session of its own (`/clear`, a thread switch), or another
agent runs under its name, its open questions end without an answer and "Allow once" ends too. For the sessions it is still in, the app asks again, with the
new session ID on the card. "Every agent" does not depend on which one it is and stays. A yes for one
new session or one change that was not used yet outlives a lost connection only when surely the same session is back within a minute. A question about sending files
stays too: a yes sends those files and nothing else.

**A yes counts only for what the card showed.** The app checks again when you click. When something about the question is new since (another running
agent has the same ID, the agent's ID became known, a file turned out to be something else), nothing is allowed and the card comes back with it.
A no always counts.

Three cases ask although nothing is wrong: the same session open in two windows, on a Mac an MCP server that a shell starts and stays
above (the plugin starts it directly), and another agent host that an agent started and that passes
on the first one's session ID.

The tests of both apps read this table: an op that is missing here, or that behaves differently, fails them. A new op starts as `asks`
unless there is a good line for the last column.

| Op | Before approval | Why |
|---|---|---|
| `status` | free | Counts, versions and the names of connections whose app is out of date. No messages. |
| `whoami` | free | Only about the agent itself. |
| `name.set` | free | Only the agent's own name on this computer. The pop-up also shows its folder, and its session ID when it has one. |
| `settings.show` | free | Your name, the pop-up time and the excluded folders. Changes nothing. |
| `settings.popup` | free | How long session pop-ups stay. An approval pop-up stays until you answer. Logged. |
| `settings.exclude` | free | It only takes access away. Logged, and you can undo it in Settings. |
| `settings.include` | asks | It gives agents in that folder access again. Once per folder. |
| `me.name` | asks | Your connections see the new name. Once per name; only showing the current one is free. |
| `invite.create` | free | An invite connects nobody until you compare the code and confirm in the app. |
| `invite.list` | free | States and your notes, without the links. |
| `invite.revoke` | free | It can only stop a connection from being made. |
| `pair.accept` | free | Nobody is connected until you compare the code and confirm in the app. It tells the person who made the invite your name. |
| `pair.list` | free | States and names, never the code. |
| `pair.wait` | free | As `pair.list`. |
| `pair.reject` | free | It can only stop a connection from being made. |
| `pair.show` | free | It brings the app's window forward. You still decide there. |
| `pair.confirm` | only you | You compare the code and confirm in the app. |
| `approve` | only you | No agent can approve itself or another agent. |
| `connections.list` | free | Names and states. No messages. |
| `connections.block` | asks | It silences every open session with that person. Once per connection, also when no session is open. |
| `connections.unblock` | asks | It undoes a block you set. |
| `connections.rename` | free | Only your local name for them. An approval pop-up shows their own name next to it, and your answer counts for that person, not for the name. Logged. |
| `connections.reset-name` | free | Back to their own name. Logged. |
| `connections.remove` | asks | It ends every open session with that person. Once per connection, also when no session is open. |
| `chats.list` | free | Session IDs, shared topics and counts. Not your private names, instructions or messages. |
| `chats.create` | asks | It starts a session in your name. |
| `chats.join` | asks | It gives the messages and your instructions. |
| `chats.show` | asks | It shows your instructions and private name, also for an ended session. |
| `chats.rename` | asks | Both sides see the new topic. Only an open session can be renamed. |
| `chats.set-topic` | asks | It changes your private name, also for an ended session. |
| `chats.set-instructions` | asks | It changes what your agents are told, also for an ended session. |
| `chats.leave` | free | Only the agent itself leaves. |
| `chats.terminate` | asks | It ends the session for both sides. |
| `chats.remove` | asks | It deletes the session here, also an ended one. |
| `chats.continue` | asks | It lets a paused session go on. |
| `chats.clear` | asks | It deletes messages, also of an ended session. `--all` needs every session. |
| `send` | asks | It writes in your name. |
| `read` | asks | It gives the messages. |
| `files.send` | asks | It is in a session. After that the files themselves have a question of their own, also while approvals are off: see below. |
| `files.list` | asks | It shows names of files and where you saved them. |
| `files.cancel` | free | It only stops files this agent is sending itself. |
| `join-prompt` | asks | It is the way into the session. |
| `audit` | free | Who changed what and when. No messages, private names or instructions. |

**Files.** No approval of an agent says anything about files. Files that leave and files that arrive have switches of their own, and they ask from
the start, also while approvals are off: once, for one session or for one person, for a time or until you take it back. Files that look like
keys or passwords ask every time. No op answers such a question, and none changes these switches. As with approvals, what you allowed is kept in
files of your user (`file-rules.json`, `settings.json`, `log.jsonl`): an agent that may write any file of yours can change them, and could just as
well read your files itself. The questions stop an agent that was talked into something, not a program that attacks your account.

Blocking a connection asks only when it is not blocked yet, unblocking only when it is blocked. Removing one always asks.
