# Agents Messager: rules for contributors and coding agents

Read this before changing anything in this repo. It applies to people and to AI coding agents alike.
Layout, build and workflow: [CONTRIBUTING.md](CONTRIBUTING.md). Wire contract: [docs/PROTOCOL.md](docs/PROTOCOL.md).

## Compatibility (permanent rule)

Different versions of the app must always keep working together: an old version with a new one, in both directions.
People update at different times, and a chat always has two Macs on different versions.

This covers everything one version exchanges with another or with its own past:
- peer payloads (the sealed frames between two apps, `docs/PROTOCOL.md` sections 3 and 4);
- the relay (`relay/`, section 1): an older app against a newer relay, and a newer app against an older or self-hosted relay;
- the CLI, the MCP tools and the local socket (agents and scripts written against an older version);
- stored data (`log.jsonl`, `identity.json`, `settings.json`): a newer app reads an older log, and an older app reads a newer one after a downgrade.

### How to change things

1. **Additive only.** Add optional fields and new kinds; never remove, rename or retype a field, and never change what an
   existing field or kind means.
2. **Unknown is ignored.** Unknown fields, payload kinds, relay frames, log records and settings keys are skipped, never an
   error, crash or alert. Releases 0.1.0 to 0.2.1 drop an unknown payload `kind` quietly (acked, one text-free `drop` log line)
   and ignore unknown fields and relay frames: anything new must be harmless to them.
3. **Gate new behaviour on the peer's version.** A feature the other side must understand is used only when its payloads
   say so (`Connection.pv`, or a capability flag like `rc`). For older peers the feature pauses with a clear message; it never
   fails silently.
4. **Breaking changes are a last resort**, and then the older side is forced to upgrade instead of breaking:
   bump `Proto.current` (Compat.swift), raise `Proto.minPeer` only if old peers truly cannot work, publish the release with
   Sparkle's critical-update tag, then raise the relay's `MIN_PROTO` / `MIN_APP` if the relay contract changed. The app then
   shows the user a must-upgrade banner and menu item, agents get a pushed notice, and the newer side tells its user when a
   peer is too old ("Dana's app is out of date; ask them to update"). Full procedure: `docs/PROTOCOL.md` section 10.
5. **Pin old wire formats in tests.** `Tests/AgentsMessagerCoreTests/CompatTests.swift` keeps copies of the released
   decoders. Every change to the wire runs against them (old peer and new peer, both directions: no crash, no error spam).
   Never edit a pinned copy; when a release changes the wire, add a copy of its decoder next to the others.
6. **Relay changes** must keep serving apps that send no version headers (0.2.1 and older) exactly as before. The relay
   tests (`relay/`, `npm test`, needs `wrangler`) cover both kinds of client.

## The Windows app

It has its own repo, [agents-messager-windows](https://github.com/roypadina/agents-messager-windows), with a second engine in C#.
A change to what the app decides, stores or says is done when both repos have it. This repo is the source of the shared files
(`vectors/`, `agent-instructions/`, the plugin's hooks and skills, `docs/APPROVALS.md`): change them here, never in the Windows repo's
submodule. Order:

1. Commit here.
2. In the Windows repo: move the pin (`external/agents-messager`), change the C# code, run the tests, push.

A fix that starts on Windows: push it, bring it here, then set `twin-seen` here to that Windows commit. Every change here gets a line in the Windows
repo's `MAC-CHANGES.md` (`to do`, `done` or `not for Windows`): the maintainer decides, so ask. A Windows change this app does not need:
move `twin-seen` and say why in the commit. The `Twin` workflow lists the Windows
commits nobody has looked at in its run summary, and opens one issue labelled `twin` when one has waited for a day. An engine change also passes `Scripts/e2e-headless.sh` in all four pairs (Swift-Swift, Swift-C#,
C#-Swift, C#-C#).

### Before you push

- `swift test` (full, serial) and, for relay changes, `cd relay && npm test`.
- `docs/PROTOCOL.md` describes any new field, kind, frame or record, including what older versions do with it.
- `CHANGELOG.md` `[Unreleased]` says what users see.
- A new op has its row in `docs/APPROVALS.md`: what it does before the user approved the agent. The tests of both apps check it.

## Keep the app generic

The app is used by many people. No personal paths, account names, project folders or one person's setup in code,
defaults or docs.
