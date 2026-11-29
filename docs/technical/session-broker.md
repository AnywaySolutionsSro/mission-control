# Session broker: journal, wire and replay contract

> This area is being rebuilt. The tmux engine is replaced by structured drivers and a durable
> per-session broker; see `docs/superpowers/specs/2026-11-29-structured-sessions-design.md`
> (§6a and §7a). Today the code holds the journal, the wire types, the paths, the replay
> contract and the broker process, `octopod-agentd`. Nothing in the app starts a broker yet:
> the host's side (`BrokerTransport`, the launcher and the scanner) is a later change.

The broker's code is in `Sources/MCHost/Broker/`. It is protocol-agnostic: it never parses an
agent's line. The only thing it looks at is whether a line starts with a given prefix.

| File | Types |
|---|---|
| `Sources/MCHost/Drive/ReplayingTransport.swift` | `JournalRecord`, `TransportReplay`, `ReplayingTransport` (protocol), `AgentExit: Codable` |
| `Sources/MCHost/Broker/Journal.swift` | `Journal`, `JournalLimits`, `JournalFailure` |
| `Sources/MCHost/Broker/JournalSegments.swift` | `JournalFiles` (protocol), `SystemJournalFiles`, `JournalFileName`, `JournalSegment`, `SeqRanges` |
| `Sources/MCHost/Broker/JournalReader.swift` | `JournalReader`, `JournalScan`, `JournalFileScan`, `JournalEntry` |
| `Sources/MCHost/Broker/BrokerWire.swift` | `HostToBroker`, `BrokerToHost`, `BrokerWelcome`, `BrokerDegradation`, `BrokerProtocol`, `BrokerLine` |
| `Sources/MCHost/Broker/BrokerPaths.swift` | `BrokerPaths`, `BrokerPathError` |
| `Sources/MCHost/Broker/BrokerMeta.swift` | `BrokerMeta` |
| `Sources/MCHost/Broker/BrokerArguments.swift` | `BrokerArguments`, `BrokerArgumentError` |
| `Sources/MCHost/Broker/BrokerMain.swift` | `BrokerMain`, `BrokerSystem`, `BrokerStartFailure` |
| `Sources/MCHost/Broker/BrokerDetach.swift` | `BrokerDetach` |
| `Sources/MCHost/Broker/AgentBroker.swift` | `AgentBroker`, `BrokerPeer`, `BrokerRefusal`, `BrokerStatus` |
| `Sources/MCHost/Broker/AgentBroker+Host.swift` | `AgentBroker.attach`, `handle`, `detach`; `BrokerInput` |
| `Sources/MCHost/Broker/BrokerServer.swift` | `BrokerServer`, `BrokerChannel`, `BrokerSocket`, `BrokerSocketError` |
| `Sources/MCHost/Broker/BrokerPower.swift` | `BrokerPower`, `BrokerClock` |
| `Sources/octopod-agentd/main.swift` | the executable: ignores `SIGPIPE`, calls `BrokerMain.run` |

## Replay contract

`ReplayingTransport` is an `AgentTransport` with one more method, `replay()`. It returns a
`TransportReplay` when the transport attached to an agent that was already running, and nil
for a fresh launch.

- `records` are the kept `JournalRecord`s, oldest first, each once.
- `gaps` are the sequence numbers that are no longer kept.
- `exit` is the `AgentExit`, when the agent has ended.

A `JournalRecord` is `{seq, dir, at, id?, line}`. `seq` starts at 1 and grows by one. `dir` is
`in` (the agent wrote it) or `out` (it was written to the agent). `at` is stored in
milliseconds since 1970, and `JournalRecord.init` rounds to the millisecond, so a record read
back equals the one that was journaled. `id` is the write's id. `line` is the agent's bytes,
Base64 in JSON, so any byte sequence survives.

## Journal

One `Journal` belongs to one session. It is `~Copyable`: two copies would give the same number
to different records. It lives in a folder of its own, mode 0700; its files are 0600. `Journal.init` makes the folder when it is missing and throws `.insecureDirectory` when
the folder is a link, belongs to another user or can be entered by others.

Files, all JSON Lines:

| Name | Holds |
|---|---|
| `journal-<first seq>.jsonl` | essential records, in segments of `JournalLimits.segmentBytes` (4 MiB) |
| `stream-<first seq>.jsonl` | ephemeral records, in segments of a quarter of the ring at most |
| `pinned-<N>.jsonl` | a copy of records 1 to N: the pinned handshake |

The number in a name has 19 digits. Names that do not match exactly are ignored, so
`meta.json` can share the folder.

### Appending

`append(_:line:id:)` gives the record the next number and writes it before it returns. The
caller delivers the line only after that.

- A record is **ephemeral** when the agent wrote it, it has no write id and its line starts
  with one of the `ephemeralPrefixes`. Everything else is **essential**.
- At `essentialBytes` (64 MiB on disk, the pinned copy included) an essential append throws
  `.full`. Nothing is dropped to make room.
- A write to the agent (`.hostToAgent`) may pass that cap by up to one `segmentBytes`. So an
  interrupt or an approval answer still gets through when the agent's output has filled the
  journal. Past the reserve it throws `.full` too.
- The ephemeral ring holds `ephemeralBytes` (8 MiB). After an ephemeral append its oldest
  segments are removed while it is over that size. The segment being written stays.
- A line over `maxLineBytes` (8 MiB) throws `.lineTooLarge(bytes:)`.
- A write id that is already journaled throws `.duplicateWrite(seq:)` with the number it was
  journaled at. Nothing is written twice.
- Sequence numbers end at `JournalFileName.maxSeq` (2^53). The last one is kept for the exit;
  before it, `append` throws `.full`.
- A failed write throws `.io(errno:)`. The number is not used up: the next record gets it. The
  segment may now end in half a line, so the journal never writes to it again. The next record
  starts a new file.
- `contains(writeId:)` returns the number a write id was journaled at. The journal remembers
  the newest 16 384 ids.
- `finish(_:)` writes the `AgentExit` as the last entry, with a number of its own. It is
  written even at the cap, and its `stderrTail` is cut to 16 KiB so the entry always fits.
  After it, `append` throws `.finished` and `checkpoint` drops nothing.

Sizes are bytes on disk. A line is Base64 there, so it takes about 4/3 of its length.

`SystemJournalFiles.append` does not call `fsync`. A record survives the broker and the app.
It does not survive a power loss, which ends the agent too.

### Compaction

- `pin(through:)` copies records 1 to N into `pinned-<N>.jsonl`. The pin only grows and never
  passes `lastSeq`. When the copy cannot be written, the pin stays pending: the next
  `checkpoint` tries again, and until it succeeds the segments that hold those records are
  kept.
- `checkpoint(through:)` removes every whole segment, of both streams, whose records are all
  at or before the given number. It returns the numbers that went, without the pinned ones.
  A segment that cannot be removed stays.
- Before the segment with the last record goes, the journal makes an empty
  `journal-<lastSeq + 1>.jsonl`. Its name is how a journal opened later knows the last number.
  When that file cannot be made, the segment with the last record stays.
- A checkpoint also removes what nothing needs any more: an empty file once a later number
  exists, and a pinned copy that a complete, newer one replaced. `Journal.init` removes the
  same leftovers of an earlier owner.

### Reading

`records(after:)` reads the kept records after a number from disk, and returns them with the
gaps up to `lastSeq`. A gap is every number that is not there: dropped by a checkpoint, dropped
from the ring, or lost. The exit's own number is not a gap.

`JournalReader.read(directory:limits:)` reads the journal of a broker that is gone. It never
throws, and returns nil when the folder is not a private directory of this user or holds no
journal file.

Both use `JournalScan`:

- A last line without its newline is a write that never finished. It is ignored. Nobody was
  ever given that record.
- A complete line is **corrupt** when it does not decode, when its number is not above the one
  before it or is below the number in the file's name, or when its line is over the limit.
- A corrupt line in a segment ends the replay at that number: later records are not returned
  and are reported as a gap. `Journal.records` and `Journal.init` throw `.damaged(seq:)`
  instead, so a live broker never serves or continues a damaged journal.
- A corrupt pinned copy only loses its own records.
- A file is opened with `O_NOFOLLOW` and must be a regular file of this user, when it is
  read and when it is created. In
  `JournalReader`, a segment that cannot be read counts as corrupt from its first number.
- A scan reads at most `JournalScan.budget(limits)` bytes. `JournalReader` stops there. A
  `Journal` throws `.damaged(seq:)` when its files hold more.
- `records(after:)` accepts any number: one above `lastSeq` returns nothing.

## Wire between host and broker

JSON Lines, protocol version 1 (`BrokerProtocol.supported`). Each line is an object with one
key, the message's name, and its fields inside:

```
{"hello":{"afterSeq":41,"build":"1.4.0","protocols":[1]}}
{"record":{"at":1796000000123,"dir":"out","id":"…","line":"…","seq":7}}
{"ping":{}}
```

| `HostToBroker` | `BrokerToHost` |
|---|---|
| `hello {protocols, build, afterSeq?}` | `welcome {protocol, build, sessionId, agent?, firstSeq, lastSeq, agentRunning}`, `busy`, `unsupported {protocols}` |
| `write {id, line}` | `written {id, seq}`, `refused {id, reason}` |
| `checkpoint {seq}`, `pin {seq}` | `record {…}`, `gap {from, to}` |
| `closeInput`, `stop {graceMs}`, `ping` | `degraded {reason}`, `recovered`, `exited {exit, seq}`, `pong` |

- An object without a known name decodes as `.unknown`, and so does an unknown
  `BrokerDegradation`. Unknown fields are ignored.
- A known message with a missing or invalid field does not decode, and neither does an object
  with two known names. Numbers are checked: sequence numbers are not negative and not above
  `JournalFileName.maxSeq`, a `gap` is a range, `graceMs` is 0 to 600 000, a build name is 1 to 64 of `A-Z a-z 0-9 . _ + -`, and a
  `welcome` names a UUID.
- `BrokerLine` frames the lines. It follows `LineCodec`'s rules (UTF-8, no byte-order mark, no
  NUL) with a bound the caller sets: `BrokerLine.maxBytes(lineBytes:)` is the Base64 length of
  the longest agent line plus 128 KiB. Dates other than a record's `at` keep full precision,
  so a `ProcessIdentity` read back still matches.

## Paths and `meta.json`

`BrokerPaths(dataRoot:)` names the brokers' files:

- `folder(_:)` is `<root>/agents/<sessionId>`. The id must be a UUID in text form.
- `socket(_:)` is `<root>/agents/<first 12 hex digits>.sock`. It throws `.socketPathTooLong`
  above 103 bytes.
- `meta(_:)` is `<root>/agents/<sessionId>/meta.json`.
- `installedBinary(build:)` is `<root>/bin/octopod-agentd-<build>`. Bytes that are not allowed
  in a build name become `_`.

`BrokerMeta` is what a broker writes about itself: session id, build, protocol, its own
`ProcessIdentity`, the agent's, the agent's executable, the journal version and `final`.

- `write(to:)` replaces the file through a temporary file and a rename, mode 0600.
- `read(_:expecting:)` returns nil unless the folder is a private directory named after the
  session, the file is a regular file of this user of at most 16 KiB, it names that same
  session, and it is valid: a build name, protocol and journal version of at least 1, an
  absolute executable path, and process and group ids above 1.

## The broker process: `octopod-agentd`

One process per session. It owns the agent's process and the journal, and it goes on when the
app quits, crashes or is updated.

### Arguments

```
octopod-agentd --session <uuid> --data-root <path> --agent <path> --cwd <path>
               [--arg <argument>]… [--ephemeral <base64 prefix>]… [--keep-awake] [--detach]
```

`BrokerArguments.parse` reads the argument array and nothing else: no environment variable
and no stdin configures a broker.

- Every option but the two flags takes the argument after it, whatever that is. So an agent
  argument such as `--detach` is passed as `--arg --detach` and stays an argument.
- An unknown option is refused. There is no option that names an address or a port.
- `--session` must be a UUID. The three paths must be absolute and plain: no `.` or `..`
  part, no doubled or trailing slash, no control character, at most 1 023 bytes.
- The data folder is refused when the session's socket path would not fit `sun_path`.
- At most 1 024 agent arguments of 128 KiB each, and 16 ephemeral prefixes of 1 to 256 bytes.
- **The agent's environment is not in the array**, because every user of the Mac can read a
  process's arguments. The agent gets the broker's own environment, passed through
  `AgentEnvironment.scrubbed`. `parse` returns an empty `agent.environment`. Whoever starts
  the launcher gives it the environment the agent should have.

Exit statuses (`BrokerStatus`): 0; 64 for refused arguments; 70 when the agent could not be
started (the journal holds an exit that says so); 71 when launcher mode could not start the
broker; 73 when the data folder, the journal or the socket cannot be used; 75 when another
broker has the session or listens on its socket.

### Launcher mode

With `--detach`, `BrokerMain.run` starts the same executable again without `--detach`
(`BrokerDetach.relaunchDetached`) and returns 0 at once. The copy is started with
`posix_spawn` and an argument array:

- `POSIX_SPAWN_SETSID`: it leads a new session and process group, and has no terminal;
- stdin, stdout and stderr are `/dev/null`, and `POSIX_SPAWN_CLOEXEC_DEFAULT` closes every
  other descriptor;
- no signal is ignored or blocked because the launcher's parent ignored or blocked it;
- its working directory is `/`;
- its environment is the launcher's, scrubbed.

When the launcher exits, the copy is a child of launchd. Nothing that happens to the app
reaches it. The launcher does not wait for the copy: a broker that cannot start (status 73 or
75) is seen by its socket never appearing.

### Starting

`BrokerMain` does these steps in order, and stops with a status at the first that fails:

1. `<data>` and `<data>/agents` must be real directories of this user with mode 0700
   (`HostPaths.secureDirectory`; a missing one is made).
2. The session's folder is made 0700 (`JournalFiles.prepare`). A link is refused.
3. **One writer per folder.** It takes an exclusive `flock` on `broker.lock` in the folder
   (`HostLock`). The kernel drops the lock when the process ends, so a crashed broker leaves
   no stale lock. A second broker for the session exits with 75.
4. It opens the journal. A folder that already holds records is refused (73): a new agent's
   lines never follow another agent's in one journal. The host deletes a dead broker's folder
   before it starts a new one.
5. It binds the socket, mode 0600 (`BrokerServer.start`):
   - a socket file that nobody listens on is removed first;
   - one that another broker listens on is left alone, and the broker exits with 75. Two
     sessions whose ids share their first 12 hex digits therefore cannot share a socket;
   - anything else at the path is left alone (73).
6. It starts the agent with `SubprocessTransport`, and writes `meta.json`.

The socket is bound before the agent starts, so a broker that loses the socket has started
no agent. A connection that arrives before the agent has started waits for it
(`AgentBroker.ready`), so `welcome.agent` is never empty because of timing.

The broker never reads `meta.json`, so it never runs `agentExecutable` from it. It runs what
its arguments name.

### The agent's output

`AgentBroker.run` pulls one event at a time from the transport.

1. `Journal.append` writes the line.
2. Then the record is queued for the attached host, if there is one.

So a host is never sent a record that is not on disk. When the append fails:

| Failure | What happens |
|---|---|
| `.full` | `degraded(journalFull)`. The host should checkpoint at once, even in the middle of a turn. |
| `.io` with `ENOSPC` or `EDQUOT` | `degraded(diskFull)` |
| any other | `degraded(unknown)` |
| `.lineTooLarge` | the line is dropped: no record can hold it. This needs a journal limit below the transport's. |

While degraded, the broker does not ask the transport for the next line. The transport's
queue and then the pipe fill, and the agent's own writes block. Nothing is lost. The broker
tries the same line again every second (`AgentBroker.Limits.retryInterval`), and sends
`recovered` before the record once it is journaled. A host that attaches while the broker is
degraded is told so after its replay.

An `oversizedLine` event from the transport (a line over 8 MiB that the transport already
dropped) is not journaled and not reported.

**A slow host.** Each connection has a queue of bytes to write. While more than
`BrokerChannel.Limits.highWater` (4 MiB) wait in it, the broker does not read the agent. A
write that makes no progress for `sendTimeout` (10 s) closes the connection. The agent then
runs on unattended, and the host gets what it missed from the journal when it attaches again.

### Attaching

`BrokerServer` accepts on the socket.

- A peer whose uid is not this user's is closed before a byte is read (`getpeereid`).
- At most 4 connections are served at once.
- The first line must be a `hello`, within 10 s. Anything else closes the connection without
  an answer.
- Lines are bounded by `BrokerLine.maxBytes(lineBytes:)`. A line that is too long or does not
  decode closes that connection only. The agent runs on and a new host can attach.

`MCSocket`'s `LineConnection` is not used here: it stops at 1 MiB a line, and a broker's line
carries an agent line of up to 8 MiB. `BrokerChannel` is the broker's own bounded connection.
`BrokerChannel.connect(path:)` is the client end, and refuses a broker of another user.

`AgentBroker.attach` answers the `hello`:

| Case | Answer |
|---|---|
| no offered version is supported | `unsupported {protocols}`, then the connection is closed |
| a host is attached and its process is alive, or cannot be named | `busy`, then the connection is closed |
| a host is attached and its process is gone | the old connection is closed, and the new one is welcomed |
| otherwise | `welcome`, then the replay |

A host is detached when its connection ends. A host that reconnects straight after it closed
its socket can get `busy` for a moment, until the broker has seen the old connection end.

**The replay** follows the `welcome` in sequence order: every kept record after `afterSeq`,
with a `gap` wherever numbers are missing. Then `degraded` when that is the state, and
`exited` when the agent has ended.

- `afterSeq` above `lastSeq` means the host has another journal's numbers. It gets everything
  from the start, and sees from `welcome.lastSeq` that it must start over.
- A journal that cannot be read (`.damaged`) is never served. The host gets one `gap` for all
  of it, and live records after it.
- `attach` runs without a suspension. No record can be journaled between the moment the
  replay is read and the moment the host starts to get live records, so none is missed and
  none is sent twice.

A record the attached host wrote itself is not sent back to it. It is in the replay of a host
that attaches later.

### Writes

`write {id, line}` from the attached host:

1. A line with a newline is refused (`invalid line`): the agent would read two messages.
2. An id that is already journaled is not journaled or written again. The answer is
   `written` with the first number, or nothing more when the line is still on its way.
3. `Journal.append` writes it. A failure is `refused` with the reason (`disk full`,
   `journal full`, `line too large`, `agent exited`, `journal unavailable`), and nothing
   reaches the agent.
4. The line is queued for the agent's stdin. One task writes the queue in order, so a
   `stop`, a `ping` or a `checkpoint` is never held up by an agent that does not read.
5. `written {id, seq}` is sent when the agent has taken the line.

When a write fails after it was journaled (the agent closed its stdin, or exited), the answer
is `refused` with `not delivered`, and a repeat of that id gets the same answer. Every line
still queued is refused the same way without being tried, and later writes are refused before
they are journaled (`agent input closed`). At most 1 024 writes or 32 MiB wait for the agent;
past that a write is refused before it is journaled (`agent not reading`).

`closeInput` closes the agent's stdin after the writes before it. `checkpoint` and `pin` call
the journal. `stop {graceMs}` calls the transport's `stop`; a second one counts only when its
grace is shorter. `ping` is answered with `pong`. A message from a peer that is not the
attached host is ignored.

### The end

When the agent exits, the broker journals the exit (`Journal.finish`), writes `final` into
`meta.json`, sends `exited` to the attached host, writes what is still queued for it, removes
its socket and exits. The folder stays.

- `SIGTERM` calls `AgentBroker.terminate`, which stops the agent with a grace of 5 s. The
  broker then ends as after any exit.
- An agent that cannot be started leaves a journal with one entry: an exit with the reason
  `crashed`. The broker exits with 70.
- While the exit cannot be journaled, the broker stays and tries again every second.

### Power

With `--keep-awake` (the user's Keep Awake setting), the broker holds the same assertion as
`KeepAwake` while no host is attached and the agent wrote a line in the last two minutes
(`BrokerPower.quiet`). It lets go when a host attaches, when the agent has been quiet for
that long, and when the agent exits. Without the flag it never holds one.

### Measured

10 000 lines of 200 bytes go through a debug-build broker (journal, then delivery) in 0.5 to
0.8 s on the Studio under load, with one `open`, `write` and `close` per record. The
journal's files therefore need no descriptor kept open.

## Tests

`Tests/MCHostTests/Broker/` also holds the broker's tests: `AgentBrokerTests.swift` (output,
replay, back-pressure, the exit), `AgentBrokerHostTests.swift` (attaching, writes, stops,
power), `BrokerServerTests.swift` (the socket and `BrokerChannel`), `BrokerArgumentsTests.swift`,
`BrokerMainTests.swift` and `BrokerIntegrationTests.swift`, which runs `BrokerMain` in the
test process with a real socket and a `/bin/sh` agent. `BrokerTestSupport.swift` has the
scripted agent, the fake host and the manual clock.

For the journal and the wire, `Tests/MCHostTests/Broker/`: `JournalTests.swift` (also `SystemJournalFiles` and the
`FaultyJournalFiles` double that makes a full disk), `JournalCompactionTests.swift`,
`JournalReaderTests.swift`, `BrokerWireTests.swift` and `BrokerPathsTests.swift`. They work in
a temporary folder and never touch the app's data.
