#!/usr/bin/env -S python3 -I
"""Replays an .agentscript as a real executable: a stand-in for `claude` or `codex`.

The format is described in Tests/MCHostTests/Fixtures/agentscript/README.md and matches
Tests/MCHostTests/Support/Drive/AgentScript.swift. The client's lines arrive on stdin;
`send` lines go to stdout; `delayMs` really sleeps here. Always run it isolated:

    python3 -I scripts/fake-agent.py --script PATH [--var NAME=VALUE ...] [agent arguments ...]
    python3 -I scripts/fake-agent.py --self-test [PATH ...]   (default: every fixture, plus endings)

The script may also come from $FAKE_AGENT_SCRIPT. Arguments it does not know are the
agent's own and are ignored, except `--session-id X` / `--resume X`, which set ${SESSION}.
${CWD} is the working directory. An idle script (one past its last step) exits 0 when its
input closes.

Exit codes of its own: 2 a malformed script, 3 a mismatch (both lines on stderr), 4 input
closed while a line was still expected. An unbound ${name} is reported on stderr and sent
as written, as ScriptedTransport does.
"""

import json
import math
import os
import re
import queue
import signal as signals
import subprocess
import sys
import tempfile
import threading
import time
import uuid

ACTIONS = {"comment", "expect", "expectAny", "send", "sendRaw", "oversized", "exit", "signal"}
MODIFIERS = {"capture", "delayMs", "stderr"}
SIGNALS = {1, 2, 9, 15}
NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
FIXTURES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Tests", "MCHostTests", "Fixtures", "agentscript")
# Built-in cases the fixtures may not cover: each way a process can end.
SELF_TEST_ENDINGS = {
    "signal-kill": ['{"comment":"dies of SIGKILL"}', '{"send":{"bye":true}}', '{"signal":9}'],
    "signal-term": ['{"comment":"dies of SIGTERM"}', '{"signal":15}'],
    "exit-status": ['{"expectAny":true}', '{"exit":7,"stderr":"self-test stderr\\n"}'],
}
SELF_TEST_TIMEOUT = 10
EXIT_MALFORMED, EXIT_MISMATCH, EXIT_EARLY_EOF = 2, 3, 4


class ScriptError(Exception):
    pass


def no_constants(name):
    raise ValueError(f"{name} is not JSON")


def strict_json(text):
    """JSON as Swift's JSONDecoder reads it: NaN and Infinity are refused."""
    return json.loads(text, parse_constant=no_constants)


def is_int(value, low, high):
    """An integral JSON number in range. Swift reads every number as a Double, so 9 and 9.0
    are the same; 9.5, 1e400 and true are not integers."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return False
    if isinstance(value, float) and not (math.isfinite(value) and value.is_integer()):
        return False
    return low <= value <= high


def check_modifiers(step, action, fail):
    if "capture" in step and action not in ("expect", "expectAny"):
        fail("capture only follows expect or expectAny")
    if "delayMs" in step and action not in ("send", "sendRaw", "oversized"):
        fail("delayMs only goes with send, sendRaw or oversized")
    if "stderr" in step and action not in ("exit", "signal"):
        fail("stderr only goes with exit or signal")
    if "delayMs" in step and not is_int(step["delayMs"], 0, 600000):
        fail("delayMs must be an integer from 0 to 600000")
    if "stderr" in step and not isinstance(step["stderr"], str):
        fail("stderr must be a string")
    capture = step.get("capture", {})
    if not isinstance(capture, dict) or not all(NAME.match(k) and isinstance(v, str) and v for k, v in capture.items()):
        fail("capture must map names to paths")


def check_step(step, number):
    """The same rules, and messages, as ScriptParser in AgentScript.swift."""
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
    check_modifiers(step, action, fail)
    value = step[action]
    rules = {
        "comment": (isinstance(value, str), "comment must be a string"),
        "sendRaw": (isinstance(value, str), "sendRaw must be a string"),
        "expectAny": (value is True, "expectAny must be true"),
        "exit": (is_int(value, 0, 255), "exit must be an integer from 0 to 255"),
        "signal": (is_int(value, 1, 31) and int(value) in SIGNALS, "signal must be HUP (1), INT (2), KILL (9) or TERM (15)"),
        "oversized": (is_int(value, 1, 1 << 30), "oversized must be an integer from 1 to 1073741824"),
    }
    ok, message = rules.get(action, (True, ""))
    if not ok:
        fail(message)
    return step


def load(path):
    with open(path, encoding="utf-8") as handle:
        lines = handle.read().split("\n")
    if len(lines) > 1 and lines[-1] == "":
        lines.pop()
    steps = []
    for number, line in enumerate(lines, 1):
        try:
            step = strict_json(line)
        except ValueError:
            raise ScriptError(f"line {number}: not a JSON object")
        steps.append(check_step(step, number))
    ends = [i for i, s in enumerate(steps) if "exit" in s or "signal" in s]
    if ends and ends[0] < len(steps) - 1:
        raise ScriptError(f"line {ends[0] + 2}: nothing may follow exit or signal")
    return steps


def compact(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True, ensure_ascii=False)


def plain(value):
    if isinstance(value, str):
        return value
    if isinstance(value, float) and value == int(value):
        return str(int(value))
    return compact(value)


def splice(text, bindings, missing):
    """`${name}` spliced in as text; `$${` is a literal `${`; unbound names stay as written."""
    out, i = [], 0
    while True:
        start = text.find("${", i)
        if start < 0:
            break
        if start > i and text[start - 1] == "$":
            out.append(text[i:start - 1] + "${")
            i = start + 2
            continue
        end = text.find("}", start + 2)
        if end < 0:
            break
        name = text[start + 2:end]
        out.append(text[i:start])
        if name in bindings:
            out.append(plain(bindings[name]))
        else:
            out.append(text[start:end + 1])
            missing.add(name)
        i = end + 1
    return "".join(out) + text[i:]


def substitute(value, bindings, missing):
    if isinstance(value, str):
        if value.startswith("${") and value.endswith("}") and value[2:-1] in bindings:
            return bindings[value[2:-1]]
        return splice(value, bindings, missing)
    if isinstance(value, list):
        return [substitute(v, bindings, missing) for v in value]
    if isinstance(value, dict):
        return {k: substitute(v, bindings, missing) for k, v in value.items()}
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


def report(missing, number):
    for name in sorted(missing):
        sys.stderr.write(f"step {number}: unbound variable {name}\n")
    sys.stderr.flush()


def emit(text, delay_ms):
    if delay_ms:
        time.sleep(delay_ms / 1000)
    sys.stdout.write(text + "\n")
    sys.stdout.flush()


def fail_mismatch(message):
    sys.stderr.write(message + "\n")
    sys.exit(EXIT_MISMATCH)


def receive(step, number, bindings):
    """Reads one client line and checks it against an expect or expectAny step."""
    raw = sys.stdin.readline()
    if not raw:
        sys.stderr.write(f"step {number}: input closed before the expected line\n")
        sys.exit(EXIT_EARLY_EOF)
    try:
        line = strict_json(raw)
    except ValueError:
        line = raw.rstrip("\n")
    if "expect" in step:
        missing = set()
        pattern = substitute(step["expect"], bindings, missing)
        report(missing, number)
        if not matches(pattern, line):
            fail_mismatch(f"step {number}: expected {compact(pattern)} got {compact(line)}")
    for name, path in sorted(step.get("capture", {}).items()):
        try:
            bindings[name] = lookup(path, line)
        except KeyError:
            fail_mismatch(f"step {number}: capture {name}: no {path} in {compact(line)}")


def finish(step):
    sys.stderr.write(step.get("stderr", ""))
    sys.stderr.flush()
    if "signal" in step:
        number = int(step["signal"])
        if number != signals.SIGKILL:
            # SIGKILL cannot be caught, so it has no handler to reset (signal() raises EINVAL).
            signals.signal(number, signals.SIG_DFL)
        os.kill(os.getpid(), number)
    sys.exit(int(step["exit"]) if "exit" in step else 1)


def replay(steps, bindings):
    for number, step in enumerate(steps, 1):
        delay, missing = step.get("delayMs", 0), set()
        if "expect" in step or "expectAny" in step:
            receive(step, number, bindings)
        elif "send" in step:
            line = json.dumps(substitute(step["send"], bindings, missing), separators=(",", ":"), ensure_ascii=False)
            report(missing, number)
            emit(line, delay)
        elif "sendRaw" in step:
            line = substitute(step["sendRaw"], bindings, missing)
            report(missing, number)
            emit(line, delay)
        elif "oversized" in step:
            emit("x" * int(step["oversized"]), delay)
        elif "exit" in step or "signal" in step:
            finish(step)
    # An idle script ends as an idle agent does: when its input closes.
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


# MARK: Self-test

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
    missing = set()
    line = fill(substitute(pattern, bindings, missing))
    if missing:
        raise ScriptError("unbound variable " + ", ".join(sorted(missing)))
    for name, path in sorted(capture.items()):
        node, parts = line, path.split(".")
        for part in parts[:-1]:
            node = node.setdefault(part, {})
        node.setdefault(parts[-1], f"self-test-{name}")
        bindings[name] = lookup(path, line)
    return line


def start_reader(agent):
    """Agent stdout lines on a queue, so every read can time out. `None` marks the end."""
    lines = queue.Queue()

    def pump():
        for line in agent.stdout:
            lines.put(line.rstrip("\n"))
        lines.put(None)
    threading.Thread(target=pump, daemon=True).start()
    return lines


def read_line(lines):
    try:
        line = lines.get(timeout=SELF_TEST_TIMEOUT)
    except queue.Empty:
        raise ScriptError(f"no line from the agent within {SELF_TEST_TIMEOUT} s")
    if line is None:
        raise ScriptError("the agent closed its output early")
    return line


def check_sent(step, got, bindings):
    """Whether the agent's line is what the step sends, under the client's own bindings."""
    missing = set()
    if "send" in step:
        want = substitute(step["send"], bindings, missing)
        try:
            ok = bool(got) and strict_json(got) == want
        except ValueError:
            ok = False
    elif "sendRaw" in step:
        want = substitute(step["sendRaw"], bindings, missing)
        ok = got == want
    else:
        want, ok = f"{step['oversized']} bytes", len(got) == int(step["oversized"])
    if missing:
        raise ScriptError("unbound variable " + ", ".join(sorted(missing)))
    return ok, want


def converse(agent, steps, bindings, path):
    lines = start_reader(agent)
    for number, step in enumerate(steps, 1):
        if "expect" in step or "expectAny" in step:
            line = synthesize(step.get("expect", {}), step.get("capture", {}), bindings)
            agent.stdin.write(json.dumps(line) + "\n")
            agent.stdin.flush()
        elif "send" in step or "sendRaw" in step or "oversized" in step:
            got = read_line(lines)
            ok, want = check_sent(step, got, bindings)
            if not ok:
                raise ScriptError(f"{path} step {number}: wanted {want!r} got {got[:200]!r}")


def self_test_one(path):
    """Runs this file as the agent for `path` and plays the client from the same script."""
    steps = load(path)
    bindings = {"SESSION": "self-test-session", "CWD": os.getcwd()}
    agent = subprocess.Popen(
        [sys.executable, "-I", os.path.abspath(__file__), "--script", path, "--session-id", bindings["SESSION"]],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        converse(agent, steps, bindings, path)
        agent.stdin.close()
        status = agent.wait(timeout=SELF_TEST_TIMEOUT)
    except (subprocess.TimeoutExpired, OSError) as error:
        raise ScriptError(f"{path}: {error}")
    finally:
        if agent.poll() is None:
            agent.kill()
            agent.wait()
    last = steps[-1] if steps else {}
    want = -last["signal"] if "signal" in last else last.get("exit", 0)
    if status != want:
        raise ScriptError(f"{path}: exit status {status}, wanted {want}")


def fixture_paths():
    """Every .agentscript under the fixture folder."""
    found = []
    for folder, _, files in os.walk(FIXTURES):
        found += [os.path.join(folder, name) for name in files if name.endswith(".agentscript")]
    if not found:
        raise ScriptError(f"no .agentscript under {FIXTURES}")
    return sorted(found)


def self_test_endings():
    with tempfile.TemporaryDirectory(prefix="fake-agent-") as folder:
        for name, lines in sorted(SELF_TEST_ENDINGS.items()):
            path = os.path.join(folder, name + ".agentscript")
            with open(path, "w", encoding="utf-8") as handle:
                handle.write("\n".join(lines) + "\n")
            self_test_one(path)
            sys.stdout.write(f"ok {name}\n")


def main(argv):
    try:
        if argv[:1] == ["--self-test"]:
            for path in argv[1:] or fixture_paths():
                self_test_one(path)
                sys.stdout.write(f"ok {os.path.relpath(path)}\n")
            if not argv[1:]:
                self_test_endings()
            return 0
        script, bindings = parse(argv)
        signals.signal(signals.SIGPIPE, signals.SIG_DFL)
        replay(load(script), bindings)
    except (ScriptError, OSError) as error:
        sys.stderr.write(f"fake-agent: {error}\n")
        return EXIT_MALFORMED
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
