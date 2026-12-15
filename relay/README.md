# agents-messager relay

Cloudflare Worker + one SQLite Durable Object (`Mailbox`) per mailbox. Stores sealed envelopes only (opaque
strings), pushes them to the owner over a hibernating WebSocket. Contract: `../docs/PROTOCOL.md` section 1.

## Test (local, no Cloudflare account needed)

    npm test

Starts `wrangler dev --local` on a free port with a temp `--persist-to` dir and small limits
(`MAX_PER_TOKEN`, `MAX_PER_BOX`, `MAX_PER_MIN` overridable by env/`--var`; defaults 200 / 1000 / 120), then kills it.

## Deploy

    wrangler deploy

Serves on workers.dev (`agents-messager-relay`); no routes configured. Tests (`npm test`) need `wrangler` on PATH.
