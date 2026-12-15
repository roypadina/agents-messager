import { DurableObject } from "cloudflare:workers";

const BOX = /^\/v1\/box\/([A-Za-z0-9_-]{16,64})$/;
const DAY = 86_400_000;
const MAX_BODY = 65536;

export default {
  async fetch(req, env) {
    const path = new URL(req.url).pathname;
    if (path === "/v1/health") return new Response("ok");
    const m = path.match(BOX);
    if (!m) return new Response("not found", { status: 404 });
    return env.MAILBOX.get(env.MAILBOX.idFromName(m[1])).fetch(req);
  },
};

const sha256hex = async (s) =>
  [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)))]
    .map((b) => b.toString(16).padStart(2, "0")).join("");

const bearer = (req) => {
  const t = /^Bearer (\S{16,128})$/.exec(req.headers.get("Authorization") || "");
  return t ? t[1] : null;
};

const deny = (status, why) => new Response(why, { status });

export class Mailbox extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    // limits are env-overridable only so tests need not post 1000 messages
    this.maxTok = Number(env.MAX_PER_TOKEN ?? 200);
    this.maxBox = Number(env.MAX_PER_BOX ?? 1000);
    this.maxMin = Number(env.MAX_PER_MIN ?? 120);
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);
      CREATE TABLE IF NOT EXISTS tokens (hash TEXT PRIMARY KEY, uses INTEGER, exp INTEGER, win INTEGER DEFAULT 0, cnt INTEGER DEFAULT 0);
      CREATE TABLE IF NOT EXISTS msgs (id INTEGER PRIMARY KEY AUTOINCREMENT, tok_hash TEXT, ts INTEGER, body TEXT);
      CREATE INDEX IF NOT EXISTS msgs_tok ON msgs (tok_hash);`);
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(req) {
    if (req.method === "GET") return this.connect(req);
    if (req.method === "POST") return this.post(req);
    return deny(405, "method not allowed");
  }

  async connect(req) {
    if (req.headers.get("Upgrade") !== "websocket") return deny(426, "expected websocket");
    const tok = bearer(req);
    if (!tok) return deny(401, "unauthorized");
    const h = await sha256hex(tok);
    const pinned = this.sql.exec("SELECT v FROM meta WHERE k='read'").toArray()[0];
    if (!pinned) this.sql.exec("INSERT INTO meta VALUES ('read', ?)", h); // pin on first connect ever
    else if (pinned.v !== h) return deny(401, "unauthorized");
    const [client, server] = Object.values(new WebSocketPair());
    this.ctx.acceptWebSocket(server);
    for (const r of this.sql.exec("SELECT id, ts, body, tok_hash FROM msgs ORDER BY id")) server.send(frame(r));
    return new Response(null, { status: 101, webSocket: client });
  }

  async post(req) {
    // no pinned read token = box never connected: same 403 as a bad token
    if (!this.sql.exec("SELECT 1 FROM meta WHERE k='read'").toArray().length) return deny(403, "forbidden");
    const tok = bearer(req);
    const h = tok && (await sha256hex(tok));
    const live = () => {
      const t = h && this.sql.exec("SELECT uses, exp FROM tokens WHERE hash=?", h).toArray()[0];
      return t && !(t.uses !== null && t.uses < 1) && !(t.exp !== null && t.exp <= Date.now()) ? t : null;
    };
    if (!live()) return deny(403, "forbidden");

    if (Number(req.headers.get("Content-Length")) > MAX_BODY) return deny(413, "too large");
    const buf = await req.arrayBuffer();
    if (buf.byteLength > MAX_BODY) return deny(413, "too large");

    // the body await yields: revoke/allow/other POSTs may have run, so re-check before consuming (no await below)
    const t = live();
    if (!t) return deny(403, "forbidden");
    const now = Date.now();
    const win = Math.floor(now / 60_000);
    this.sql.exec("UPDATE tokens SET cnt = CASE WHEN win=? THEN cnt+1 ELSE 1 END, win=? WHERE hash=?", win, win, h);
    if (this.sql.exec("SELECT cnt FROM tokens WHERE hash=?", h).one().cnt > this.maxMin) return deny(429, "rate");
    const count = (where, ...a) => this.sql.exec(`SELECT COUNT(*) c FROM msgs ${where}`, ...a).one().c;
    if (count("WHERE tok_hash=?", h) >= this.maxTok || count("") >= this.maxBox) return deny(429, "quota");

    if (t.uses !== null) this.sql.exec("UPDATE tokens SET uses = uses-1 WHERE hash=?", h);
    const body = new TextDecoder().decode(buf);
    const id = this.sql.exec("INSERT INTO msgs (tok_hash, ts, body) VALUES (?,?,?) RETURNING id", h, now, body).one().id;
    // stored already: a socket that closed meanwhile must not turn this into a 500 (the sender would retry a used token)
    for (const ws of this.ctx.getWebSockets()) try { ws.send(frame({ id, ts: now, body, tok_hash: h })); } catch {}
    await this.schedule();
    return Response.json({ id });
  }

  async webSocketMessage(ws, data) {
    const reply = (o) => ws.send(JSON.stringify(o));
    let f;
    try { f = JSON.parse(String(data)); } catch { return reply({ t: "err", op: "?", why: "bad-frame" }); }
    const op = f && f.t;
    const bad = () => reply({ t: "err", op: String(op), why: "bad-args" });
    if (op === "ack") {
      if (!Number.isInteger(f.id)) return bad();
      this.sql.exec("DELETE FROM msgs WHERE id=?", f.id);
      return reply({ t: "ok", op, ref: String(f.id) });
    }
    if (op === "allow" || op === "revoke") {
      if (typeof f.hash !== "string" || !/^[0-9a-f]{64}$/.test(f.hash)) return bad();
      if (op === "revoke") this.sql.exec("DELETE FROM tokens WHERE hash=?", f.hash);
      else {
        const uses = f.uses ?? null, exp = f.exp ?? null;
        if ((uses !== null && !(Number.isInteger(uses) && uses >= 1)) || (exp !== null && !Number.isInteger(exp))) return bad();
        this.sql.exec("INSERT OR REPLACE INTO tokens (hash, uses, exp) VALUES (?,?,?)", f.hash, uses, exp);
        await this.schedule();
      }
      return reply({ t: "ok", op, ref: f.hash });
    }
    reply({ t: "err", op: String(op), why: "unknown-op" });
  }

  webSocketClose(ws) { try { ws.close(1000, "bye"); } catch {} } // echoing 1005/1006 throws

  async schedule() {
    if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(Date.now() + DAY);
  }

  async alarm() {
    const now = Date.now();
    this.sql.exec("DELETE FROM msgs WHERE ts < ?", now - 7 * DAY);
    this.sql.exec("DELETE FROM tokens WHERE (exp IS NOT NULL AND exp <= ?) OR uses = 0", now);
    const left = this.sql.exec("SELECT (SELECT COUNT(*) FROM msgs) + (SELECT COUNT(*) FROM tokens) n").one().n;
    if (left) await this.ctx.storage.setAlarm(now + DAY);
  }
}

const frame = (r) => JSON.stringify({ t: "msg", id: r.id, ts: r.ts, body: r.body, tok: r.tok_hash });
