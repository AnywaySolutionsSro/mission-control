#!/usr/bin/env bash
# Probe (plan task P0, spec §4.2, R2, R3, risk 7): what Claude's stream-json launcher accepts.
#
# Each case runs the spec §4.2 launch line in a temp folder, with every CLAUDE*, ANTHROPIC*,
# CLAUDECODE and CLAUDE_CODE_* variable stripped, sends only `initialize` (plus, where a case
# says so, control requests), then closes stdin. It never sends a `user` message, so no model
# turn starts. Account e-mail and organization fields are dropped before anything is logged.
# ~/.claude/settings.json is checksummed before and after; any change aborts loudly.
#
# Usage: OCTOPOD_PROBE=1 [PROBE_RESUME_ID=<session> PROBE_RESUME_CWD=<dir> PROBE_RESUME_AT=<msg uuid>] \
#        scripts/probe-claude-init.sh [scratch-dir]
# The PROBE_RESUME_* variables name an existing (throwaway) conversation for the fork cases.
set -euo pipefail

if [[ "${OCTOPOD_PROBE:-}" != "1" ]]; then
    echo "probe-claude-init: refusing to run without OCTOPOD_PROBE=1 (starts real claude processes)" >&2
    exit 2
fi

SETTINGS="$HOME/.claude/settings.json"
checksum() { if [[ -f "$SETTINGS" ]]; then md5 -q "$SETTINGS"; else echo missing; fi; }

BASE="${1:-$(mktemp -d "${TMPDIR:-/tmp}/octopod-probe-claude.XXXXXX")}"
mkdir -p "$BASE/ws"
BASE="$(cd "$BASE" && pwd -P)"
BEFORE="$(checksum)"
echo "probe-claude-init: scratch $BASE"
echo "probe-claude-init: settings.json md5 before: $BEFORE"

python3 -I - "$BASE" <<'PY'
import json, os, re, select, subprocess, sys, time, uuid

BASE = sys.argv[1]
WS = os.path.join(BASE, "ws")
TIMEOUT = 30.0
SECRET_KEY = re.compile(r"email|organization|org_?id|org_?uuid|account_?uuid|user_?id", re.I)
LAUNCH = ["claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
          "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio"]


def child_env():
    drop = ("CLAUDE", "ANTHROPIC")
    return {k: v for k, v in os.environ.items() if not k.startswith(drop)}


def redact(value):
    if isinstance(value, dict):
        return {k: ("<redacted>" if SECRET_KEY.search(k) else redact(v)) for k, v in value.items()}
    if isinstance(value, list):
        return [redact(v) for v in value]
    return value


def effort_fields(value, path=""):
    """Every effort-related leaf of a settings reply, so no other setting is ever logged."""
    if isinstance(value, dict):
        found = {}
        for k, v in value.items():
            found.update(effort_fields(v, f"{path}.{k}" if path else k))
        return found
    return {path: value} if "effort" in path.lower() else {}


def only_effort(msg):
    """A `get_settings` reply (ours are `settings_*`) keeps only its effort fields."""
    resp = msg.get("response") if isinstance(msg, dict) else None
    if isinstance(resp, dict) and str(resp.get("request_id", "")).startswith("settings_"):
        resp = dict(resp, response=effort_fields(resp.get("response")))
        return dict(msg, response=resp)
    return msg


class Claude:
    def __init__(self, args, cwd, log_path):
        self.log = open(log_path, "a")
        self.log.write("## argv: " + json.dumps(args) + "\n")
        self.proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=child_env(), cwd=cwd)
        self.buf, self.other = b"", []

    def write(self, msg):
        self.log.write("-> " + json.dumps(msg) + "\n"); self.log.flush()
        try:
            self.proc.stdin.write(json.dumps(msg).encode() + b"\n"); self.proc.stdin.flush()
        except BrokenPipeError:
            pass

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
        try:
            msg = only_effort(redact(json.loads(line)))
        except ValueError:
            msg = {"_unparsed": line.decode(errors="replace")[:300]}
        self.log.write("<- " + json.dumps(msg) + "\n"); self.log.flush()
        return msg

    def control(self, request_id, request):
        self.write({"type": "control_request", "request_id": request_id, "request": request})
        deadline = time.time() + TIMEOUT
        while True:
            msg = self.read_line(deadline)
            if msg is None:
                return {"_no_reply": "timeout or EOF"}
            resp = msg.get("response") or {}
            if msg.get("type") == "control_response" and resp.get("request_id") == request_id:
                return resp
            if msg.get("type") == "control_request":  # never allow anything
                self.write({"type": "control_response", "response": {
                    "subtype": "error", "request_id": msg.get("request_id"), "error": "probe answers nothing"}})
            self.other.append(msg.get("type", "?") + "/" + str(msg.get("subtype", "")))

    def close(self):
        try:
            self.proc.stdin.close()
        except BrokenPipeError:
            pass
        deadline = time.time() + TIMEOUT
        while self.read_line(deadline) is not None:
            pass
        try:
            code = self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill(); code = "killed"
        err = self.proc.stderr.read().decode(errors="replace").strip()
        self.log.write("## exit " + str(code) + "\n## stderr " + err + "\n"); self.log.close()
        return code, err[-600:]


def summarize_init(resp):
    if resp.get("subtype") != "success":
        return json.dumps(resp)[:600]
    body = resp.get("response") or {}
    keep = {k: body.get(k) for k in ("current_permission_mode", "current_model", "cli_version", "version")
            if k in body}
    account = body.get("account") or {}
    keep["account"] = {k: account.get(k) for k in ("subscriptionType", "apiProvider", "apiKeySource")
                       if k in account}
    keep["keys"] = sorted(body.keys())
    return json.dumps(keep)


def run(name, flags, requests=(), cwd=WS, session=True):
    args = LAUNCH + flags + (["--session-id", str(uuid.uuid4())] if session else [])
    claude = Claude(args, cwd, os.path.join(BASE, name + ".log"))
    out = {"case": name, "flags": " ".join(flags)}
    init = claude.control("init_1", {"subtype": "initialize"})
    out["initialize"] = summarize_init(init)
    for i, req in enumerate(requests, start=2):
        out[f"request {i} " + req["subtype"]] = json.dumps(req)
        prefix = "settings" if req["subtype"] == "get_settings" else "req"
        out[f"reply {i} " + req["subtype"]] = json.dumps(claude.control(f"{prefix}_{i}", req))[:600]
    code, err = claude.close()
    out["other stdout"] = sorted(set(claude.other))
    out["exit"], out["stderr tail"] = code, err
    return out


mode = lambda m: {"subtype": "set_permission_mode", "mode": m}
get_settings = {"subtype": "get_settings"}
results = [
    run("default", ["--permission-mode", "default"]),
    run("manual", ["--permission-mode", "manual"]),
    run("bypass-without-allow", ["--permission-mode", "bypassPermissions"]),
    run("bypass-with-allow", ["--permission-mode", "bypassPermissions", "--allow-dangerously-skip-permissions"]),
    run("set-bypass-without-flag", ["--permission-mode", "default"], [mode("bypassPermissions")]),
    run("set-bypass-with-flag", ["--permission-mode", "default", "--allow-dangerously-skip-permissions"],
        [mode("bypassPermissions")]),
    run("bypass-launch-then-default-then-bypass", ["--permission-mode", "bypassPermissions"],
        [mode("default"), mode("bypassPermissions")]),
    run("apply-flag-effort", ["--permission-mode", "default", "--effort", "high"],
        [get_settings, {"subtype": "apply_flag_settings", "settings": {"effortLevel": "low"}}, get_settings]),
]
rid, rcwd, rat = (os.environ.get(k) for k in ("PROBE_RESUME_ID", "PROBE_RESUME_CWD", "PROBE_RESUME_AT"))
if rid and rcwd and rat:
    fork = ["--permission-mode", "default", "--resume", rid, "--fork-session"]
    results += [
        run("fork-resume-at-known-message", fork + ["--resume-session-at", rat], cwd=rcwd, session=False),
        run("fork-resume-at-unknown-message", fork + ["--resume-session-at", str(uuid.uuid4())],
            cwd=rcwd, session=False),
        run("fork-only", fork, cwd=rcwd, session=False),
    ]

with open(os.path.join(BASE, "results.json"), "w") as fh:
    json.dump(results, fh, indent=2)
for r in results:
    print("=" * 72)
    for k, v in r.items():
        print(f"{k}: {v}")
PY

AFTER="$(checksum)"
echo "probe-claude-init: settings.json md5 after: $AFTER"
if [[ "$BEFORE" != "$AFTER" ]]; then
    echo "probe-claude-init: ABORT: ~/.claude/settings.json CHANGED DURING THE PROBE" >&2
    exit 1
fi
echo "probe-claude-init: settings.json unchanged"
