import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createServer } from "node:net";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { createHash, randomBytes } from "node:crypto";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const sha = (s) => createHash("sha256").update(s).digest("hex");
const rnd = () => randomBytes(24).toString("base64url"); // 32 chars, valid box/token
let proc, persist, base, wsBase, log = "";

const freePort = () => new Promise((res) => {
  const s = createServer().listen(0, () => { const p = s.address().port; s.close(() => res(p)); });
});

before(async () => {
  const port = await freePort();
  persist = mkdtempSync(join(tmpdir(), "am-relay-"));
  base = `http://127.0.0.1:${port}`; wsBase = `ws://127.0.0.1:${port}`;
  // small limits so quota/rate tests stay cheap
  proc = spawn("wrangler", ["dev", "--local", "--port", String(port), "--persist-to", persist,
    "--var", "MAX_PER_TOKEN:4", "--var", "MAX_PER_BOX:6", "--var", "MAX_PER_MIN:6",
    // version gate raised so both sides can be tested; apps that say no version (every test above the gate tests) are not affected
    "--var", "MIN_PROTO:2", "--var", "MIN_APP:0.3.0"],
    { cwd: root, env: { ...process.env, CI: "1", WRANGLER_SEND_METRICS: "false" } });
  proc.stdout.on("data", (d) => (log += d)); proc.stderr.on("data", (d) => (log += d));
  for (let i = 0; i < 300; i++) {
    try { if ((await fetch(`${base}/v1/health`)).ok) return; } catch {}
    await new Promise((r) => setTimeout(r, 200));
  }
  throw new Error("wrangler not ready:\n" + log.slice(-2000));
});

after(() => { proc?.kill(); rmSync(persist, { recursive: true, force: true }); });

// WebSocket client with a frame queue
async function open(box, tok, headers = {}) {
  const ws = new WebSocket(`${wsBase}/v1/box/${box}`, { headers: { Authorization: `Bearer ${tok}`, ...headers } });
  const q = [], waiters = [];
  ws.onmessage = (e) => { const v = String(e.data); (waiters.shift() ?? ((x) => q.push(x)))(v); };
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = () => rej(new Error("ws error")); });
  const next = (ms = 3000) => q.length ? Promise.resolve(q.shift()) :
    new Promise((res, rej) => { const t = setTimeout(() => rej(new Error("timeout")), ms); waiters.push((v) => { clearTimeout(t); res(v); }); });
  const nextJson = async () => JSON.parse(await next());
  const quiet = async (ms = 300) => { await new Promise((r) => setTimeout(r, ms)); return q.length === 0; };
  return { ws, next, nextJson, quiet, send: (o) => ws.send(typeof o === "string" ? o : JSON.stringify(o)), close: () => ws.close() };
}

const post = (box, tok, body = "hello", extra = {}) =>
  fetch(`${base}/v1/box/${box}`, { method: "POST", headers: tok ? { Authorization: `Bearer ${tok}` } : {}, body, ...extra });

// fresh box with a connected owner and an allowed send token
async function setup(allow = {}) {
  const box = rnd(), read = rnd(), send = rnd();
  const o = await open(box, read);
  o.send({ t: "allow", hash: sha(send), uses: null, exp: null, ...allow });
  assert.deepEqual(await o.nextJson(), { t: "ok", op: "allow", ref: sha(send) });
  return { box, read, send, o };
}

test("health", async () => {
  const r = await fetch(`${base}/v1/health`);
  assert.equal(r.status, 200); assert.equal(await r.text(), "ok");
  assert.equal((await fetch(`${base}/v1/box/short`)).status, 404);
});

test("ws 401 without token, wrong token; first connect pins", async () => {
  const box = rnd(), read = rnd();
  const bad = async (tok) => { await assert.rejects(open(box, tok)); };
  await new Promise((res) => { // no Authorization header at all
    const ws = new WebSocket(`${wsBase}/v1/box/${box}`); ws.onerror = res; ws.onopen = () => assert.fail("opened");
  });
  const a = await open(box, read); // pins
  await bad(rnd());
  const b = await open(box, read); // same token still fine
  a.close(); b.close();
  assert.equal((await fetch(`${base}/v1/box/${box}`, { headers: { Authorization: `Bearer ${read}` } })).status, 426);
});

test("POST 403: unknown box, unknown token; box never connected", async () => {
  assert.equal((await post(rnd(), rnd())).status, 403);
  const { box, o } = await setup();
  assert.equal((await post(box, rnd())).status, 403);
  assert.equal((await post(box, null)).status, 403);
  o.close();
});

test("allow -> POST 200 -> live push frame shape", async () => {
  const { box, send, o } = await setup();
  const t0 = Date.now();
  const r = await post(box, send, "payload-1");
  assert.equal(r.status, 200);
  const { id } = await r.json();
  assert.equal(typeof id, "number");
  const f = await o.nextJson();
  assert.deepEqual(Object.keys(f).sort(), ["body", "id", "t", "tok", "ts"]);
  assert.equal(f.t, "msg"); assert.equal(f.id, id); assert.equal(f.body, "payload-1");
  assert.equal(f.tok, sha(send)); // owner can attribute the post to the token it allowed
  assert.ok(f.ts >= t0 - 1000 && f.ts <= Date.now() + 1000);
  o.close();
});

test("offline POSTs flush on connect in order; ack deletes", async () => {
  const { box, read, send, o } = await setup();
  o.close();
  const ids = [];
  for (const b of ["m1", "m2", "m3"]) ids.push((await (await post(box, send, b)).json()).id);
  const o2 = await open(box, read);
  const got = [await o2.nextJson(), await o2.nextJson(), await o2.nextJson()];
  assert.deepEqual(got.map((g) => g.body), ["m1", "m2", "m3"]);
  assert.deepEqual(got.map((g) => g.id), ids);
  for (const id of ids) {
    o2.send({ t: "ack", id });
    assert.deepEqual(await o2.nextJson(), { t: "ok", op: "ack", ref: String(id) });
  }
  o2.close();
  const o3 = await open(box, read);
  assert.ok(await o3.quiet(), "nothing after ack");
  o3.close();
});

test("single-use token consumed", async () => {
  const { box, send, o } = await setup({ uses: 1 });
  assert.equal((await post(box, send)).status, 200);
  assert.equal((await post(box, send)).status, 403);
  o.close();
});

test("exp in the past -> 403; future exp works", async () => {
  const past = await setup({ exp: Date.now() - 1000 });
  assert.equal((await post(past.box, past.send)).status, 403);
  past.o.close();
  const fut = await setup({ exp: Date.now() + 60_000 });
  assert.equal((await post(fut.box, fut.send)).status, 200);
  fut.o.close();
});

test("revoke -> 403, waiting messages stay", async () => {
  const { box, send, o } = await setup();
  assert.equal((await post(box, send, "keep")).status, 200);
  await o.nextJson();
  o.send({ t: "revoke", hash: sha(send) });
  assert.deepEqual(await o.nextJson(), { t: "ok", op: "revoke", ref: sha(send) });
  assert.equal((await post(box, send)).status, 403);
  o.close();
});

test("413 over 65536 bytes (65536 ok)", async () => {
  const { box, send, o } = await setup();
  assert.equal((await post(box, send, "x".repeat(65536))).status, 200);
  assert.equal((await post(box, send, "x".repeat(65537))).status, 413);
  // multibyte: 32769 two-byte chars = 65538 bytes while string length is under the limit
  assert.equal((await post(box, send, "é".repeat(32769))).status, 413);
  o.close();
});

test("429 per-token quota, then box quota", async () => {
  const { box, send, o } = await setup();
  for (let i = 0; i < 4; i++) assert.equal((await post(box, send, "q")).status, 200);
  assert.equal((await post(box, send, "q")).status, 429);
  // second token fills the box (4 + 2 = 6), third post hits the box cap
  const s2 = rnd();
  o.send({ t: "allow", hash: sha(s2), uses: null, exp: null });
  for (let i = 0; i < 5; i++) await o.next(); // 4 pushes + ok frame, order irrelevant
  assert.equal((await post(box, s2, "b")).status, 200);
  assert.equal((await post(box, s2, "b")).status, 200);
  assert.equal((await post(box, s2, "b")).status, 429);
  o.close();
});

test("429 per-minute rate limit", async () => {
  const { box, send, o } = await setup();
  for (let i = 0; i < 4; i++) { assert.equal((await post(box, send)).status, 200); const f = await o.nextJson(); o.send({ t: "ack", id: f.id }); await o.next(); }
  for (let i = 0; i < 2; i++) { assert.equal((await post(box, send)).status, 200); const f = await o.nextJson(); o.send({ t: "ack", id: f.id }); await o.next(); }
  assert.equal((await post(box, send)).status, 429); // 7th within the minute, quota is free
  o.close();
});

test("ok/err frames", async () => {
  const { o } = await setup();
  o.send("not json");
  assert.deepEqual(await o.nextJson(), { t: "err", op: "?", why: "bad-frame" });
  o.send({ t: "nope" });
  assert.deepEqual(await o.nextJson(), { t: "err", op: "nope", why: "unknown-op" });
  o.send({ t: "allow", hash: "xyz" });
  assert.deepEqual(await o.nextJson(), { t: "err", op: "allow", why: "bad-args" });
  o.send({ t: "ack", id: "1" });
  assert.deepEqual(await o.nextJson(), { t: "err", op: "ack", why: "bad-args" });
  o.close();
});

test("ping -> pong", async () => {
  const { o } = await setup();
  o.send("ping");
  assert.equal(await o.next(), "pong");
  o.close();
});

test("two owner sockets both get pushes", async () => {
  const { box, read, send, o } = await setup();
  const o2 = await open(box, read);
  assert.equal((await post(box, send, "both")).status, 200);
  assert.equal((await o.nextJson()).body, "both");
  assert.equal((await o2.nextJson()).body, "both");
  o.close(); o2.close();
});

// body that streams slowly: auth passes first, body await yields to other events
const slow = (chunks = ["a", "b"], ms = 400) => ({
  duplex: "half",
  body: new ReadableStream({
    async start(c) { for (const x of chunks) { await new Promise((r) => setTimeout(r, ms)); c.enqueue(new TextEncoder().encode(x)); } c.close(); },
  }),
});

test("single-use token: two concurrent slow POSTs -> one 200, one 403, one msg", async () => {
  const { box, send, o } = await setup({ uses: 1 });
  const rs = await Promise.all([post(box, send, undefined, slow()), post(box, send, undefined, slow())]);
  assert.deepEqual(rs.map((r) => r.status).sort(), [200, 403]);
  assert.equal((await o.nextJson()).t, "msg");
  assert.equal(await o.quiet(500), true);
  o.close();
});

test("revoke during upload -> 403, not 500/200", async () => {
  const { box, send, o } = await setup();
  const p = post(box, send, undefined, slow());
  await new Promise((r) => setTimeout(r, 300));
  o.send({ t: "revoke", hash: sha(send) });
  assert.equal((await o.nextJson()).t, "ok");
  assert.equal((await p).status, 403);
  assert.equal(await o.quiet(300), true);
  o.close();
});

test("waiting messages replayed on connect carry tok too", async () => {
  const { box, read, send, o } = await setup();
  o.close();
  await post(box, send, "queued");
  const o2 = await open(box, read);
  const f = await o2.nextJson();
  assert.equal(f.tok, sha(send));
  o2.close();
});

// Version gate (PROTOCOL.md section 10). This instance runs with MIN_PROTO 2, MIN_APP 0.3.0.
const v = (app, proto) => ({ "X-AM-App": app, "X-AM-Proto": String(proto) });

test("version: an app that says nothing (0.2.1 and older) gets no version frame and its messages, as before", async () => {
  const { box, read, send, o } = await setup();
  o.close();
  assert.equal((await post(box, send, "kept")).status, 200);
  const old = await open(box, read);
  const f = await old.nextJson();
  assert.equal(f.t, "msg"); assert.equal(f.body, "kept");
  old.close();
});

test("version: at or above the minimum -> version{upgrade:false} first, then the messages", async () => {
  const { box, read, send, o } = await setup();
  o.close();
  assert.equal((await post(box, send, "m1")).status, 200);
  for (const app of ["0.3.0", "0.10.0", "1.0.0-beta.1"]) {
    const c = await open(box, read, v(app, 2));
    assert.deepEqual(await c.nextJson(), { t: "version", upgrade: false, min_proto: 2, min_app: "0.3.0" }, app);
    assert.equal((await c.nextJson()).body, "m1", app);
    c.close();
  }
});

test("version: below the minimum -> upgrade, no messages (also no live ones), owner ops refused; the update gets them all", async () => {
  const { box, read, send, o } = await setup();
  o.close();
  assert.equal((await post(box, send, "before")).status, 200);
  for (const [app, proto] of [["0.3.0", 1], ["0.2.9", 2]]) {
    const c = await open(box, read, v(app, proto));
    assert.deepEqual(await c.nextJson(), { t: "version", upgrade: true, min_proto: 2, min_app: "0.3.0" });
    assert.equal((await post(box, send, "during-" + app)).status, 200);
    assert.ok(await c.quiet(), "no message reaches a socket below the minimum");
    c.send({ t: "ack", id: 1 });
    assert.deepEqual(await c.nextJson(), { t: "err", op: "ack", why: "upgrade" });
    c.send({ t: "allow", hash: sha(rnd()), uses: 1, exp: null });
    assert.deepEqual(await c.nextJson(), { t: "err", op: "allow", why: "upgrade" });
    const gone = sha(rnd());
    c.send({ t: "revoke", hash: gone });  // taking access away still works
    assert.deepEqual(await c.nextJson(), { t: "ok", op: "revoke", ref: gone });
    c.close();
  }
  const ok = await open(box, read, v("0.3.0", 2));
  assert.equal((await ok.nextJson()).t, "version");
  const bodies = [(await ok.nextJson()).body, (await ok.nextJson()).body, (await ok.nextJson()).body];
  assert.deepEqual(bodies, ["before", "during-0.3.0", "during-0.2.9"]);  // nothing was lost
  ok.close();
});

test("version: a wrong read token is still 401 with version headers", async () => {
  const { box } = await setup();
  await assert.rejects(open(box, rnd(), v("0.3.0", 2)));
});
