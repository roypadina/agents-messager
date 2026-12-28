# agents-messager relay

Cloudflare Worker + one SQLite Durable Object (`Mailbox`) per mailbox. Stores sealed envelopes only (opaque
strings), pushes them to the owner over a hibernating WebSocket. Contract: `../docs/PROTOCOL.md` section 1.

## Test (local, no Cloudflare account needed)

    npm test

Starts `wrangler dev --local` on a free port with a temp `--persist-to` dir and small limits
(`MAX_PER_TOKEN`, `MAX_PER_BOX`, `MAX_PER_MIN` overridable by env/`--var`; defaults 200 / 1000 / 120), then kills it.

## Files

Sealed pieces of files wait in the receiver's mailbox object (`../docs/PROTOCOL.md` section 11). Limits, all changeable with `--var`:
100 MB waiting per sender (`MAX_FILE_TOKEN`), 200 MB per mailbox (`MAX_FILE_BOX`), 300 pieces a minute (`MAX_FILE_PER_MIN`), and for the whole
relay 2 GB kept (`MAX_FILE_ALL`), 10,000 pieces a day (`MAX_FILE_PIECES_DAY`) and 500 MB or 1,000 pieces a day per network address (`MAX_FILE_NET`, `MAX_FILE_PIECES_NET`). They sit far below
Cloudflare's free plan, so files stop long before messages would. A file is gone after 3 days, an unfinished upload after 1 day.

## Version gate

`MIN_PROTO` / `MIN_APP` (`wrangler.toml` `[vars]`; default `1` / `0` = every released version) are the oldest app the relay
serves. Apps that announce a version below them get `{"t":"version","upgrade":true,...}` and no messages until they update;
apps that announce nothing (0.2.1 and older) are served as before. Raise them only for a breaking change, after the fixing
release is out: `../AGENTS.md` "Compatibility", `../docs/PROTOCOL.md` section 10.

## Deploy

    wrangler deploy

Serves on workers.dev (`agents-messager-relay`); no routes configured. Tests (`npm test`) need `wrangler` on PATH.
