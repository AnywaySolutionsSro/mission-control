#!/usr/bin/env python3
"""Replays an .agentscript as a real executable: a stand-in for `claude` or `codex`.

The format is described in Tests/MCHostTests/Fixtures/agentscript/README.md and matches
Tests/MCHostTests/Support/Drive/AgentScript.swift. The client's lines arrive on stdin;
`send` lines go to stdout; `delayMs` really sleeps here.

    fake-agent.py --script PATH [--var NAME=VALUE ...] [agent arguments ...]
    fake-agent.py --self-test [PATH ...]

The script may also come from $FAKE_AGENT_SCRIPT. Arguments it does not know are the
agent's own and are ignored, except `--session-id X` / `--resume X`, which set ${SESSION}.
${CWD} is the working directory. A mismatch prints both lines to stderr and exits 3; a
malformed script exits 2.
"""

import json
import os
import re
import signal as signals
import subprocess
import sys
import time
import uuid

ACTIONS = {"comment", "expect", "expectAny", "send", "sendRaw", "oversized", "exit", "signal"}
MODIFIERS = {"capture", "delayMs", "stderr"}
NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
VARIABLE = re.compile(r"\$\{([^}]*)\}")
FIXTURES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Tests", "MCHostTests", "Fixtures", "agentscript")
SELF_TEST = ["claude/handshake", "codex/handshake"]


class ScriptError(Exception):
    pass


def is_int(value, low, high):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and value == int(value) and low <= value <= high


def check_step(step, number):
    """The same rules as ScriptParser in AgentScript.swift."""
    def fail(message):
        raise ScriptError(f"line {number}: {message}")
    if not isinstance(step, dict):
        fail("not a JSON object")
    unknown = sorted(k for k in step if k not in ACTIONS and k not in MODIFIERS)
    if unknown:
        fail(f"unknown key {unknown[0]}")
    found = sorted(k for k in step if k in ACTIONS)
    if not found:
        fail("no action")
    if len(found) > 1:
        fail("more than one action: " + ", ".join(found))
    action = found[0]
    if "capture" in step and action not in ("expect", "expectAny"):
        fail("capture only follows expect or expectAny")
    if "delayMs" in step and action not in ("send", "sendRaw", "oversized"):
        fail("delayMs only goes with send, sendRaw or oversized")
    if "stderr" in step and action not in ("exit", "signal"):
        fail("stderr only goes with exit or signal")
    value = step[action]
    rules = {
        "comment": (isinstance(value, str), "comment must be a string"),
        "sendRaw": (isinstance(value, str), "sendRaw must be a string"),
        "expectAny": (value is True, "expectAny must be true"),
        "exit": (is_int(value, 0, 255), "exit must be an integer from 0 to 255"),
        "signal": (is_int(value, 1, 31), "signal must be an integer from 1 to 31"),
        "oversized": (is_int(value, 1, 1 << 30), "oversized must be an integer from 1 to 1073741824"),
    }
    ok, message = rules.get(action, (True, ""))
    if not ok:
        fail(message)
    if "delayMs" in step and not is_int(step["delayMs"], 0, 600000):
        fail("delayMs must be an integer from 0 to 600000")
    if "stderr" in step and not isinstance(step["stderr"], str):
        fail("stderr must be a string")
    capture = step.get("capture", {})
    if not isinstance(capture, dict) or not all(NAME.match(k) and isinstance(v, str) and v for k, v in capture.items()):
        fail("capture must map names to paths")
    return step


def load(path):
    with open(path, encoding="utf-8") as handle:
        lines = handle.read().split("\n")
    if len(lines) > 1 and lines[-1] == "":
        lines.pop()
    steps = []
    for number, line in enumerate(lines, 1):
        try:
            step = json.loads(line)
        except ValueError:
            raise ScriptError(f"line {number}: not a JSON object")
        steps.append(check_step(step, number))
    ends = [i for i, s in enumerate(steps) if "exit" in s or "signal" in s]
    if ends and ends[0] < len(steps) - 1:
        raise ScriptError(f"line {ends[0] + 2}: nothing may follow exit or signal")
    return steps


def plain(value):
    if isinstance(value, str):
        return value
    if isinstance(value, float) and value == int(value):
        return str(int(value))
    return compact(value)


def compact(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True, ensure_ascii=False)


def substitute(value, bindings):
    if isinstance(value, str):
        whole = re.fullmatch(r"\$\{([^}]*)\}", value)
        if whole and whole.group(1) in bindings:
            return bindings[whole.group(1)]
        return VARIABLE.sub(lambda m: plain(bindings[m.group(1)]) if m.group(1) in bindings else m.group(0), value)
    if isinstance(value, list):
        return [substitute(v, bindings) for v in value]
    if isinstance(value, dict):
        return {k: substitute(v, bindings) for k, v in value.items()}
    return value


def matches(pattern, value):
    if pattern == "*":
        return True
    if isinstance(pattern, dict):
        return isinstance(value, dict) and all(k in value and matches(p, value[k]) for k, p in pattern.items())
    if isinstance(pattern, list):
        return isinstance(value, list) and len(pattern) == len(value) and all(map(matches, pattern, value))
    if isinstance(pattern, bool) or isinstance(value, bool):
        return type(pattern) is type(value) and pattern == value
    return pattern == value


def lookup(path, root):
    node = root
    for part in path.split("."):
        if isinstance(node, dict) and part in node:
            node = node[part]
        elif isinstance(node, list) and part.isdigit() and int(part) < len(node):
            node = node[int(part)]
        else:
            raise KeyError(path)
    return node


def emit(text, delay_ms):
    if delay_ms:
        time.sleep(delay_ms / 1000)
    sys.stdout.write(text + "\n")
    sys.stdout.flush()


def receive(step, number, bindings):
    """Reads one client line and checks it against an expect or expectAny step."""
    raw = sys.stdin.readline()
    if not raw:
        raise ScriptError(f"step {number}: stdin closed before the expected line")
    try:
        line = json.loads(raw)
    except ValueError:
        line = raw.rstrip("\n")
    if "expect" in step:
        pattern = substitute(step["expect"], bindings)
        if not matches(pattern, line):
            sys.stderr.write(f"step {number}: expected {compact(pattern)} got {compact(line)}\n")
            sys.exit(3)
    for name, path in sorted(step.get("capture", {}).items()):
        try:
            bindings[name] = lookup(path, line)
        except KeyError:
            sys.stderr.write(f"step {number}: capture {name}: no {path} in {compact(line)}\n")
            sys.exit(3)


def replay(steps, bindings):
    for number, step in enumerate(steps, 1):
        delay = step.get("delayMs", 0)
        if "expect" in step or "expectAny" in step:
            receive(step, number, bindings)
        elif "send" in step:
            emit(json.dumps(substitute(step["send"], bindings), separators=(",", ":"), ensure_ascii=False), delay)
        elif "sendRaw" in step:
            emit(substitute(step["sendRaw"], bindings), delay)
        elif "oversized" in step:
            emit("x" * step["oversized"], delay)
        elif "exit" in step or "signal" in step:
            sys.stderr.write(step.get("stderr", ""))
            sys.stderr.flush()
            if "signal" in step:
                os.kill(os.getpid(), step["signal"])
            sys.exit(step["exit"] if "exit" in step else 1)
    # A script without an end idles like a real agent until its input closes.
    while sys.stdin.readline():
        pass
    sys.exit(0)


def parse(argv):
    script, variables, session = os.environ.get("FAKE_AGENT_SCRIPT"), {}, None
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("--script", "--var", "--session-id", "--resume") and i + 1 < len(argv):
            value = argv[i + 1]
            if arg == "--script":
                script = value
            elif arg == "--var":
                name, _, text = value.partition("=")
                if not NAME.match(name):
                    raise ScriptError(f"bad --var {value}")
                variables[name] = text
            else:
                session = value
            i += 2
        else:
            i += 1
    if not script:
        raise ScriptError("no script: pass --script PATH or set FAKE_AGENT_SCRIPT")
    bindings = {"SESSION": session or str(uuid.uuid4()), "CWD": os.getcwd()}
    bindings.update(variables)
    return script, bindings


def synthesize(pattern, capture, bindings):
    """A client line that satisfies `pattern`, with every captured path filled in."""
    def fill(value):
        if value == "*":
            return "self-test"
        if isinstance(value, dict):
            return {k: fill(v) for k, v in value.items()}
        if isinstance(value, list):
            return [fill(v) for v in value]
        return value
    line = fill(substitute(pattern, bindings))
    for name, path in sorted(capture.items()):
        node, parts = line, path.split(".")
        for part in parts[:-1]:
            node = node.setdefault(part, {})
        node.setdefault(parts[-1], f"self-test-{name}")
        bindings[name] = lookup(path, line)
    return line


def self_test_one(path):
    """Runs this file as the agent for `path` and plays the client from the same script."""
    steps = load(path)
    bindings = {"SESSION": "self-test-session", "CWD": os.getcwd()}
    agent = subprocess.Popen(
        [sys.executable, "-I", os.path.abspath(__file__), "--script", path, "--session-id", bindings["SESSION"]],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    for number, step in enumerate(steps, 1):
        if "expect" in step or "expectAny" in step:
            line = synthesize(step.get("expect", {}), step.get("capture", {}), bindings)
            agent.stdin.write(json.dumps(line) + "\n")
            agent.stdin.flush()
        elif "send" in step or "sendRaw" in step or "oversized" in step:
            got = agent.stdout.readline().rstrip("\n")
            if "send" in step:
                want = substitute(step["send"], bindings)
                ok = got and json.loads(got) == want
            elif "sendRaw" in step:
                want = substitute(step["sendRaw"], bindings)
                ok = got == want
            else:
                want, ok = f"{step['oversized']} bytes", len(got) == step["oversized"]
            if not ok:
                agent.kill()
                raise ScriptError(f"{path} step {number}: wanted {want!r} got {got[:200]!r}")
    agent.stdin.close()
    status = agent.wait(timeout=30)
    last = steps[-1] if steps else {}
    want = -last["signal"] if "signal" in last else last.get("exit", 0)
    if status != want:
        raise ScriptError(f"{path}: exit status {status}, wanted {want}")


def main(argv):
    try:
        if argv[:1] == ["--self-test"]:
            for path in argv[1:] or [os.path.join(FIXTURES, n + ".agentscript") for n in SELF_TEST]:
                self_test_one(path)
                sys.stdout.write(f"ok {os.path.relpath(path)}\n")
            return 0
        script, bindings = parse(argv)
        signals.signal(signals.SIGPIPE, signals.SIG_DFL)
        replay(load(script), bindings)
    except (ScriptError, OSError) as error:
        sys.stderr.write(f"fake-agent: {error}\n")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
