import { spawn } from "node:child_process";
import { createServer } from "node:net";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const freePort = () => new Promise((res) => {
  const s = createServer().listen(0, () => { const p = s.address().port; s.close(() => res(p)); });
});

/** A relay of its own on a free port, with these `vars`. */
export async function start(vars) {
  const port = await freePort(), persist = mkdtempSync(join(tmpdir(), "am-relay-")), base = `http://127.0.0.1:${port}`;
  let log = "";
  const proc = spawn("wrangler", ["dev", "--local", "--port", String(port), "--inspector-port", String(await freePort()), "--persist-to", persist,
    ...Object.entries(vars).flatMap(([k, v]) => ["--var", `${k}:${v}`])], { cwd: root, env: { ...process.env, CI: "1", WRANGLER_SEND_METRICS: "false" } });
  proc.stdout.on("data", (d) => (log += d)); proc.stderr.on("data", (d) => (log += d));
  const stop = () => { proc.kill(); rmSync(persist, { recursive: true, force: true }); };

  // WebSocket client with a frame queue
  async function open(box, tok, headers = {}) {
    const ws = new WebSocket(`ws://127.0.0.1:${port}/v1/box/${box}`, { headers: { Authorization: `Bearer ${tok}`, ...headers } });
    const q = [], waiters = [];
    ws.onmessage = (e) => { const v = String(e.data); (waiters.shift() ?? ((x) => q.push(x)))(v); };
    await new Promise((res, rej) => { ws.onopen = res; ws.onerror = () => rej(new Error("ws error")); });
    const next = (ms = 3000) => q.length ? Promise.resolve(q.shift()) :
      new Promise((res, rej) => { const t = setTimeout(() => rej(new Error("timeout")), ms); waiters.push((v) => { clearTimeout(t); res(v); }); });
    return { ws, next, nextJson: async () => JSON.parse(await next()), quiet: async (ms = 300) => { await new Promise((r) => setTimeout(r, ms)); return q.length === 0; },
      send: (o) => ws.send(typeof o === "string" ? o : JSON.stringify(o)), close: () => ws.close() };
  }
  for (let i = 0; i < 300; i++) {
    try { if ((await fetch(`${base}/v1/health`)).ok) return { base, open, stop }; } catch {}
    await new Promise((r) => setTimeout(r, 200));
  }
  stop();
  throw new Error("wrangler not ready:\n" + log.slice(-2000));
}
