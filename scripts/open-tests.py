#!/usr/bin/env python3
"""Names the tests a Swift Testing event stream started and never ended.

Usage:
  open-tests.py <events.jsonl>         prints one line per test still running, oldest first
  open-tests.py --path-in <command>    prints the event stream a helper's command line names
  open-tests.py --self-test

A test helper that stops making progress shows only idle threads in its stacks: a test
awaiting something that never comes holds no thread. The event stream (`swift test
--experimental-event-stream-output`, version 0) says which tests started and which ended,
so the gate's watchdog names the ones that never ended (docs/technical/testing.md).
Exit status: 0 the stream was read (whether or not a test is open), 1 it could not be read.
"""
import json
import os
import sys

FLAG = " --experimental-event-stream-output "


def open_tests(lines):
    """(seconds since the run started, test id) of each test case started and never ended."""
    started = {}
    first = None
    for line in lines:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if not isinstance(record, dict) or record.get("kind") != "event":
            continue
        payload = record.get("payload")
        if not isinstance(payload, dict) or not isinstance(payload.get("instant"), dict):
            continue
        kind = payload.get("kind")
        test = payload.get("testID")
        when = payload["instant"].get("since1970")
        if test is not None and not isinstance(test, str):
            continue
        if isinstance(when, bool) or not isinstance(when, (int, float)):
            continue
        first = when if first is None else first
        # A parameterised test reports its cases; its id is the same for each.
        if kind in ("testStarted", "testCaseStarted") and test:
            started[(test, kind == "testCaseStarted")] = when
        elif kind == "testEnded" and test:
            started.pop((test, False), None)
        elif kind == "testCaseEnded" and test:
            started.pop((test, True), None)
    found = {}
    for (test, _), when in started.items():
        if is_function(test):
            found[test] = min(found.get(test, when), when)
    return sorted(((round(when - first, 1), test) for test, when in found.items()), key=lambda item: (item[0], item[1]))


def is_function(test):
    """A test function's id, not a suite's (`M.Outer/Inner` is a nested suite): its last part
    is a source location (`F.swift:1:2`) or its name has an argument list (`a()`)."""
    last = test.rsplit("/", 1)[-1]
    parts = last.rsplit(":", 2)
    located = len(parts) == 3 and parts[0].endswith(".swift") and parts[1].isdigit() and parts[2].isdigit()
    return "/" in test and (located or "(" in test)


def path_in(command):
    """The file after the event-stream flag on a helper's command line, which may hold
    spaces. SwiftPM puts the test bundle after it: the longest prefix that is a file wins,
    and without one the text up to the next ` --`."""
    if FLAG not in command:
        return None
    rest = command.split(FLAG, 1)[1]
    candidates = [rest[:index] for index in range(len(rest), 0, -1) if index == len(rest) or rest[index] == " "]
    for candidate in candidates:
        if os.path.isfile(candidate):
            return candidate
    return rest.split(" --", 1)[0].strip() or None


def event(kind, test, when):
    return json.dumps({"kind": "event", "version": 0,
                       "payload": {"kind": kind, "testID": test, "instant": {"since1970": when}}})


def self_test():
    a, b, c = "M.S/a()/F.swift:1:2", "M.S/b()/F.swift:3:4", "M.S/c(x:)/F.swift:5:6"
    lines = [
        json.dumps({"kind": "event", "version": 0, "payload": {"kind": "runStarted", "instant": {"since1970": 100.0}}}),
        event("testStarted", "M.S", 100.0),
        event("testStarted", a, 101.0),
        event("testStarted", b, 102.5),
        event("testStarted", c, 103.0),
        event("testCaseStarted", c, 103.0),
        event("testCaseEnded", c, 103.5),
        event("testCaseStarted", c, 104.0),
        event("testEnded", a, 105.0),
        "not json",
        json.dumps({"kind": "test", "payload": {}}),
        "[]",
    ]
    assert open_tests(lines) == [(2.5, b), (3.0, c)], open_tests(lines)
    lines += [event("testCaseEnded", c, 106.0), event("testEnded", c, 106.0), event("testEnded", b, 107.0)]
    assert open_tests(lines) == [], open_tests(lines)
    assert open_tests([]) == []
    # Malformed records are skipped, not trusted: a payload or instant that is no object, an
    # id that is no string, a time that is a boolean.
    bad = [
        json.dumps({"kind": "event", "payload": []}),
        json.dumps({"kind": "event", "payload": {"kind": "testStarted", "testID": a, "instant": 5}}),
        json.dumps({"kind": "event", "payload": {"kind": "testStarted", "testID": 7, "instant": {"since1970": 1.0}}}),
        json.dumps({"kind": "event", "payload": {"kind": "testStarted", "testID": a, "instant": {"since1970": True}}}),
        "null",
    ]
    assert open_tests(bad) == [], open_tests(bad)
    # A nested suite started and never ended is not a test.
    nested = [event("testStarted", "M.Outer/Inner", 1.0), event("testStarted", a, 2.0)]
    assert open_tests(nested) == [(1.0, a)], open_tests(nested)
    assert is_function("M.S/x()/F.swift:1:2") and is_function("M.S/c(x:)")
    assert not is_function("M.Outer/Inner") and not is_function("M.S") and not is_function("M.S/F.swift:a:2")
    # A stream path with spaces, followed by the bundle SwiftPM names after it.
    import tempfile
    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "a b", "event stream.jsonl")
        os.makedirs(os.path.dirname(path))
        open(path, "w").close()
        command = f"/x/helper --test-bundle-path /b/T{FLAG}{path} /b/T --testing-library swift-testing"
        assert path_in(command) == path, path_in(command)
    assert path_in("/x/helper --filter T") is None
    assert path_in(f"/x/helper{FLAG}/no such/file.jsonl --testing-library x") == "/no such/file.jsonl"
    print("open-tests: self-test OK")


def main(argv):
    if argv[1:] == ["--self-test"]:
        self_test()
        return 0
    if len(argv) == 3 and argv[1] == "--path-in":
        path = path_in(argv[2])
        if path:
            print(path)
        return 0 if path else 1
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        with open(argv[1], encoding="utf-8", errors="replace") as stream:
            found = open_tests(stream.read().splitlines())
    except OSError as error:
        print(f"open-tests: {error}", file=sys.stderr)
        return 1
    for seconds, test in found:
        print(f"{test} (started {seconds} s into the run)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
