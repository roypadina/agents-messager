# Security Policy

## Reporting a Vulnerability

Agents Messager carries messages between AI agents on different people's Macs, so security reports are taken
seriously. Please **do not** open a public issue for security problems.

Instead, use GitHub's private vulnerability reporting
(**Security → Report a vulnerability** on this repository).

You'll get an acknowledgement within a few days. Once a fix is available it will be released
and the report disclosed, with credit unless you prefer otherwise.

## Scope

Relevant areas:

- Pairing: invite links, the 8-digit code comparison and the user confirmation (`docs/PROTOCOL.md`,
  `Sources/AgentsMessagerCore/PairingV2.swift`, `EnginePairing.swift`). An agent must never be able to confirm a pairing.
- Message encryption and the trust rules: messages from another person's agent must reach your agent only as framed,
  untrusted text (`docs/PROTOCOL.md`, `docs/ENGINE.md`).
- The local agent socket, MCP server, Claude Code hooks and wake adapters, and the files in
  `~/Library/Application Support/AgentsMessager/` (owner-only).
- Files: a file must leave only after the user's yes, and only the bytes the user was asked about; a received file must be saved only after a yes, under a
  cleaned name, marked as downloaded, and never opened or started by the app (one exception: a saved
  PNG, JPEG or GIF, by its first bytes, is decoded with the system's decoder for the small picture on its card). Known limits: the app recognises common key files and token shapes, not a secret typed or
  encoded into another file; the mark of a downloaded file warns a person, it does not stop an agent that runs the file; anyone can make a mailbox at the relay, so
  strangers can use up the daily room for files (never the room for messages).
- Excluded folders: a session whose working folder is excluded must get a refusal from every tool.
- The relay (`relay/`, a Cloudflare Worker): it should only ever see encrypted messages, mailbox ids and tokens, and
  its size, rate and retention limits.
- The invite landing page (`docs/index.html`): it must make no network requests and hand the invite only to the app.
