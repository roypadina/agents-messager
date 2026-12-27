// Runs on the PC for win-shim.py: starts the Windows exe in this file's folder and reads its test homes.
//   node remote.js <base64url JSON>   run one command; stdin, stdout, stderr and the exit code are the exe's own
//   node remote.js                    one JSON request on stdin, one JSON answer on stdout
const fs = require("fs"), path = require("path"), { spawn, spawnSync } = require("child_process");
const dir = __dirname, exe = path.join(dir, "bin", "agents-messager.exe");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Only a test home below this folder, and none of the caller's own agent variables.
function environment(home, vars) {
  const full = path.resolve(dir, home);
  if (!full.startsWith(dir + path.sep)) throw new Error("refused: not a test home");
  const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !/^(AGENTS_|CLAUDE|CODEX)/i.test(k)));
  return { ...env, ...vars, AGENTS_MESSAGER_HOME: full };
}

function files(home) {
  const found = {};
  const walk = (folder, prefix) => {
    for (const e of fs.readdirSync(folder, { withFileTypes: true })) {
      if (e.isDirectory()) { walk(path.join(folder, e.name), prefix + e.name + "/"); continue; }
      if (/\.(lock|tmp)$/.test(e.name)) continue;
      let data;
      try { data = fs.readFileSync(path.join(folder, e.name)); }
      catch (x) { if (x.code === "ENOENT") continue; throw x; }  // replaced while we looked
      if (prefix + e.name === "identity.json") {  // stays here: the Mac side keeps the plain test identity it made
        const id = JSON.parse(data);
        if (![id.privateKey, id.readToken].every((s) => s.startsWith("dpapi:"))) throw new Error("identity.json is not protected");
        continue;
      }
      found[prefix + e.name] = data.toString("base64");
    }
  };
  walk(home, "");
  return found;
}

// Exactly one entry, not inherited, for this user: what mode 0700 is on a Mac.
function isPrivate(home) {
  const entries = spawnSync("icacls", [home], { encoding: "utf8", windowsHide: true }).stdout
    .replace(home, "").split(/\r?\n/).map((l) => l.trim()).filter((l) => /:\(/.test(l));
  const user = spawnSync("whoami", { encoding: "utf8", windowsHide: true }).stdout.trim().toLowerCase();
  return entries.length === 1 && entries[0].toLowerCase() === `${user}:(oi)(ci)(f)`;
}

// Protected by Windows' own .NET Framework, not by the code under test.
function seed(home, id) {
  const script = "Add-Type -AssemblyName System.Security; $e=[Text.Encoding]::UTF8; [Console]::In.ReadToEnd().Split() | ? { $_ } | % {" +
    "[Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($e.GetBytes($_), $e.GetBytes('Agents Messager identity v1'), 'CurrentUser')) }";
  const r = spawnSync("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command", script],
    { input: `${id.privateKey}\n${id.readToken}\n`, encoding: "utf8", windowsHide: true });
  const [privateKey, readToken] = r.stdout.trim().split(/\s+/);
  if (r.status !== 0 || !readToken) throw new Error("DPAPI failed");
  fs.mkdirSync(home, { recursive: true });
  fs.writeFileSync(path.join(home, "identity.json"),
    JSON.stringify({ ...id, privateKey: "dpapi:" + privateKey, readToken: "dpapi:" + readToken }), { flag: "wx" });
}

async function stream(q) {
  const child = spawn(exe, q.args, { cwd: dir, env: environment(q.home, q.env), stdio: "inherit", windowsHide: true });
  const stops = [path.join(dir, "stop-" + q.id), path.join(dir, "stop-all")];
  // Windows has no signals. The kill goes through the handle of our own child, so it cannot hit another process.
  const timer = setInterval(() => { if (stops.some((f) => fs.existsSync(f))) child.kill(); }, 100);
  const code = await new Promise((done, fail) => { child.on("exit", done); child.on("error", fail); });
  clearInterval(timer);
  fs.rmSync(stops[0], { force: true });
  process.exitCode = code;
}

async function answer(q) {
  const a = {};
  if (q.stop) {
    const f = path.join(dir, "stop-" + q.stop);
    fs.writeFileSync(f, "");
    for (let i = 0; i < 100 && fs.existsSync(f); i++) await sleep(100);
    a.stopped = !fs.existsSync(f);
  }
  if (q.end) {  // the run is over: stop what is left, then name what still runs from this folder
    fs.writeFileSync(path.join(dir, "stop-all"), "");
    await sleep(1000);
    a.left = spawnSync("powershell.exe", ["-NoProfile", "-Command",
      `Get-Process agents-messager -EA 0 | ? { $_.Path -like '${dir}\\*' } | % Id`], { encoding: "utf8", windowsHide: true }).stdout.trim();
    return a;
  }
  const env = environment(q.home, q.env), home = env.AGENTS_MESSAGER_HOME;
  if (q.seed && !fs.existsSync(home)) seed(home, q.seed);
  if (q.args) {
    const child = spawn(exe, q.args, { cwd: dir, env, stdio: ["ignore", "pipe", "pipe"], windowsHide: true });
    const out = [], err = [];
    child.stdout.on("data", (d) => out.push(d));
    child.stderr.on("data", (d) => err.push(d));
    a.rc = await new Promise((done, fail) => { child.on("close", done); child.on("error", fail); });
    a.out = Buffer.concat(out).toString("base64");
    a.err = Buffer.concat(err).toString("base64");
  }
  if (fs.existsSync(home)) {
    a.at = String(process.hrtime.bigint());  // one clock for all processes of the PC: the newest picture of the home wins
    a.files = files(home);
    if (q.acl) a.private = isPrivate(home);
  }
  return a;
}

if (process.argv[2]) stream(JSON.parse(Buffer.from(process.argv[2], "base64url")));
else answer(JSON.parse(fs.readFileSync(0, "utf8"))).then((a) => process.stdout.write(JSON.stringify(a)));
