# Shared test vectors

The Mac app has an engine in Swift, the Windows app one in C#, in its own repo
([agents-messager-windows](https://github.com/roypadina/agents-messager-windows), which holds this repo as a submodule). These files hold fixed inputs and what the Swift engine makes
of them. Both test suites read them, so a difference between the engines fails a test instead of a chat.

| File | What is in it |
|---|---|
| `encoding.json` | base64url, base32, chat ids as people type and see them |
| `crypto.json` | key pairs, pair keys, chat ids, sealed envelopes, envelopes that must not open, the size limit |
| `pairing.json` | invites and links, inputs that are refused and with which words, the 8-digit code, relay addresses |
| `payloads.json` | every kind of payload, the limits, what is refused and what does not decode |
| `text.json` | cleaning and framing of remote text, versions, counting and cutting characters |
| `approvals.json` | which running agents are asked again because they have the same session id; what a stored "every agent" approval allows |
| `versions.json` | the version fields of payloads this version does not know, constants both engines must share |
| `files.json` | files: cleaned names, kinds by name and bytes, what looks like a key, where a file comes from, sizes, sealed pieces |
| `csharp/wire.json` | written by the C# engine: sealed payloads, invites and codes, read by the Swift tests |

`log.json` and `stores.json` (the stored files) come later.

## Who writes and who reads

- `Tests/AgentsMessagerCoreTests/VectorTests.swift` computes every entry again and compares it with the files.
- `tests/Core/VectorTests.cs` in agents-messager-windows reads the files and checks the C# engine.
- Never edit a file by hand. After a wanted change of the Swift engine:

      AM_WRITE_VECTORS=1 swift test --filter VectorTests

  Then read the diff. Each changed line is something an older version or the other engine sees differently (`AGENTS.md`, Compatibility).
- `csharp/wire.json` comes from the C# tests, which only write it when asked. In agents-messager-windows:

      dotnet build && AM_WRITE_VECTORS=1 tests/Core/bin/Debug/net10.0/AgentsMessager.Core.Tests --filter-class '*VectorTests'

  It writes into its submodule `external/agents-messager`. Copy the file here, run `swift test --filter VectorTests`, commit it here,
  then move the pin there.
## Format

A file is an object of groups, a group is a list of entries, every entry has a `name` that is unique in its group.

- Raw bytes are hex. Text that is base64url in the protocol stays base64url. Times are milliseconds.
- `null` means the function returned nothing.
- Everything outside ASCII is written as `\uXXXX`: invisible characters and the two spellings of an accent stay visible.
- `result` is `valid`, the exact text of the error, or `does not decode`.
- `@FILL@` inside `json` stands for `fill_unit` (JSON text, already escaped) repeated `fill_times` times.
- The plaintext of an envelope is `plain_unit` repeated `plain_times` times. Sealing uses a random nonce, so an envelope is sealed
  once and kept as long as it opens to its plaintext.
- Groups that end in `_odd` hold inputs that Swift accepts only because its libraries are lenient, and that no released version
  sends. The C# engine may refuse them. It may not crash on them, and it may not read another chat id out of them.
- Keys, names and addresses are made up. The keys are derived from fixed texts and protect nothing.
