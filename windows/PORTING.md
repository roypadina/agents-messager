# The C# engine: rules

The Windows app has its own engine in C# (`windows/src/Core`), next to the Swift engine of the Mac app
(`Sources/AgentsMessagerCore`). Both must behave the same: same wire, same stored files, same CLI, same MCP tools, same words.
The Swift engine is the reference. A change to one is done when the other has it, the vectors pass in both and
`Scripts/e2e-headless.sh` passes in all four pairs (Swift-Swift, Swift-C#, C#-Swift, C#-C#).

## Shape

- One C# file per Swift file, same name (`EnginePairing.swift` -> `EnginePairing.cs`), same order inside, same names in C# case
  (`noteVersion` -> `NoteVersion`). `Engine` is one `sealed partial class`. A later Swift diff then shows where the C# change goes.
- Port behaviour, not syntax. Keep the comments that say why. Do not add features, options or abstractions.
- Texts (errors, doorbells, tool results, help) are copied character for character. Only words about the machine change on
  Windows ("this Mac" -> "this PC"), through `Words`, never by hand in the middle of a file.
- `net10.0`, no Windows-only package in Core. Windows parts sit behind `OperatingSystem.IsWindows()` or in `windows/src/Platform`.
- Dependencies: the .NET library and NSec. Nothing else without asking.

## The actor

`Engine : Actor` (`Actor.cs`). The Swift engine is an `actor`; the same guarantees must hold:
- Every public method wraps its body in `On(...)`. Internal methods assume they already run on the actor.
- A Swift method without `await` stays a method without `await`. Add no new await points: between two awaits nothing else may run,
  and the order of work rests on that ("logged and flushed before anything is awaited", "flushed before the ack").
- `Task { await self?.x() }` -> `Spawn(() => X())`. Callbacks from outside (relay, timers) enter with `On`/`Spawn`.
- Await external transport operations and wake runners through `Off(() => ...)`. Their synchronous work runs off the actor.
  The continuation returns to the actor and must re-check state that may have changed while it waited.
- Keep `Task.Run` inside `Off`. Never use `ConfigureAwait(false)`, `.Result`, `.Wait()` or a lock inside actor code.
- `CheckedContinuation` -> `TaskCompletionSource` with `RunContinuationsAsynchronously`. Resume each exactly once.
- Observers (`onChange`...) are called where Swift calls them, and may not throw into the engine.

## Values

- Swift structs are copied; C# classes are shared. State and wire types are `sealed record` with `init` properties, changed with
  `with { ... }` and put back into the state, exactly where Swift assigns the changed copy. Lists inside them are `ImmutableList`.
- What leaves the actor is a snapshot, never a live collection.
- Dictionaries have no order in Swift. Where Swift sorts, sort the same way; where it does not, do not rely on an order.

## Text

- Swift `count` on a String counts characters as people see them (grapheme clusters). Limits on what we **receive** use
  `Text.Count` (graphemes, same as Swift). Limits on what we **send** cut and check by Unicode code points, which is never less,
  so an older or newer Unicode table on the other side cannot refuse it.
- `prefix(n)` cuts at grapheme borders: `Text.Prefix`. Never cut a surrogate pair.
- Compare ids, keys, tokens and hashes with `StringComparison.Ordinal`. Swift compares other strings by canonical equivalence
  ("é" typed two ways is equal): use `Text.Same` where user text is compared.
- Sort with `StringComparer.Ordinal`. Format and parse numbers and dates with the invariant culture. Lines end with `\n`, on Windows too.
- Regex: the Swift patterns are ASCII; use `\z` for the end, not `$` (`$` also matches before a final newline).

## JSON

- `System.Text.Json`, generated code only (`CoreJson : JsonSerializerContext`) or `JsonNode`. No reflection.
- Nil is left out, never `null`. Unknown fields are ignored. A line or frame that does not decode is skipped as Swift does.
- Non-Latin text is written as it is, not as `\uXXXX`: the size limit of 65,536 bytes counts bytes. Swift writes `/` as `\/`; both read both.
- Reading a string from a `JsonElement` or `JsonNode` throws `InvalidOperationException` on half a surrogate pair or bad UTF-8, and
  `GetValue<T>` on a wrong type. Input from a peer, the relay, the socket or an old log must end as "does not decode" (see
  `BrokenInputTests`). Read loose JSON only through helpers that return null.
- A missing required field, a wrong type or duplicate keys fail typed decoding. Outside JSON is limited to 512 levels.

## Crypto and secrets

- NSec only. Random bytes from `RandomNumberGenerator`. Compare secrets with `CryptographicOperations.FixedTimeEquals`.
- Never write a key, token, invite, code or message text to a log, an error or a test name.
- Atomic writes create private directories as needed. Existing app data folders are checked when opened.

## Tests

- xunit v3, `windows/tests/Core`, one file per Swift test file, same test names. A ported test keeps every assertion of the original.
  A Swift test that cannot apply is listed at the top of the file with the reason. Do not weaken a test to make it pass: say so.
- `windows/tests/Core/bin/Debug/net10.0/AgentsMessager.Core.Tests --filter-class '*WireTests'` runs one class.
- Test folders come from `TestDirs.New()` (temp folder, removed after). Never the real home, `~/.claude` or `~/.codex`: code that
  sets agents up gets a fake home folder. `Home` refuses the Mac app's folder.
- No test talks to the live relay.
