import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { start } from "./server.mjs";

const MB = 1048576, PIECE = MB + 16;
const sha = (s) => createHash("sha256").update(s).digest("hex");
const rnd = (n = 24) => randomBytes(n).toString("base64url");
const fid = () => rnd(16);
let r; // wide limits
let small; // one of each limit within reach
let quick; // files live for seconds
let full, few; // the whole relay has room for 3 MB

before(async () => {
  [r, small, quick, full, few] = await Promise.all([
    start({}),
    start({ MAX_FILE_TOKEN: 3 * PIECE, MAX_FILE_BOX: 5 * PIECE, MAX_FILE_PER_MIN: 4, MAX_FILE_NET: 60 * PIECE, MAX_FILE_PIECES_DAY: 100 }),
    start({ FILE_KEEP_MS: 12_000, FILE_OPEN_MS: 2000, ALARM_MS: 1000, MAX_FILE_ALL: 3 * PIECE }),
    start({ MAX_FILE_ALL: 3 * PIECE, MAX_FILE_NET: 5 * PIECE, MAX_FILE_PIECES_DAY: 6 }),
    start({ MAX_FILE_PIECES_NET: 4 }),
  ]);
});
after(() => { for (const s of [r, small, quick, full, few]) s?.stop(); });

async function setup(s, allow = {}) {
  const box = rnd(), read = rnd(), o = await s.open(box, read);
  const sender = async (a = {}) => {
    const send = rnd();
    o.send({ t: "allow", hash: sha(send), uses: null, exp: null, ...a });
    assert.equal((await o.nextJson()).t, "ok");
    return send;
  };
  return { s, box, read, o, sender, send: await sender(allow) };
}
const call = (x, method, tail, tok, body) =>
  fetch(`${x.s.base}/v1/box/${x.box}/file${tail}`, { method, headers: tok ? { Authorization: `Bearer ${tok}` } : {}, body });
const create = (x, id, bytes, pieces = Math.ceil(bytes / PIECE), tok = x.send) => call(x, "POST", "", tok, JSON.stringify({ id, bytes, pieces }));
const put = (x, id, n, data, tok = x.send) => call(x, "PUT", `/${id}/${n}`, tok, data);
const get = (x, id, n, tok = x.read) => call(x, "GET", `/${id}/${n}`, tok);
const del = (x, id, tok = x.read) => call(x, "DELETE", `/${id}`, tok);
const is = async (p, status, why) => { const a = await p; assert.equal(a.status, status, await a.clone().text()); if (why) assert.equal(await a.text(), why); };

test("a file goes through: create, pieces in any order, read, delete", async () => {
  const x = await setup(r), id = fid(), a = randomBytes(PIECE), b = randomBytes(65536 + 16);
  await is(create(x, id, a.length + b.length), 200);
  await is(create(x, id, a.length + b.length), 200); // the same again
  await is(put(x, id, 1, b), 200); await is(put(x, id, 0, a), 200);
  assert.deepEqual(Buffer.from(await (await get(x, id, 0)).arrayBuffer()), a);
  assert.deepEqual(Buffer.from(await (await get(x, id, 1)).arrayBuffer()), b);
  await is(get(x, id, 2), 404);
  await is(del(x, id), 200); await is(get(x, id, 0), 404); await is(del(x, id), 200);
  assert.ok(await x.o.quiet()); // the relay says nothing by itself: the sealed message does
  x.o.close();
});

test("a piece that is there is never replaced, a file never changes its numbers", async () => {
  const x = await setup(r), id = fid(), a = randomBytes(100), b = randomBytes(100);
  await is(create(x, id, 100), 200); await is(put(x, id, 0, a), 200); await is(put(x, id, 0, b), 200);
  assert.deepEqual(Buffer.from(await (await get(x, id, 0)).arrayBuffer()), a);
  await is(create(x, id, 101), 409);
  const other = await x.sender();
  await is(create(x, id, 100, 1, other), 409);
  x.o.close();
});

test("tokens: only a confirmed sender writes, only the owner reads, only those two delete", async () => {
  const x = await setup(r), id = fid(), a = randomBytes(50), other = await x.sender();
  await is(create(x, id, 50, 1, null), 403); await is(create(x, id, 50, 1, rnd()), 403); await is(create(x, id, 50, 1, x.read), 403);
  await is(create(x, id, 50, 1, await x.sender({ uses: 20 })), 403); // pairing tokens carry no files
  await is(create(x, id, 50, 1, await x.sender({ exp: Date.now() - 1 })), 403);
  await is(create(x, id, 50), 200);
  await is(put(x, id, 0, a, other), 404); await is(put(x, id, 0, a, x.read), 404); await is(put(x, id, 0, a), 200);
  for (const t of [x.send, other, rnd()]) await is(get(x, id, 0, t), 404);
  await is(del(x, id, other), 403); await is(del(x, id, rnd()), 403); await is(del(x, id, x.send), 200);
  await is(create(x, id, 50), 200);
  x.o.send({ t: "revoke", hash: sha(x.send) }); await x.o.nextJson();
  await is(put(x, id, 0, a), 404); // a removed connection uploads no more
  await is(create({ s: r, box: rnd() }, id, 50, 1, x.send), 403); // a box nobody has
  x.o.close();
});

test("sizes: wrong numbers, wrong lengths, too large, bad paths", async () => {
  const x = await setup(r), id = fid();
  await is(create(x, id, 25 * PIECE + 1), 413); await is(create(x, id, 25 * PIECE + 1, 26), 413);
  for (const [b, p] of [[16, 1], [0, 0], [-5, 1], [100, 2], [PIECE + 1, 1], [1.5, 1]]) await is(create(x, id, b, p), 400);
  await is(create(x, "short", 100), 400); await is(call(x, "POST", "", x.send, "not json"), 400); await is(call(x, "POST", "", x.send, "x".repeat(2000)), 413);
  await is(create(x, id, 25 * PIECE), 200); await is(del(x, id), 200);
  await is(create(x, id, PIECE + 100), 200);
  await is(put(x, id, 0, randomBytes(100)), 400); await is(put(x, id, 1, randomBytes(99)), 400); await is(put(x, id, 2, randomBytes(100)), 400);
  await is(put(x, id, 0, randomBytes(PIECE + 1)), 413);
  await is(call(x, "GET", "", x.read), 405); await is(call(x, "PUT", `/${id}`, x.send, "x"), 405);
  await is(call(x, "GET", `/${id}/100`, x.read), 404); await is(call(x, "GET", "/../../budget", x.read), 404);
  assert.equal((await fetch(`${r.base}/v1/box/budget/file`, { method: "POST", headers: { Authorization: `Bearer ${x.send}` }, body: "{}" })).status, 404);
  x.o.close();
});

test("limits per sender, per mailbox and per minute; messages go on", async () => {
  const x = await setup(small), ids = [fid(), fid()];
  await is(create(x, ids[0], 2 * PIECE), 200); await is(create(x, fid(), 2 * PIECE), 429, "quota");
  await is(create(x, ids[1], PIECE), 200);
  const b = await x.sender(), id = fid();
  await is(create(x, id, 3 * PIECE, 3, b), 429, "quota"); // the mailbox
  await is(create(x, id, 2 * PIECE, 2, b), 200);
  await is(del(x, ids[0]), 200); await is(create(x, fid(), 2 * PIECE), 200); // room again
  const piece = randomBytes(PIECE);
  for (let i = 0; i < 4; i++) await is(put(x, ids[1], 0, piece), 200);
  await is(put(x, ids[1], 0, piece), 429, "rate"); await is(put(x, id, 0, piece, b), 200); // another sender is not held back
  assert.equal((await fetch(`${small.base}/v1/box/${x.box}`, { method: "POST", headers: { Authorization: `Bearer ${x.send}` }, body: "hi" })).status, 200);
  assert.equal((await x.o.nextJson()).body, "hi");
  x.o.close();
});

test("two files at the same time cannot both pass a limit", async () => {
  const x = await setup(small);
  const got = await Promise.all(Array.from({ length: 8 }, () => create(x, fid(), 2 * PIECE).then((a) => a.status)));
  assert.equal(got.filter((s) => s === 200).length, 1, got.join());
  x.o.close();
});

test("the whole relay has one budget: full means no file, never no message", async () => {
  const [a, b] = await Promise.all([setup(full), setup(full)]), id = fid();
  await is(create(a, id, 2 * PIECE), 200);
  await is(create(b, fid(), 2 * PIECE), 429, "busy");
  await is(create(b, fid(), PIECE), 200);
  assert.equal((await fetch(`${full.base}/v1/box/${b.box}`, { method: "POST", headers: { Authorization: `Bearer ${b.send}` }, body: "still here" })).status, 200);
  await is(del(a, id), 200); await is(create(a, fid(), PIECE), 200); // the space came back
  await is(create(a, fid(), 2 * PIECE), 429, "busy"); // one network, 5 a day: 4 are used, deleting does not give those back
  a.o.close(); b.o.close();
});

test("many tiny files from one network do not use up the day of all", async () => {
  const x = await setup(few);
  for (let i = 0; i < 4; i++) { const id = fid(); await is(create(x, id, 17), 200); await is(del(x, id), 200); }
  await is(create(x, fid(), 17), 429, "busy");
  x.o.close();
});

test("files end by themselves: at their time, or when the upload never finished; the budget comes back", async () => {
  const x = await setup(quick), done = fid(), half = fid();
  await is(create(x, done, 100), 200); await is(put(x, done, 0, randomBytes(100)), 200);
  await is(create(x, half, 2 * PIECE), 200); await is(put(x, half, 0, randomBytes(PIECE)), 200);
  x.o.send({ t: "revoke", hash: sha(x.send) }); await x.o.nextJson(); // no token and no message left: the alarm goes on for the files
  const until = async (f, status) => { for (let i = 0; i < 80; i++) { if ((await f()).status === status) return; await new Promise((g) => setTimeout(g, 250)); } assert.fail(`never ${status}`); };
  await until(() => get(x, half, 0), 404); await is(get(x, done, 0), 200);
  await until(() => get(x, done, 0), 404);
  const y = await setup(quick);
  await until(() => create(y, fid(), 3 * PIECE), 200);
  x.o.close(); y.o.close();
});
