#!/usr/bin/env bash
# Probe (plan task P0, spec §7.3): does `codex app-server` persist folder trust?
#
# Runs four scripted cases, each against a fresh, empty CODEX_HOME (0700, no auth.json) and a
# fresh `git init` workspace, then checks whether <home>/config.toml gained a `trust_level`.
# Also checks `thread/read` / `thread/turns/list` for a thread that is not loaded, and whether
# `config/read {cwd}` exposes a `projects` table.
#
# No model turn is ever started (no `turn/start`). CODEX_HOME is set for the probe child only.
# The real ~/.codex/config.toml is checksummed before and after; any change aborts loudly.
#
# Usage: OCTOPOD_PROBE=1 [PROBE_ROLLOUT_FIXTURE=<rollout.jsonl>] scripts/probe-codex-trust.sh [scratch-dir]
# PROBE_ROLLOUT_FIXTURE, when set, is a rollout with turns (a transcript, not a credential) that
# is copied into one more fresh home to check history of a thread that is not loaded.
set -euo pipefail

if [[ "${OCTOPOD_PROBE:-}" != "1" ]]; then
    echo "probe-codex-trust: refusing to run without OCTOPOD_PROBE=1 (starts real codex processes)" >&2
    exit 2
fi

REAL_FILES=("$HOME/.codex/config.toml" "$HOME/.codex/hooks.json")

checksums() {
    local f
    for f in "${REAL_FILES[@]}"; do
        if [[ -f "$f" ]]; then echo "$f $(md5 -q "$f")"; else echo "$f missing"; fi
    done
}

BASE="${1:-$(mktemp -d "${TMPDIR:-/tmp}/octopod-probe-codex.XXXXXX")}"
mkdir -p "$BASE"
BASE="$(cd "$BASE" && pwd -P)"
BEFORE="$(checksums)"
echo "probe-codex-trust: scratch $BASE"
echo "probe-codex-trust: real config checksums before:"
echo "$BEFORE"

python3 -I - "$BASE" <<'PY'
import json, os, select, shutil, subprocess, sys, time

BASE = sys.argv[1]
TIMEOUT = 20.0


def child_env(home):
    """The caller's environment minus anything that could carry a credential, plus CODEX_HOME."""
    drop = ("OPENAI", "CODEX", "ANTHROPIC", "CLAUDE", "AZURE")
    env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
    env["CODEX_HOME"] = home
    return env


class AppServer:
    def __init__(self, home, log_path):
        self.log = open(log_path, "a")
        self.next_id = 1
        self.proc = subprocess.Popen(
            ["codex", "app-server", "--disable", "hooks", "-c", "check_for_update_on_startup=false"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(log_path + ".stderr", "a"),
            env=child_env(home), cwd=BASE)
        self.buf = b""

    def write(self, msg):
        line = json.dumps(msg)
        self.log.write("-> " + line + "\n"); self.log.flush()
        self.proc.stdin.write(line.encode() + b"\n"); self.proc.stdin.flush()

    def read_line(self, deadline):
        while b"\n" not in self.buf:
            left = deadline - time.time()
            if left <= 0:
                return None
            ready, _, _ = select.select([self.proc.stdout], [], [], left)
            if not ready:
                return None
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                return None
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        text = line.decode(errors="replace")
        self.log.write("<- " + text + "\n"); self.log.flush()
        try:
            return json.loads(text)
        except ValueError:
            return {"_unparsed": text}

    def request(self, method, params):
        rid = self.next_id; self.next_id += 1
        self.write({"id": rid, "method": method, "params": params})
        deadline = time.time() + TIMEOUT
        while True:
            msg = self.read_line(deadline)
            if msg is None:
                return {"_timeout": True}
            if msg.get("id") == rid and "method" not in msg:
                return msg
            if "method" in msg and "id" in msg:  # a server request: never allow anything
                self.write({"id": msg["id"], "error": {"code": -32601, "message": "probe answers nothing"}})

    def notify(self, method, params=None):
        msg = {"method": method}
        if params is not None:
            msg["params"] = params
        self.write(msg)

    def handshake(self):
        reply = self.request("initialize", {
            "clientInfo": {"name": "octopod_probe", "title": "Octopod probe", "version": "0.0.1"},
            "capabilities": {"experimentalApi": True}})
        self.notify("initialized")
        return reply

    def close(self):
        try:
            self.proc.stdin.close()
            self.proc.wait(timeout=10)
        except Exception:
            self.proc.kill()
        self.log.close()


def short(reply, limit=400):
    text = json.dumps(reply)
    return text if len(text) <= limit else text[:limit] + "…"


def trust_state(home):
    path = os.path.join(home, "config.toml")
    if not os.path.exists(path):
        return "config.toml absent"
    with open(path) as fh:
        lines = [l.rstrip("\n") for l in fh if "trust_level" in l or l.startswith("[projects")]
    return "config.toml present; trust lines: " + (json.dumps(lines) if lines else "none")


def fresh_case(name):
    root = os.path.join(BASE, name)
    shutil.rmtree(root, ignore_errors=True)
    home, ws = os.path.join(root, "home"), os.path.join(root, "ws")
    os.makedirs(home, mode=0o700); os.chmod(home, 0o700)
    os.makedirs(ws)
    subprocess.run(["git", "init", "-q", ws], check=True)
    return root, home, os.path.realpath(ws)


def run_case(name, start_params, after=None):
    root, home, ws = fresh_case(name)
    server = AppServer(home, os.path.join(root, "rpc.log"))
    result = {"case": name, "ws": ws}
    try:
        result["initialize"] = short(server.handshake(), 300)
        result["account/read"] = short(server.request("account/read", {"refreshToken": False}), 300)
        params = dict(start_params, cwd=ws)
        if "config" in params:
            params["config"] = {k.replace("<ws>", ws): v for k, v in params["config"].items()}
        result["thread/start request"] = json.dumps(params)
        reply = server.request("thread/start", params)
        result["thread/start reply"] = short(reply)
        thread_id = ((reply.get("result") or {}).get("thread") or {}).get("id")
        result["threadId"] = thread_id
        result["trust after start"] = trust_state(home)
        if after and thread_id:
            for method, p in after(thread_id, ws):
                result[method + " request"] = json.dumps(p)
                result[method + " reply"] = short(server.request(method, p))
            time.sleep(1.0)
        result["config/read"] = short(server.request("config/read", {"cwd": ws}), 1200)
    finally:
        server.close()
    result["trust after exit"] = trust_state(home)
    return result, home, ws


def history_probe(home, ws, thread_id):
    """A new process in the same home: the thread exists on disk but is not loaded."""
    server = AppServer(home, os.path.join(os.path.dirname(home), "rpc-history.log"))
    out = {"case": "history (thread not loaded)"}
    try:
        server.handshake()
        for method, p in (("thread/read", {"threadId": thread_id, "includeTurns": False}),
                          ("thread/turns/list", {"threadId": thread_id, "limit": 10}),
                          ("thread/list", {"sourceKinds": ["cli", "vscode", "exec", "appServer"]}),
                          ("config/read", {"cwd": ws, "includeLayers": True})):
            out[method + " request"] = json.dumps(p)
            out[method + " reply"] = short(server.request(method, p), 1500)
    finally:
        server.close()
    return out


def fixture_history_probe(fixture):
    """A fresh home holding one copied rollout (a transcript, never a credential): history of a
    thread that has turns but is not loaded, then the same after `thread/resume`."""
    root = os.path.join(BASE, "e-history-fixture")
    shutil.rmtree(root, ignore_errors=True)
    home = os.path.join(root, "home")
    day = os.path.join(home, "sessions", "2026", "11", "28")
    os.makedirs(day); os.chmod(home, 0o700)
    shutil.copy(fixture, day)
    with open(fixture) as fh:
        thread_id = json.loads(fh.readline())["payload"]["id"]
    server = AppServer(home, os.path.join(root, "rpc.log"))
    out = {"case": "history fixture (thread with turns)", "threadId": thread_id}
    full = {"threadId": thread_id, "limit": 50, "itemsView": "full"}
    try:
        server.handshake()
        steps = (("thread/read", {"threadId": thread_id, "includeTurns": False}),
                 ("thread/turns/list", full),
                 ("thread/resume", {"threadId": thread_id, "excludeTurns": True, "sandbox": "read-only",
                                    "approvalPolicy": "on-request"}),
                 ("thread/turns/list (after resume)", full))
        for label, p in steps:
            out[label + " request"] = json.dumps(p)
            reply = server.request(label.split(" ")[0], p)
            out[label + " reply"] = short(reply, 600)
            turns = (reply.get("result") or {}).get("data")
            if isinstance(turns, list):
                kinds = [i.get("type") for t in turns for i in (t.get("items") or [])]
                out[label + " summary"] = f"{len(turns)} turns; item types {sorted(set(kinds))}; {len(kinds)} items"
    finally:
        server.close()
    return out


def settings_update(thread_id, ws):
    return [("thread/settings/update", {"threadId": thread_id, "sandboxPolicy": {"type": "workspaceWrite"}})]


results = []
a, _, _ = run_case("a-read-only", {"sandbox": "read-only", "approvalPolicy": "on-request"})
results.append(a)
b, b_home, b_ws = run_case("b-workspace-write", {"sandbox": "workspace-write", "approvalPolicy": "on-request"})
results.append(b)
c, _, _ = run_case("c-read-only-then-settings", {"sandbox": "read-only", "approvalPolicy": "on-request"},
                   after=settings_update)
results.append(c)
d, _, _ = run_case("d-workspace-write-untrusted-override",
                   {"sandbox": "workspace-write", "approvalPolicy": "on-request",
                    "config": {'projects."<ws>".trust_level': "untrusted"}})
results.append(d)
if b.get("threadId"):
    results.append(history_probe(b_home, b_ws, b["threadId"]))
else:
    results.append({"case": "history (thread not loaded)", "skipped": "case b produced no thread"})
fixture = os.environ.get("PROBE_ROLLOUT_FIXTURE")
if fixture:
    results.append(fixture_history_probe(fixture))

with open(os.path.join(BASE, "results.json"), "w") as fh:
    json.dump(results, fh, indent=2)
for r in results:
    print("=" * 72)
    for k, v in r.items():
        print(f"{k}: {v}")
PY

AFTER="$(checksums)"
echo "probe-codex-trust: real config checksums after:"
echo "$AFTER"
if [[ "$BEFORE" != "$AFTER" ]]; then
    echo "probe-codex-trust: ABORT: THE REAL ~/.codex CONFIG CHANGED DURING THE PROBE" >&2
    exit 1
fi
echo "probe-codex-trust: real config unchanged"
