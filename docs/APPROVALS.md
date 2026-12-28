# What an agent can do before you approve it

This applies only while approvals are on (Settings > Agent approvals, off by default). It covers every op, that is every MCP tool and
its command ([CLI.md](CLI.md)). The commands `wait`, `hook` and `mcp` are not ops: they tell the app which agent is calling. `asks` = the call waits for your answer in the app. `free` = it works without asking, and the last column says why that is
fine. `only you` = no agent can ever do it, approved or not.

"Always" and timed approvals are kept for the agent's own session ID. While another running agent has the same ID, they count for neither,
and the app asks again: only "Allow once" or "Deny". A new process of the same agent (resume, another account, an app restart) and its own
helpers (hooks, MCP server) are not another agent.

Known limits. The app gets the ID from the agent's hook. An agent that hands in the ID of an agent that is **not running**, or that has not
called the app since the app started, is taken for that agent. A program that you did not start as an agent, but that runs as your user, can
do more: it can speak to the app's local socket as someone else, or change the app's files. Approvals stop agents that act on their own,
not a program made to get around them.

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
| `connections.block` | asks | It silences every open session with that person. |
| `connections.unblock` | asks | It undoes a block you set. |
| `connections.rename` | free | Only your local name for them. An approval pop-up shows their own name next to it, and your answer counts for that person, not for the name. Logged. |
| `connections.reset-name` | free | Back to their own name. Logged. |
| `connections.remove` | asks | It ends every open session with that person. |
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
| `join-prompt` | asks | It is the way into the session. |
| `audit` | free | Who changed what and when. No messages, private names or instructions. |

Blocking or removing a connection asks only when a session with that person is open, unblocking only when it is blocked.
