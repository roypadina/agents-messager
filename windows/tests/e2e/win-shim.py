"""Stands in for the binary of one home in Scripts/e2e-headless.sh and runs each command on a Windows PC over ssh.

    win-shim.py CONFIG.json <arguments of the binary>

What the script expects of a local binary, and what it gets here:
- output and exit code: the exe's own;
- a daemon it can stop by pid: this process; SIGTERM ends exactly the one remote process it started;
- agent.sock and test.sock: marker sockets, there only while the remote daemon answers on its pipe;
- the files of the home: a copy, renewed after every command and once a second while the daemon runs. identity.json is not
  copied: on the PC its secrets are wrapped (remote.js checks that), and the script's own copy has the same values in plain;
- the home's mode: 0700 only if the folder on the PC admits this user alone.
Exit code 97: the command names a home that is not one of this run's test homes, so nothing was run.
"""
import base64, fcntl, json, os, signal, socket, subprocess, sys, time

cfg, args = json.load(open(sys.argv[1])), sys.argv[2:]
home = os.environ.get("AGENTS_MESSAGER_HOME", "")
name = os.path.basename(home)
if os.path.dirname(home) != cfg["root"] or name not in ("a", "b", "c"):
    sys.exit(print("not run: the PC gets only the test homes of this run", file=sys.stderr) or 97)
env = {k: v for k, v in os.environ.items() if k.startswith("AGENTS_") and k != "AGENTS_MESSAGER_HOME"}
REMOTE = cfg["homes"] + "\\" + name
SOCKETS = [os.path.join(home, s) for s in ("agent.sock", "test.sock")]


def ssh(master, *rest):  # sshd allows few sessions per connection, so long commands have a connection of their own
    return ["ssh", "-o", "BatchMode=yes", "-S", os.path.join(cfg["work"], master), cfg["host"], "node", cfg["dir"] + "\\remote.js", *rest]


def call(**q):
    r = subprocess.run(ssh("short"), input=json.dumps({"home": REMOTE, "env": env, **q}).encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode != 0:
        sys.exit("win-shim: " + r.stderr.decode(errors="replace").strip()[-600:])
    answer = json.loads(r.stdout)
    if "files" in answer and os.path.isdir(home):
        mirror(answer)
    return answer


def mirror(answer):
    state = os.path.join(cfg["work"], name + ".at")
    with open(state, "a+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.seek(0)
        if int(answer["at"]) <= int(f.read() or 0):
            return  # a newer picture is already here
        for rel, data in answer["files"].items():
            path, tmp = os.path.join(home, rel), state + ".tmp"
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(tmp, "wb") as t:
                t.write(base64.b64decode(data))
            os.replace(tmp, path)
        for folder, _, names in os.walk(home):
            for n in names:
                path = os.path.join(folder, n)
                if os.path.relpath(path, home) not in answer["files"] and n != "identity.json" and path not in SOCKETS:
                    os.unlink(path)
        if "private" in answer:
            os.chmod(home, 0o700 if answer["private"] else 0o755)
        f.truncate(0)
        f.write(answer["at"])


def markers(up):
    for path in SOCKETS:
        if os.path.lexists(path):
            os.unlink(path)
        if up:
            socket.socket(socket.AF_UNIX).bind(path)


class Stop(Exception):
    pass


def on_term(*_):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    raise Stop


if args[:1] not in (["daemon"], ["wait"], ["mcp"]):
    a = call(args=args)
    sys.stdout.buffer.write(base64.b64decode(a["out"]))
    sys.stderr.buffer.write(base64.b64decode(a["err"]))
    sys.exit(a["rc"])

daemon, run = args[0] == "daemon", os.urandom(6).hex()
signal.signal(signal.SIGTERM, on_term)
child = None
try:
    if daemon:
        markers(False)
        call(seed=json.load(open(os.path.join(home, "identity.json"))))
    request = json.dumps({"id": run, "home": REMOTE, "env": env, "args": args}).encode()
    child = subprocess.Popen(ssh("long", base64.urlsafe_b64encode(request).decode().rstrip("=")))
    up = False
    while daemon and child.poll() is None:
        if up:
            call()
        elif call(args=["test", "pairings"], acl=True)["rc"] == 0:
            markers(up := True)
        time.sleep(1 if up else 0.2)
    rc = child.wait()
except Stop:
    rc = 143
    if child and not call(stop=run)["stopped"]:
        print("win-shim: the remote process did not stop", file=sys.stderr)
    if child:
        child.wait()
if daemon:
    markers(False)
call()
sys.exit(rc)
