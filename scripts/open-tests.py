#!/usr/bin/env python3
"""Names the tests a Swift Testing event stream started and never ended.

Usage:
  open-tests.py <events.jsonl>   prints one line per test still running, oldest first
  open-tests.py --self-test

A test helper that stops making progress shows only idle threads in its stacks: a test
awaiting something that never comes holds no thread. The event stream (`swift test
--experimental-event-stream-output`, version 0) says which tests started and which ended,
so the gate's watchdog names the ones that never ended (docs/technical/testing.md).
Exit status: 0 the stream was read (whether or not a test is open), 1 it could not be read.
"""
import json
import sys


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
        payload = record.get("payload") or {}
        kind = payload.get("kind")
        test = payload.get("testID")
        when = (payload.get("instant") or {}).get("since1970")
        if not isinstance(when, (int, float)):
            continue
        first = when if first is None else first
        # A parameterised test reports its cases; its id is the same for each.
        if kind in ("testStarted", "testCaseStarted") and test:
            started[(test, kind == "testCaseStarted")] = when
        elif kind == "testEnded" and test:
            started.pop((test, False), None)
        elif kind == "testCaseEnded" and test:
            started.pop((test, True), None)
    # A suite's id has no "/": only tests (and their cases) are named.
    found = {}
    for (test, _), when in started.items():
        if "/" in test:
            found[test] = min(found.get(test, when), when)
    return sorted(((round(when - first, 1), test) for test, when in found.items()), key=lambda item: (item[0], item[1]))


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
    print("open-tests: self-test OK")


def main(argv):
    if argv[1:] == ["--self-test"]:
        self_test()
        return 0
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
