import { DurableObject } from "cloudflare:workers";

const BOX = /^\/v1\/box\/([A-Za-z0-9_-]{16,64})$/;
const DAY = 86_400_000;
const MAX_BODY = 65536;
// Files (PROTOCOL.md section 11): sealed pieces of 1 MiB + 16 bytes, at most 25 of them.
const FILE = /^\/v1\/box\/([A-Za-z0-9_-]{16,64})\/file(?:\/([A-Za-z0-9_-]{22})(?:\/(\d{1,2}))?)?$/;
const PIECE = 1048576 + 16;
const MAX_PIECES = 25;
const SPAN = 64; // piece n of file k is row k * SPAN + n: one row written per piece, no index
const BUDGET = "budget"; // one object for the whole relay; too short for BOX, so no URL reaches it

export default {
  async fetch(req, env) {
    const path = new URL(req.url).pathname;
    if (path === "/v1/health") return new Response("ok");
    const f = path.match(FILE);
    if (f) return file(req, env, f[1], f[2], f[3]);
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

// "0.2.10" < "0.3.0": numeric parts, a part that is not a number counts as 0 (Compat.swift `Proto.appLess`)
const older = (a, b) => {
  const p = (s) => String(s).split("-")[0].split(".").map((x) => parseInt(x, 10) || 0);
  const x = p(a), y = p(b);
  for (let i = 0; i < Math.max(x.length, y.length); i++) if ((x[i] ?? 0) !== (y[i] ?? 0)) return (x[i] ?? 0) < (y[i] ?? 0);
  return false;
};

// The Worker takes in and hands out the bytes and calls the mailbox once per piece: a slow line then does not keep the object awake
// (the free plan counts that time for all mailboxes together, and past the limit messages stop too).
async function file(req, env, box, id, n) {
  const tok = bearer(req);
  if (!tok) return deny(403, "forbidden");
  const h = await sha256hex(tok), mail = env.MAILBOX.get(env.MAILBOX.idFromName(box));
  const answer = (r) => (r.data ? new Response(r.data, { headers: { "Content-Type": "application/octet-stream" } }) : new Response(r.why, { status: r.status }));
  const take = async (max) => {
    const len = Number(req.headers.get("Content-Length") ?? NaN);
    if (!Number.isInteger(len)) return deny(411, "length required");
    if (len > max) return deny(413, "too large");
    const buf = await req.arrayBuffer();
    return buf.byteLength > max ? deny(413, "too large") : buf;
  };
  if (req.method === "POST" && id === undefined) {
    const buf = await take(1024);
    if (buf instanceof Response) return buf;
    let o;
    try { o = JSON.parse(new TextDecoder().decode(buf)); } catch {}
    if (!o || typeof o.id !== "string" || !/^[A-Za-z0-9_-]{22}$/.test(o.id) || !Number.isInteger(o.bytes) || !Number.isInteger(o.pieces)) return deny(400, "bad-args");
    return answer(await mail.fileCreate(h, box, o.id, o.bytes, o.pieces, req.headers.get("CF-Connecting-IP") ?? ""));
  }
  if (req.method === "PUT" && n !== undefined) {
    const buf = await take(PIECE);
    return buf instanceof Response ? buf : answer(await mail.filePut(h, id, Number(n), buf));
  }
  if (req.method === "GET" && n !== undefined) return answer(await mail.fileGet(h, id, Number(n)));
  if (req.method === "DELETE" && id !== undefined && n === undefined) return answer(await mail.fileDelete(h, id));
  return deny(405, "method not allowed");
}

const said = (status, why) => ({ status, why });
const OK = said(200, "ok");

// An IPv6 user has a whole /64: count that, not the address.
const network = (ip) => {
  if (!ip.includes(":")) return ip;
  const [a, b] = ip.split("::"), left = a ? a.split(":") : [], right = b ? b.split(":") : [];
  const all = b === undefined ? left : [...left, ...Array(Math.max(0, 8 - left.length - right.length)).fill("0"), ...right];
  return all.slice(0, 4).map((x) => parseInt(x, 16) || 0).join(":");
};

export class Mailbox extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    // limits are env-overridable only so tests need not post 1000 messages
    this.maxTok = Number(env.MAX_PER_TOKEN ?? 200);
    this.maxBox = Number(env.MAX_PER_BOX ?? 1000);
    this.maxMin = Number(env.MAX_PER_MIN ?? 120);
    // Version gate (PROTOCOL.md section 10): apps below these get `version{upgrade:true}` and no messages until they update.
    // Defaults support every released version; raise them only for a breaking change (AGENTS.md "Compatibility").
    this.minProto = Number(env.MIN_PROTO ?? 1);
    this.minApp = String(env.MIN_APP ?? "0");
    this.env = env;
    const num = (k, d) => Number(env[k] ?? d);
    this.file = {
      tok: num("MAX_FILE_TOKEN", 100 * 1048576), box: num("MAX_FILE_BOX", 200 * 1048576), min: num("MAX_FILE_PER_MIN", 300), // waiting bytes per sender and per mailbox, pieces a minute
      all: num("MAX_FILE_ALL", 2 * 1073741824), day: num("MAX_FILE_PIECES_DAY", 10_000), net: num("MAX_FILE_NET", 500 * 1048576), netPieces: num("MAX_FILE_PIECES_NET", 1000), // the whole relay: bytes kept, pieces a day, bytes and pieces a day per network
      keep: num("FILE_KEEP_MS", 3 * DAY), open: num("FILE_OPEN_MS", DAY), // how long a file waits; how long an upload may take
    };
    this.tick = num("ALARM_MS", DAY);
    this.rate = new Map(); // send token -> [minute, pieces]; in memory: a row per piece would cost as much as the piece
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);
      CREATE TABLE IF NOT EXISTS tokens (hash TEXT PRIMARY KEY, uses INTEGER, exp INTEGER, win INTEGER DEFAULT 0, cnt INTEGER DEFAULT 0);
      CREATE TABLE IF NOT EXISTS msgs (id INTEGER PRIMARY KEY AUTOINCREMENT, tok_hash TEXT, ts INTEGER, body TEXT);
      CREATE INDEX IF NOT EXISTS msgs_tok ON msgs (tok_hash);
      CREATE TABLE IF NOT EXISTS files (k INTEGER PRIMARY KEY, id TEXT UNIQUE, tok_hash TEXT, ts INTEGER, bytes INTEGER, pieces INTEGER);
      CREATE TABLE IF NOT EXISTS pieces (p INTEGER PRIMARY KEY, data BLOB);`);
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
    // An app that says its version gets a `version` frame first. One that says nothing (0.2.1 and older) is served as before:
    // it ignores unknown frames and shows nothing for a refused connect, so holding its messages would only make it deaf.
    const app = req.headers.get("X-AM-App"), said = app !== null || req.headers.has("X-AM-Proto");
    const proto = Number.parseInt(req.headers.get("X-AM-Proto") ?? "1", 10);
    const upgrade = said && ((Number.isInteger(proto) ? proto : 1) < this.minProto || older(app ?? "0", this.minApp));
    const [client, server] = Object.values(new WebSocketPair());
    this.ctx.acceptWebSocket(server, upgrade ? ["upgrade"] : []);
    if (said) server.send(JSON.stringify({ t: "version", upgrade, min_proto: this.minProto, min_app: this.minApp }));
    // below the minimum: messages stay here (7-day retention) for the updated app
    if (!upgrade) for (const r of this.sql.exec("SELECT id, ts, body, tok_hash FROM msgs ORDER BY id")) server.send(frame(r));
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
    for (const ws of this.ctx.getWebSockets()) try { if (!this.ctx.getTags(ws).includes("upgrade")) ws.send(frame({ id, ts: now, body, tok_hash: h })); } catch {}
    await this.schedule();
    return Response.json({ id });
  }

  async webSocketMessage(ws, data) {
    const reply = (o) => ws.send(JSON.stringify(o));
    let f;
    try { f = JSON.parse(String(data)); } catch { return reply({ t: "err", op: "?", why: "bad-frame" }); }
    const op = f && f.t;
    // below the minimum: no ack/allow; revoke still works (it only takes access away, e.g. a removed connection's token)
    if (op !== "revoke" && this.ctx.getTags(ws).includes("upgrade")) return reply({ t: "err", op: String(op), why: "upgrade" });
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
    if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(Date.now() + this.tick);
  }

  async alarm() {
    const now = Date.now();
    this.sql.exec("DELETE FROM msgs WHERE ts < ?", now - 7 * DAY);
    this.sql.exec("DELETE FROM tokens WHERE (exp IS NOT NULL AND exp <= ?) OR uses = 0", now);
    const old = this.sql.exec(
      "SELECT * FROM files f WHERE ts <= ? OR (ts <= ? AND (SELECT COUNT(*) FROM pieces WHERE p >= f.k * ? AND p < (f.k + 1) * ?) < pieces)",
      now - this.file.keep, now - this.file.open, SPAN, SPAN).toArray();
    for (const f of old) this.dropFile(f);
    const left = this.sql.exec("SELECT (SELECT COUNT(*) FROM msgs) + (SELECT COUNT(*) FROM tokens) + (SELECT COUNT(*) FROM files) n").one().n;
    if (left) await this.ctx.storage.setAlarm(now + this.tick);
    await this.giveBack(old);
  }

  // MARK: files

  // Only a token without a use limit: a confirmed connection. Pairing tokens carry a few messages, never a file.
  sender(h) { return this.sql.exec("SELECT 1 FROM tokens WHERE hash=? AND uses IS NULL AND (exp IS NULL OR exp > ?)", h, Date.now()).toArray().length > 0; }
  owner(h) { return this.sql.exec("SELECT 1 FROM meta WHERE k='read' AND v=?", h).toArray().length > 0; }
  // Past its time it is gone, also when the alarm has not run yet.
  find(id) { return this.sql.exec("SELECT * FROM files WHERE id=? AND ts > ?", id, Date.now() - this.file.keep).toArray()[0]; }

  async fileCreate(h, box, id, bytes, pieces, ip) {
    if (!this.sender(h)) return said(403, "forbidden");
    if (bytes > MAX_PIECES * PIECE) return said(413, "too large");
    if (bytes <= 16 || pieces !== Math.ceil(bytes / PIECE)) return said(400, "bad-args");
    const has = this.find(id);
    if (has) return has.tok_hash === h && has.bytes === bytes && has.pieces === pieces ? OK : said(409, "exists");
    if (this.tooFast("new " + h)) return said(429, "rate"); // a try that is refused counts too
    const waiting = (where, ...a) => this.sql.exec(`SELECT COALESCE(SUM(bytes), 0) b FROM files ${where}`, ...a).one().b;
    if (waiting("WHERE tok_hash=?", h) + bytes > this.file.tok || waiting("") + bytes > this.file.box) return said(429, "quota");
    // Written before the await: a second request at the same time counts this one.
    const stale = this.sql.exec("SELECT * FROM files WHERE id=?", id).toArray();
    for (const f of stale) this.dropFile(f);
    const f = this.sql.exec("INSERT INTO files (id, tok_hash, ts, bytes, pieces) VALUES (?,?,?,?,?) RETURNING *", id, h, Date.now(), bytes, pieces).one();
    let room = false;
    try { room = await this.budget().reserve(bytes, pieces, ip); } catch {} // not reachable: no file. Messages never ask it.
    if (!room) { this.dropFile(f); return said(429, "busy"); }
    await this.schedule();
    await this.giveBack(stale);
    return OK;
  }

  tooFast(h) {
    const min = Math.floor(Date.now() / 60_000), [m, c] = this.rate.get(h) ?? [min, 0], cnt = m === min ? c + 1 : 1;
    this.rate.set(h, [min, cnt]);
    return cnt > this.file.min;
  }

  async filePut(h, id, n, data) {
    const f = this.sender(h) && this.find(id);
    if (!f || f.tok_hash !== h) return said(404, "not found");
    if (n >= f.pieces || data.byteLength !== (n < f.pieces - 1 ? PIECE : f.bytes - (f.pieces - 1) * PIECE)) return said(400, "bad-args");
    if (this.tooFast(h)) return said(429, "rate");
    this.sql.exec("INSERT OR IGNORE INTO pieces (p, data) VALUES (?,?)", f.k * SPAN + n, data); // what is there stays: nobody changes a file after it was offered
    return OK;
  }

  async fileGet(h, id, n) {
    const f = this.owner(h) && this.find(id);
    const row = f && n < f.pieces && this.sql.exec("SELECT data FROM pieces WHERE p=?", f.k * SPAN + n).toArray()[0];
    return row ? { status: 200, data: row.data } : said(404, "not found");
  }

  async fileDelete(h, id) {
    const f = this.sql.exec("SELECT * FROM files WHERE id=?", id).toArray()[0];
    if (!this.owner(h) && !(f ? f.tok_hash === h : this.sender(h))) return said(403, "forbidden");
    if (f) { this.dropFile(f); await this.giveBack([f]); }
    return OK; // also when it is gone already
  }

  dropFile(f) {
    this.sql.exec("DELETE FROM pieces WHERE p >= ? AND p < ?", f.k * SPAN, (f.k + 1) * SPAN);
    this.sql.exec("DELETE FROM files WHERE k=?", f.k);
  }

  // Best effort: what is not given back leaves the budget with its day.
  async giveBack(files) { for (const f of files) try { await this.budget().release(f.bytes, f.ts); } catch {} }

  budget() { return this.env.MAILBOX.get(this.env.MAILBOX.idFromName(BUDGET)); }

  // The rest runs in the one budget object. It counts per day, not per file: a few rows are read per call, and a mistake heals by itself.
  days() {
    this.sql.exec("CREATE TABLE IF NOT EXISTS budget (d INTEGER, net TEXT, bytes INTEGER, pieces INTEGER, PRIMARY KEY (d, net)) WITHOUT ROWID");
    const today = Math.floor(Date.now() / DAY);
    // A file made on day d is gone at the latest a day (the alarm) after its time.
    this.sql.exec("DELETE FROM budget WHERE d < ? OR (d < ? AND net <> '')", today - Math.ceil(this.file.keep / DAY) - 1, today);
    return today;
  }

  async reserve(bytes, pieces, ip) {
    let salt = this.sql.exec("SELECT v FROM meta WHERE k='salt'").toArray()[0]?.v;
    if (!salt) { salt = crypto.randomUUID(); this.sql.exec("INSERT INTO meta VALUES ('salt', ?)", salt); }
    const net = await sha256hex(salt + network(ip)); // the address itself is never stored
    const d = this.days(), get = (n) => this.sql.exec("SELECT bytes, pieces FROM budget WHERE d=? AND net=?", d, n).toArray()[0] ?? { bytes: 0, pieces: 0 };
    const kept = this.sql.exec("SELECT COALESCE(SUM(bytes), 0) b FROM budget WHERE net=''").one().b;
    if (kept + bytes > this.file.all || get("").pieces + pieces > this.file.day || get(net).bytes + bytes > this.file.net || get(net).pieces + pieces > this.file.netPieces) return false;
    for (const n of ["", net]) this.sql.exec("INSERT INTO budget VALUES (?,?,?,?) ON CONFLICT DO UPDATE SET bytes = bytes + excluded.bytes, pieces = pieces + excluded.pieces", d, n, bytes, pieces);
    return true;
  }

  // The space comes back; the pieces of the day and the day of the network do not, they were sent.
  async release(bytes, ts) { this.days(); this.sql.exec("UPDATE budget SET bytes = MAX(0, bytes - ?) WHERE d=? AND net=''", bytes, Math.floor(ts / DAY)); }
}

const frame = (r) => JSON.stringify({ t: "msg", id: r.id, ts: r.ts, body: r.body, tok: r.tok_hash });
