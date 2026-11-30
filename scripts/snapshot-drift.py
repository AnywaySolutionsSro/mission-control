#!/usr/bin/env python3
"""Reads a `swift test` log and says whether every failure was a snapshot mismatch.

Usage:
  snapshot-drift.py <log>      prints a `--filter` for the failed snapshot tests
  snapshot-drift.py --self-test

Exit status: 0 nothing failed, 3 only snapshot mismatches failed (the filter is printed),
1 anything else failed or the log does not say how the run ended.

Under load, a whole-target run sometimes lays out an AppKit text field at the line
height of another font (docs/technical/testing.md, "Snapshot drift under load"). The
gate runs the tests this prints once more, alone, and passes them only if they match.
"""
import re
import sys

ISSUE = re.compile(r"✘ Test (.+?) recorded an issue")
SNAPSHOT = re.compile(r'↳ Snapshot ".*" does not match reference\.')
# A test process that died: its other tests never reported, whatever the rest says.
CRASH = re.compile(r"Exited with (unexpected )?signal|Fatal error:|terminating due to uncaught|Test process crashed")
RUN_END = re.compile(r"Test run with \d+ tests? in \d+ suites? (passed|failed)")
# A parameterised case names its function last: "… to foo(x:)".
CASE = re.compile(r"(?:.* to )?([A-Za-z_][A-Za-z0-9_]*\([A-Za-z0-9_:]*\))")


def classify(lines):
    """(status, test names): status is "clean", "snapshots" or "other"."""
    names, other = [], False
    ended = failed = False
    for index, line in enumerate(lines):
        if CRASH.search(line):
            other = True
        end = RUN_END.search(line)
        if end:
            ended = True
            failed = failed or end.group(1) == "failed"
        issue = ISSUE.search(line)
        if not issue or "known issue" in line:
            continue
        following = lines[index + 1] if index + 1 < len(lines) else ""
        name = CASE.fullmatch(issue.group(1).strip())
        if SNAPSHOT.search(following) and name:
            if name.group(1) not in names:
                names.append(name.group(1))
        else:
            other = True
    if not ended or other or (failed and not names):
        return "other", []
    return ("snapshots", names) if names else ("clean", [])


def test_filter(names):
    return "|".join(re.escape(name) for name in names)


def self_test():
    snap = [
        "✘ Test theAddFlow() recorded an issue at A.swift:1:2: Issue recorded",
        '↳ Snapshot "settings-add-dark" does not match reference.',
        "✘ Test theAddFlow() recorded an issue at A.swift:1:2: Issue recorded",
        '↳ Snapshot "settings-add-light" does not match reference.',
        "◇ Test other() started.✘ Test notes() recorded an issue at B.swift:3:4: Issue recorded",
        '↳ Snapshot "notes-dark" does not match reference.',
        "✘ Test run with 10 tests in 2 suites failed after 1.0 seconds with 4 issues (including 1 known issue).",
    ]
    assert classify(snap) == ("snapshots", ["theAddFlow()", "notes()"]), classify(snap)
    assert test_filter(["theAddFlow()", "notes()"]) == r"theAddFlow\(\)|notes\(\)"
    expectation = snap[:2] + [
        "✘ Test sum() recorded an issue at C.swift:5:6: Expectation failed: 1 == 2",
        "↳ 1 == 2 → false",
    ] + snap[-1:]
    assert classify(expectation)[0] == "other"
    known = ["✘ Test flaky() recorded a known issue at D.swift:1:1: Known issue",
             "━ Test run with 3 tests in 1 suite passed after 1.0 seconds with 1 known issue."]
    assert classify(known) == ("clean", [])
    # A crash leaves no end of the run; a failed run without a recorded issue is not drift.
    assert classify(snap[:2])[0] == "other"
    assert classify(["✘ Test run with 3 tests in 1 suite failed after 1.0 seconds with 1 issue."])[0] == "other"
    assert classify(snap + ["error: Exited with unexpected signal code 11"])[0] == "other"
    case = ["✘ Test case passing 1 argument x → 1 to shows(x:) recorded an issue at E.swift:1:1: Issue recorded",
            '↳ Snapshot "x-dark" does not match reference.',
            "✘ Test run with 1 test in 1 suite failed after 1.0 seconds with 1 issue."]
    assert classify(case) == ("snapshots", ["shows(x:)"]), classify(case)
    print("snapshot-drift: self-test OK")


def main(argv):
    if argv[1:] == ["--self-test"]:
        self_test()
        return 0
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8", errors="replace") as log:
        status, names = classify(log.read().splitlines())
    if status == "clean":
        return 0
    if status == "other":
        return 1
    print(test_filter(names))
    return 3


if __name__ == "__main__":
    sys.exit(main(sys.argv))
