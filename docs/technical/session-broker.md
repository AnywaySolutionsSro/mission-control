# Session broker: journal, wire and replay contract

> This area is being rebuilt. The tmux engine is replaced by structured drivers and a durable
> per-session broker; see `docs/superpowers/specs/2026-11-29-structured-sessions-design.md`
> (§6a and §7a). Today the code holds the journal, the wire types, the paths, the replay
> contract, the broker process `octopod-agentd`, the host's side (`BrokerTransport`, the
> launcher and the scanner) and the engine's side: `HostEngine` launches, re-attaches,
> collects and detaches brokers ([The engine's side](#the-engines-side)).

The broker's code is in `Sources/MCHost/Broker/`. It is protocol-agnostic: it never parses an
agent's line. The only thing it looks at is whether a line starts with a given prefix.

| File | Types |
|---|---|
| `Sources/MCHost/Drive/ReplayingTransport.swift` | `JournalRecord`, `JournalDrop`, `TransportReplay`, `ReplayingTransport` (protocol), `AgentExit: Codable` |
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
| `Sources/MCHost/Broker/BrokerPower.swift` | `BrokerPower`, `BrokerClock` (`live` is a `SuspendingClock`: the time the Mac sleeps does not count) |
| `Sources/MCHost/Broker/BrokerLog.swift` | `BrokerLog` |
| `Sources/octopod-agentd/main.swift` | the executable: ignores `SIGPIPE`, calls `BrokerMain.run` |
| `Sources/MCHost/Broker/Client/BrokerTransport.swift` | `BrokerTransport`, its `Mode` and `Limits` |
| `Sources/MCHost/Broker/Client/BrokerAttachment.swift` | `BrokerAttachment`: the actor behind one transport (connection, replay, stream, the end) |
| `Sources/MCHost/Broker/Client/BrokerAttachment+Requests.swift` | its requests: writes, `closeInput`, `pin`, `checkpoint`, `stop` |
| `Sources/MCHost/Drive/DurableTransport.swift` | `DurableTransport`: what a driver may ask of a transport behind a broker |
| `Sources/MCHost/Broker/Client/BrokerConnection.swift` | `BrokerLink`, `BrokerConnect`, `BrokerConnectFailure`, `BrokerFailure`, `BrokerDeadline` |
| `Sources/MCHost/Broker/Client/BrokerLauncher.swift` | `BrokerLauncher`, `BrokerLaunchRequest`, `BrokerLaunchFailure` |
| `Sources/MCHost/Broker/Client/BrokerInstall.swift` | `BrokerLauncher.install`, `removeUnusedBinaries`, `buildName` |
| `Sources/MCHost/Broker/Client/BrokerScanner.swift` | `BrokerScanner`, `BrokerScan` |

## Replay contract

`ReplayingTransport` is an `AgentTransport` with one more method, `replay()`. It returns a
`TransportReplay` when the transport attached to an agent that was already running, and nil
for a fresh launch.

- `records` are the kept `JournalRecord`s, oldest first, each once.
- `gaps` are the sequence numbers that are no longer kept.
- `drops` are the agent's lines that were too long to keep (`JournalDrop {seq, bytes}`). Each
  has a number of its own, which is not a gap. Its content is gone. A driver that waits for
  an answer such a line may have held fails that wait.
- `exit` is the `AgentExit`, when the agent has ended. Its `lost` is the number of the
  agent's last lines that the broker could neither journal nor deliver (0 in every normal
  end). It is written into the exit entry and the `exited` message only when it is above 0.

`ClaudeSession` restores itself from a replay; see
[session-engine-structured.md](session-engine-structured.md#restore).

A `JournalRecord` is `{seq, dir, at, id?, line}`. `seq` starts at 1 and grows by one. `dir` is
`in` (the agent wrote it) or `out` (it was written to the agent). `at` is stored in
milliseconds since 1970, and `JournalRecord.init` rounds to the millisecond, so a record read
back equals the one that was journaled. `id` is the write's id. `line` is the agent's bytes,
Base64 in JSON, so any byte sequence survives.

`CodexSession` restores itself from a replay; see
[codex-app-server.md](codex-app-server.md#restore). What the engine passes a Codex session's
broker (the ephemeral prefixes, when to checkpoint, and where the handshake to pin ends) is in
`Sources/MCHost/Agents/Codex/AppServer/CodexLaunch+Broker.swift`.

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
- `appendDrop(bytes:)` journals that a line of the agent was too long to keep. The entry is
  `{seq, at, dropped: <bytes>}` in the essential stream: it takes a number and holds no
  line. It is refused as an agent line is (`.full`, `.io`, `.finished`). A pinned copy keeps
  the drops in its range.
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

`records(after:)` reads the kept records and drops after a number from disk, and returns them
with the gaps up to `lastSeq`. A gap is every number that is not there: dropped by a checkpoint, dropped
from the ring, or lost. The exit's own number is not a gap, and neither is a drop's.

A reader built before the `dropped` entry existed cannot decode it as a record (it has no
`dir` and no `line`). It treats the line as corrupt and ends its replay there, in a gap. It
never shows it as a line of the agent. No such build was released.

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
| `checkpoint {seq}`, `pin {seq}` | `record {…}`, `gap {from, to}`, `dropped {seq, bytes}` |
| `closeInput`, `stop {graceMs}`, `ping` | `degraded {reason}`, `recovered`, `exited {exit, seq}`, `pong` |

- An object without a known name decodes as `.unknown`, and so does an unknown
  `BrokerDegradation`. Unknown fields are ignored. So a host built before `dropped` existed
  reads it as `.unknown` and skips it: it then misses that a line was lost, and nothing else.
- A known message with a missing or invalid field does not decode, and neither does an object
  with two known names. Numbers are checked: sequence numbers are not negative and not above
  `JournalFileName.maxSeq`, a `gap` is a range, a `dropped` has a number of at least 1 and a
  length that is not negative, `graceMs` is 0 to 600 000, a build name is 1 to 64 of `A-Z a-z 0-9 . _ + -`, and a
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
               [--report-ready]
```

`BrokerArguments.parse` reads the argument array and nothing else: no environment variable
and no stdin configures a broker.

- Every option but the three flags takes the argument after it, whatever that is. So an agent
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

- `--keep-awake` is fixed when the broker starts. A broker does not follow the user's Keep
  Awake setting afterwards: a session started with it on keeps the Mac awake while it works
  unattended, whatever the setting says later.
- `--report-ready` is set by the launcher for its copy (see below). Nobody else passes it.

Exit statuses (`BrokerStatus`):

| Status | Meaning |
|---|---|
| 0 | the agent ended and the journal is final |
| 64 | the arguments were refused |
| 69 | launcher only: the copy said nothing within 10 s; it may still come up |
| 70 | the agent could not be started; the journal holds an exit that says so |
| 71 | launcher only: the copy could not be started, or ended without a word |
| 73 | the data folder, the journal, `meta.json` or the socket cannot be used |
| 74 | the agent ended, but the journal did not take all of it: lines were given up (`exit.lost`), or the exit itself is not journaled |
| 75 | another broker has the session, or listens on its socket |

### Launcher mode

With `--detach`, `BrokerMain.run` starts the same executable again without `--detach`
(`BrokerDetach.relaunchDetached`). The copy is started with `posix_spawn` and an argument
array:

- `POSIX_SPAWN_SETSID`: it leads a new session and process group, and has no terminal;
- stdin, stdout and stderr are `/dev/null`, and `POSIX_SPAWN_CLOEXEC_DEFAULT` closes every
  other descriptor but the readiness pipe;
- no signal is ignored or blocked because the launcher's parent ignored or blocked it;
- its working directory is `/`;
- its environment is the launcher's, scrubbed.

When the launcher exits, the copy is a child of launchd. Nothing that happens to the app
reaches it.

**Readiness.** The launcher gives the copy the write end of a pipe as descriptor 3 and passes
`--report-ready`. The copy writes one byte there and closes it: the status with which it
started. 0 means its socket is bound and its agent runs. Any other value is the status it is
about to exit with (70, 73, 75). It is written as soon as the start is decided, and at the
latest with the status the broker ends with, so a quick failure is never read as silence. The
pipe is passed from a descriptor at 3 or above, so a launcher that was itself started with
0, 1 or 2 closed still hands it over. The launcher returns that byte as its own exit status. So
whoever runs the launcher gets the reason from one exit status and never polls for the
socket. When the copy ends without writing, the launcher returns 71; when it writes nothing
within 10 s, 69. A broker only ever writes the byte to a pipe: given `--report-ready` without
one, it touches nothing.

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
5. It binds the socket, mode 0600 (`BrokerServer.start`). From this step on, for as long as
   the socket listens, it holds an `flock` on `agents/.<12 hex>.sock.lock`
   (`SocketPathLock.claim`); `BrokerServer.stop` removes the socket and then lets the lock
   go. Another broker whose id shares the 12 hex digits holds it while it binds or listens
   on the same path; this one waits about 2 s for it and then exits with 75. A FIFO or other
   non-file there exits with 73. Housekeeping removes lock files that nothing uses (see
   [health-and-housekeeping.md](health-and-housekeeping.md)).
   - a socket file that nobody listens on is removed first. Because the lock is held, no
     broker of this build listens on it. "Nobody" means that connecting to it fails with
     `ECONNREFUSED` or `ENOENT`; with any other error the file stays and the broker exits
     with 73. `ECONNREFUSED` alone would not do: a live listener with a full backlog
     refuses a connect the same way (see [security.md](security.md#processes));
   - one that another broker listens on is left alone, and the broker exits with 75. Two
     sessions whose ids share their first 12 hex digits therefore cannot share a socket.
     A connect that succeeds always counts as "someone listens", even when the listener was
     closed a moment ago and only a child that is still being spawned holds a copy of it
     (see [security.md](security.md#processes));
   - anything else at the path is left alone (73).
6. It writes a first `meta.json`, without an agent. When that fails it exits with 73 and
   starts no agent: no host could find the agent again.
7. It starts the agent with `SubprocessTransport`, and writes `meta.json` again with the
   agent's process (`nameAgent`). A `SIGTERM` or a `stop` that came before this step means
   the agent is never started: the journal gets an exit with the reason `requested`.
8. Only then may a host attach (`AgentBroker.ready`). A write of step 7 that fails is tried
   again every second, 10 more times at most and not once a stop was asked. When it never
   succeeds, the agent is stopped with no grace before any host had it, then `ready`
   answers `unusable` (73), and the broker ends with that status.

So `meta.json` names the agent before the agent is given anything. A broker killed between
steps 7 and 8 leaves an agent that no host reached: it was sent no input, and its input
closes with the broker. A host's scan then finds the folder `dead` without an agent.

The socket is bound before the agent starts, so a broker that loses the socket has started
no agent. A connection that arrives before the agent has started and been named waits for it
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
| `.lineTooLarge` | no record can hold the line. A drop is journaled in its place (see below). This needs a journal limit below the transport's. |

While degraded, the broker does not ask the transport for the next line. The transport's
queue and then the pipe fill, and the agent's own writes block. Nothing is lost. The broker
tries the same line again every second (`AgentBroker.Limits.retryInterval`), and sends
`recovered` before the record once it is journaled. A host that attaches while the broker is
degraded is told so after its replay.

**A line that is too long.** The transport reports a line over 8 MiB as `oversizedLine` and
has already dropped it. The broker journals a drop for it (`Journal.appendDrop`), with a
number of its own, and sends `dropped {seq, bytes}` to the host, live and in every later
replay. The driver then knows that a line is missing at that place and can fail whatever
waited for it, instead of hanging.

**Ending never waits without end.** While the agent runs, a journal that refuses is waited
for as long as it takes. Once a `stop` or a `SIGTERM` was received, or the transport has
reported the exit, the wait is bounded:

- a failure that can pass (`.full`, `ENOSPC`, `EDQUOT`) is tried 10 times in all
  (`AgentBroker.Limits.endingTries`), one second apart;
- any other failure (`EIO`, `EACCES`, `ENOENT`, a damaged journal) ends the wait at once;
- after that nothing is waited for any more: each line still in the queue, and the exit, is
  tried once.

A line that was given up is lost: it is not in the journal and was never sent. The broker
counts them. The count goes into the exit (`AgentExit.lost`), in the journal and in `exited`,
and the broker exits with 74 whenever it is above 0. This matters at the journal's cap:
`Journal.finish` writes the exit even there, so the journal is final although the lines before
the exit are missing. `lost` is how a host tells that end from a clean one. The broker
cannot know that the agent exited by itself while it is stuck on a line, because it does not
read the transport then. A `stop` from the host or a `SIGTERM` ends that wait.

**A slow host.** Each connection has a queue of bytes to write (`BrokerChannel`).

- While more than `highWater` (4 MiB) wait in it, the broker does not read the agent.
- One message must be written in full within `sendTimeout` (10 s) of its turn. This is a
  deadline, not an idle time: a reader that takes a byte now and then does not keep the
  connection.
- A message that would take the queue past `maxPending` (64 MiB) closes the connection.

After either, the agent runs on unattended, and the host gets what it missed from the journal
when it attaches again.

Both deadlines, and the hello deadline below, are checked on `BrokerChannel`'s own serial
queue, `octopod.broker.timer` (`BrokerChannel.schedule` in
`Sources/MCHost/Broker/BrokerServer.swift`), not on Dispatch's shared pool
(`DispatchQueue.global()`). When that pool is full, a deadline still fires on time; it is not
held back until the hello or the write it guards has happened anyway. Tests replace the timer
with `Limits.schedule`.

### Attaching

`BrokerServer` accepts on the socket.

- A peer whose uid is not this user's is closed before a byte is read (`getpeereid`).
- At most 4 connections are served at once.
- The first line must be a `hello`, and all of it must have arrived within 10 s of the
  connection (`BrokerServer.Options.helloTimeout`). This is a deadline too: a hello that
  trickles in byte by byte is dropped at the same moment. Anything else closes the connection
  without an answer.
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

**The replay** follows the `welcome` in sequence order: every kept record and drop after
`afterSeq`, with a `gap` wherever numbers are missing. Then `degraded` when that is the
state, and `exited` when the agent has ended.

The replay is sent piece by piece (`sendReplay`): before each message the broker waits while
the host's queue is above `highWater`. Until the replay is through, the agent is not read,
and what the host must still be told (an answer to a write, a `pong`, a record that was
already on its way) is held back and follows the replay in order. At most 1 024 messages are
held (`AgentBroker.Limits.maxHeldMessages`); one more closes the host's connection, and it
attaches again. A host that leaves or is replaced ends its replay.

- `afterSeq` above `lastSeq` means the host has another journal's numbers. It gets everything
  from the start, and sees from `welcome.lastSeq` that it must start over.
- A journal that cannot be read (`.damaged`) is never served. The host gets one `gap` for all
  of it, and live records after it.
- `attach` reads the replay and registers the host without a suspension. No record can be
  journaled between the two, so none is missed and none is sent twice.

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

**Late answers.** `written` and `refused` for a queued line go to whichever host is attached
when the agent has taken the line, or failed to. That may be a later host than the one that
sent the write. When no host is attached then, the answer is not sent at all: the host that
comes next finds the `out` record in its replay, and a repeat of the id gets `written` or
`refused` at once.

`closeInput` closes the agent's stdin after the writes before it. A second `closeInput` does
nothing. `checkpoint` and `pin` call
the journal. `stop {graceMs}` calls the transport's `stop`; a second one counts only when its
grace is shorter. `ping` is answered with `pong`. A message from a peer that is not the
attached host is ignored.

### The end

When the agent exits, the broker journals the exit (`Journal.finish`), writes `final` into
`meta.json`, sends `exited` to the attached host, writes what is still queued for it, removes
its socket and exits. The folder stays.

- Before it leaves, the broker waits until a replay that is still being sent is through, so
  the host gets its records and then the `exited` that was held behind them.
- When lines were given up, the exit is journaled with their count and the broker exits
  with 74.
- When the journal refuses the exit past the bound above, the broker sends `exited` with the
  number the exit would have had, removes its socket and exits with 74. `meta.json` is not
  marked final, and a host that reads the folder later finds a journal without an exit.
- The final `meta.json` is tried 10 more times, one second apart. When it still cannot be
  written, the broker leaves with the older file in place. The journal has the exit and is
  the truth.
- The journal is written without `fsync`. (`meta.json` is synced before its rename, by
  `HostPaths.replaceAtomically`.) What a broker journaled survives the broker and the app. It
  may not survive a power loss, which ends the agent too.

- `SIGTERM` calls `AgentBroker.terminate`, which stops the agent with a grace of 5 s. The
  broker then ends as after any exit.
- An agent that cannot be started leaves a journal with one entry: an exit with the reason
  `crashed`. The broker exits with 70.

### Power

With `--keep-awake` (the user's Keep Awake setting), the broker holds the same assertion as
`KeepAwake` while no host is attached and the agent wrote a line in the last two minutes
(`BrokerPower.quiet`). It lets go when a host attaches, when the agent has been quiet for
that long, and when the agent exits. Without the flag it never holds one. The flag is read
once: changing the Keep Awake setting later does not reach a running broker.

### Log

A broker has no terminal, so it writes to the system log (`BrokerLog`, `os.Logger`, subsystem
`app.octopod.agentd`):

```
log show --last 1h --predicate 'subsystem == "app.octopod.agentd"'
```

An entry is a fixed event name (`started`, `agentStarted`, `journalRefused`, `journalGivenUp`,
`exitNotJournaled`, `metaNotWritten`, `hostAttached`, `hostDetached`, `hostRefused`,
`stopRequested`, `notStarted`, `ended`), the session's id and one number: a status, a pid or
an `errno`. It never holds a line of the agent or the host, the environment, an argument or a
path. `BrokerLog.note` takes nothing a caller could put one into.

### Measured

10 000 lines of 200 bytes go through a debug-build broker (journal, then delivery) in 0.5 to
0.8 s on the Studio under load, with one `open`, `write` and `close` per record. The
journal's files therefore need no descriptor kept open.

## The host's side

The code is in `Sources/MCHost/Broker/Client/`. It reaches a broker only through its unix
socket, and treats everything it reads from the socket and from a journal as untrusted:
bounded, strictly decoded and never run.

### Installing the program: `BrokerLauncher.install`

`install(bundled:build:)` copies the app bundle's `octopod-agentd` to
`<data>/bin/octopod-agentd-<build>`, mode 0700, in a 0700 folder of this user.

- The copy is written to a temporary file and renamed. A file is never written in place, so
  a broker that runs an older copy keeps its file.
- When the installed file already is the same program with mode 0700, nothing is written.
- A link, a folder or another user's file at that path is refused and left alone. A source
  that is missing, empty or longer than 512 MiB is refused.
- `BrokerLauncher.buildName` makes a build name safe: every byte that is not `A-Z a-z 0-9 . _ + -`
  becomes `_`, at most 64 bytes are kept, and an empty name is `dev`. The transport, the
  scanner and the launcher all use it, so a build name is always one file name in `bin` and
  a valid `hello`.
- `removeUnusedBinaries(inUse:)` removes the copies of every build that is not in the set.
  It removes only regular files of this user whose names start with `octopod-agentd-`, and
  only from a private folder. The caller passes the app's own build and the builds that a
  broker's `meta.json` still names.

### Starting a broker: `BrokerLauncher.launch`

`launch(_:build:)` runs the installed program with `--detach` and waits for it to end. That
program is the launcher of the section above: it starts the detached copy, reads its
readiness byte and returns it as its exit status. So the host never polls for the socket.

Before anything is started:

- the arguments must read back through `BrokerArguments.parse` and name the launcher's own
  data folder, and no argument, variable name or value may hold a NUL, nor a name be empty
  or hold `=` (`invalidArguments`). Foundation's `Process` ends the app on a NUL, so the
  real runner refuses one too;
- no agent argument may hold a credential (`secretInArguments`), because every user of the
  Mac can read a process's arguments. An argument is refused when it holds the value (8
  bytes or more) of an environment variable whose name has the word `KEY`, `TOKEN`, `SECRET`,
  `PASSWORD` or `CREDENTIAL` between its underscores, or when it is `NAME=…` for such a name
  that the environment scrub strips (`ANTHROPIC_API_KEY=…`);
- the build must be installed as a regular, executable file of this user that nobody else
  may write, in a `bin` folder only this user can enter (`notInstalled`).

What the program is given:

- **Arguments:** `BrokerArguments.argv(detach: true)`. The environment is never among them.
- **Environment:** `arguments.agent.environment` through `AgentEnvironment.scrubbed`, and
  nothing else. This is what the agent gets. API-key variables are stripped, because
  sessions run on subscriptions only; `CLAUDE_CONFIG_DIR` stays.
- `/` as its working directory and `/dev/null` on stdin, stdout and stderr.

`BrokerLauncher.run` is the real runner (Foundation's `Process`); tests inject another. The
wait ends after `timeout` (15 s) on the injected `BrokerClock`; the program is then ended.

| `BrokerLaunchFailure` | Meaning |
|---|---|
| `.status(73)` | the folder already holds a journal, or the folder, the journal, `meta.json` or the socket cannot be used |
| `.status(75)` | another broker has the session, or listens on its socket |
| `.status(70)` | the agent could not be started |
| `.status(69)` | the copy said nothing within 10 s; it may still come up, and a later scan finds it |
| `.status(71)`, `.status(64)` | the copy could not be started; the arguments were refused |
| `.status(74)` | never from a launcher: it is a broker's own last status |
| `.status(128 + n)` | signal `n` ended the launcher |
| `.launcher(…)` | the program could not be run |
| `.timedOut` | the launcher did not return in time |

### `BrokerTransport`

`BrokerTransport` is an `AgentTransport`, a `ReplayingTransport` and a `DurableTransport`
(`Sources/MCHost/Drive/DurableTransport.swift`), so a driver's protocol code does not change,
and a driver that knows it runs behind a broker can use `write(_:id:)`, `position()`,
`failure()`, `pin(through:)`, `checkpoint(through:)`, `gaps`, `degradation` and `detach()`.
What `ClaudeSession` does with them is in
[session-engine-structured.md](session-engine-structured.md#under-a-broker), and what
`CodexSession` does in [codex-app-server.md](codex-app-server.md#under-a-broker).
`BrokerAttachment` is the actor behind it. One task reads the connection; every other method
is a call into the actor.

`start()` returns at once. It throws `spawnFailed(EINVAL)` for a session id that is not a
UUID or a data folder whose socket path does not fit, and `spawnFailed(EBUSY)` for a second
call. In the background it launches the broker (`.launch(BrokerArguments)`) or looks for the
one that runs (`.attach(sessionId:)`), then says `hello`. `replay()`, `identity()`, `write`,
`stop` and `failure()` wait until that is decided.

**The contract: what an end means.**

- `exited` on the stream comes from the broker, or, when the broker is gone, from its
  journal. From the broker, and from a journal that holds an exit, it is proof that the
  agent has ended.
- With `.gone`, an `exited` whose reason is `crashed` and that comes from a journal without
  an exit means "the broker recorded no exit", not "the agent was seen to end". The agent
  may have outlived its broker. The host scans and reaps it by identity
  (`BrokerScan.dead`'s `agentAlive`) before it starts anything for that session.
- A stream that ends **without** `exited` says nothing about the agent. Either the host let
  go (`detach()`), or `failure()` is set. The agent may run and hold the session.
- With a failure set, the host scans (`BrokerScanner`), shows what it finds, and never
  launches another agent for the session by itself.

| `BrokerFailure` | Meaning | Stream ends with |
|---|---|---|
| `.gone` | nobody listens, and no process holds the session's folder | `exited`, from the journal |
| `.notListening` | nobody listens, and a process still holds the folder | nothing |
| `.busy` | another host was attached for all of `Limits.busyTimeout` | nothing |
| `.unreachable` | no hello was answered on any try | nothing |
| `.unsupported(protocols:)` | the broker speaks none of this build's versions | nothing |
| `.invalid` | another user's peer, another session, another journal or agent after a reconnect, or more replay than a journal holds | nothing |
| `.launch(…)` | the broker was not started, or its launcher did not say (timeout, 69) | nothing |
| `.stopTimedOut` | a stop got no exit within its grace and `Limits.stopMargin` | nothing |

**Reaching the broker.** One try is: connect, `hello`, read the first answer. Until the
welcome, the new connection carries nothing but the hello. A request that is made meanwhile
waits, and goes out after the welcome behind the requests before it.

| First answer | What happens |
|---|---|
| `welcome` for this session in a supported version | attached |
| `busy` | asked again every `Limits.busyInterval` (500 ms) for at most `Limits.busyTimeout` (30 s), then `.busy` |
| a close without an answer, a connect error other than the ones below | tried again |
| no answer within `Limits.helloTimeout` (10 s) | the connection is closed, and it is tried again |
| nobody listens (`ENOENT`, `ECONNREFUSED`), and a process holds the folder's lock | tried again; at the end `.notListening` |
| nobody listens, and nothing holds the lock | `.gone`, not tried again |
| `unsupported` | `.unsupported(protocols:)`, not tried again |
| a peer of another user, a welcome for another session or version, anything else | `.invalid`, not tried again |

The first try is made at once. Each further try waits the next step of `Limits.backoff`
(50, 100, 200, 400, 800, 1 600 ms on the injected clock). After the last step the broker is
given up. The count starts over only when the transport is live and a connection brought a
message or lasted `Limits.stableAfter` (5 s). So a broker that welcomes and drops every time
is given up too.

`busy` right after a reconnect is normal: a broker says it until it has seen the old
connection end. It has its own, longer wait for that reason.

**"Nobody listens" is not proof of death.** A broker that lost its socket file still owns
its agent. So the transport asks `isLocked` (by default `BrokerScanner.isLocked`) whether a
process holds `broker.lock`. Only when none does is the journal taken for the end.

**Launch.** `replay()` is nil. Every record the broker sends, from the first, is a live event.

**Attach.** The hello asks for everything. The replay is complete when the records, gaps
and drops reach `welcome.lastSeq`, or, when the agent has ended, with `exited`. Then
`replay()` returns it, and the stream continues after it.

- A connection lost in the middle of a replay starts the replay over. Nothing is kept from
  the first half.
- A replay must arrive within `Limits.replayTimeout` (60 s) of the welcome.
- More than `Limits.maxReplayBytes` (96 MiB of lines) or `maxReplayItems` is not a journal:
  `.invalid`.
- A replay that ends in an exit gives a stream with that one `exited` event.

**The live stream.**

- A record whose number is not above the last one seen is skipped. Nothing is given twice.
- The host's own lines (`out`) are never events. A broker does not send them to the host
  that wrote them, so the numbers the host sees have holes. The transport does not expect
  them to be contiguous. `written {id, seq}` answers a write and moves no counter.
- `dropped {seq, bytes}` becomes `oversizedLine(bytes:)`, the event `SubprocessTransport`
  gives for a line it dropped. A driver fails what waited for that line. In a replay the
  same marks are in `TransportReplay.drops`.
- A `gap` is told on the `gaps` stream: first the replay's gaps, then every live one, cut
  down to the numbers that were not seen before. `TransportEvent` has no word for a gap and
  is unchanged. The stream keeps the newest 1 024 ranges for a reader that is behind.
- The stream is pulled (`AsyncStream(unfolding:)`). A line counts as taken when the reader
  asked for it. `position()` is the number of the last record taken; after an attach it
  starts at the last number of the replay.
- At most `Limits.maxQueuedLines` (1 024) lines or `maxQueuedBytes` (32 MiB) wait for the
  reader. Then the socket is not read, and the broker stops reading the agent.
- While a write waits for its answer or a stop for the exit, the bound is the hard one
  (`hardQueuedLines` 16 384, `hardQueuedBytes` 128 MiB): the answer comes behind the agent's
  lines, so the socket is read on past lines nobody has taken.
- When the stream is dropped or its reader's task is cancelled, lines are read and thrown
  away. The connection stays, so writes, a stop and the exit still work.

**Reconnecting.** A connection that ends without `exited` is not the agent's end. The
transport connects again and names the last number it has as `afterSeq`. The welcome must
then be for the same journal (`lastSeq` not below that number) and the same agent, or the
session is lost with `.invalid`. After the welcome these are sent again, in this order: the
highest pin, the highest checkpoint, the writes that still wait for their answer (oldest
first), `closeInput`, and a `stop`.

**A broker that is gone.** When nobody listens and nothing holds the folder, the transport
reads the session's folder with `JournalReader`, in a detached task, off the actor. The
records after the last one seen are delivered as the broker would have sent them. The
stream then ends with the journal's exit, or with a crash when the journal has none: a
journal without an exit is not final (broker status 74, or a broker that was killed). For
an attach that never got a welcome, the journal is the replay.

**The end.** `exited` from the broker ends the stream with that `AgentExit`. Its `lost` is
passed on unchanged: above 0, the agent's last lines are incomplete, and whoever shows the
session says so.

**Writes.** `write(_:)` uses a new id. `write(_:id:)` takes the caller's.

1. A line with a newline (`EINVAL`) or longer than `Limits.maxLineBytes` (`lineTooLong`) is
   never sent.
2. `write {id, line}` is sent, and the call waits for `written` or `refused`.
3. The broker journals the id and applies it once. A caller that repeats a write with the
   same id, after a failure or a restart, never doubles it.

| Answer | `TransportFailure` |
|---|---|
| `written` | none |
| `refused`: `disk full` | `writeFailed(ENOSPC)` |
| `refused`: `journal full` | `writeFailed(EDQUOT)` |
| `refused`: `agent input closed`, `not delivered` | `writeFailed(EPIPE)` |
| `refused`: `agent not reading` | `writeFailed(EAGAIN)` |
| `refused`: `agent exited` | `notRunning` |
| `refused`: `line too large` | `lineTooLong` |
| `refused`: `invalid line` | `writeFailed(EINVAL)` |
| `refused`: any other reason | `writeFailed(EIO)` |
| no answer within `Limits.writeTimeout` (60 s) | `writeFailed(ETIMEDOUT)` |
| the same id still waits | `writeFailed(EALREADY)` |
| `Limits.maxPendingWrites` (1 024) or `maxPendingWriteBytes` (32 MiB) already wait | `writeFailed(EAGAIN)` |
| the transport is not attached, or ends meanwhile | `notRunning` |

After a refusal nothing reached the agent. After `ETIMEDOUT` or `notRunning` it is not
known: the broker may have journaled the line. The caller repeats it with the same id.

**Other requests.**

- `closeInput()` sends `closeInput` once.
- `stop(grace:)` sends `stop {graceMs}` (0 to 600 000) and returns the exit. A second stop
  is sent only with a shorter grace. When no exit comes within the grace and
  `Limits.stopMargin` (10 s), the connection is given up with `.stopTimedOut`. The value
  returned then says "crashed" only because one must be returned; the stream has no
  `exited`. A transport that was never attached returns the same value.
- `checkpoint(through:)` sends `checkpoint {seq}`. A number above `position()` is cut down
  to it, so nothing the reader has not taken is given up. It only moves forwards.
- `pin(through:)` sends `pin {seq}`, cut down to `position()` the same way. A pin asked
  beyond `position()` is therefore only partly done: call it again once the reader has
  taken the rest. **The driver
  owns the pin:** it knows where its handshake ends, on a launch and after an attach alike.
  A pin only grows. `pinHandshake()` is `pin(through: position())`.
- The highest pin and checkpoint are remembered. One that is asked for while the connection
  is down goes out with the next one.
- `detach()` closes the socket. The broker and the agent run on. The stream ends without
  `exited`, and waiting writes fail with `notRunning`.
- `degradation` is a stream of the broker's own state: a `BrokerDegradation` when it
  cannot journal and has stopped reading the agent, nil when it has recovered. Every
  welcome yields nil first, because a broker that recovered while the host was away says
  nothing about it; one that is still degraded says so after its replay. Only the newest
  value is kept. On `journalFull` the host should checkpoint at once.

`BrokerLink` is one connection as messages; `BrokerLink.connect` is the real one, over
`BrokerChannel.connect`, which refuses a peer of another user. A line that is too long or
does not decode ends the connection, and nothing behind it is read. A message that does not
fit the line limit is never sent in part: the connection is closed instead.

### Scanning at start: `BrokerScanner`

`scan()` returns one `BrokerScan` per entry of `<data>/agents`, in the order of their names.
Sockets (`*.sock`) and hidden files are not entries. It returns nothing when `agents` is not
a private directory of this user. At most 1 024 entries are judged; `report()` returns the
same entries with `skipped`, the number that were left out. At most 8 sockets are probed at
a time (`maxConcurrentProbes`).

For each entry:

1. The name must be a session id, and the entry a private directory of this user, not a
   link. Else it is `invalid`, and nothing in it is read.
2. `meta.json` may be missing. When it is there it must be valid and name the same session
   (`BrokerMeta.read`), or the entry is `invalid`.
3. The socket is probed: connect, `hello`, one answer, close. A probe waits at most
   `probeTimeout` (5 s) and attaches to nothing.

| Probe | Result |
|---|---|
| `welcome` for this session, or `busy` | `live` |
| `unsupported` | `incompatible` |
| nobody listens, and nobody holds `broker.lock` | `dead` |
| nobody listens, and a process holds `broker.lock` | `unreachable` |
| connected, and no usable answer in time; a connect error that says nothing | `unreachable` |
| a `welcome` for another session; a peer of another user | `invalid` |

`live` and `incompatible` need a `meta.json`. For a broker that answered, the file is read a
second time, because a broker writes it while it starts; without one the entry is
`unreachable`.

**Dead means certain.** An entry is `dead` only when connecting fails with `ENOENT` or
`ECONNREFUSED` and no process holds the folder's lock (`BrokerScanner.isLocked`, a
non-blocking shared `flock` that is released at once). A lock file that cannot be opened
counts as held. So nothing is deleted or reaped on a guess.

**`unreachable` is for the user.** Nothing is stopped, reaped or deleted for such an entry.
A broker that holds its folder without a socket still owns its agent; the host shows the
session as unreachable, and a later scan may find it live or dead.

**Scanning and launching do not overlap.** A broker takes its folder's lock before it binds
its socket, and writes `meta.json` after. A session that is starting is therefore
`unreachable`, never `dead`. Still, the host scans before it launches anything and not
while a launch of its own is under way: a probe attaches for a moment, and a launch that
says hello at that moment is told `busy`.

`scan()` is not isolated to an actor, so the journals it reads from disk are never read on
the engine's actor.

A `dead` entry carries the journal read from disk (`JournalReader.read`, nil when the folder
holds none) and `agentAlive`: the agent's `ProcessIdentity` from `meta.json` when a process
with that pid, group and start time still runs (`BrokerScanner.isRunning`). A pid that was
given to another program does not match.

`report()` also says what it did not judge (`BrokerScanReport`): `unjudged`, the names of the
entries past `maxFolders`, and `unreadable`, set when `agents` is there but is not a private
directory of this user or cannot be listed. A missing `agents` folder is neither: it says
that no session has a broker.

## The engine's side

`HostEngine` reaches brokers through `AgentRuntime.broker`, a `BrokerRuntime`
(`Sources/MCHost/Drive/AgentRuntime+Broker.swift`). `BrokerRuntime.live` makes a
`BrokerTransport` per session (`launch` with `BrokerArguments` and the agent's ephemeral
prefixes, or `attach`), scans all of `agents` (`scan`) or one session's folder only
(`scanSession`, `BrokerScanner.scan(sessionId:)`: no other broker is probed; an `agents` folder
that is not private, or is a link, answers `unreachable`, never "nothing there"), sends `SIGTERM`
only to a broker that still is the process its `meta.json` names, and deletes a session's
folder only when both it and `agents` are private folders of this user, not links. What reads
and signals the system (`isRunning`, `signal`) is passed in: only the composition root
(`Sources/Octopod/OctopodApp.swift`) names `BrokerRuntime.live` and the real calls
(`LiveDefaultsTests`). `keepAwake` is the user's Keep Awake setting when the app starts; each
broker is launched with it (`--keep-awake`).

`HostRuntime.prepared` installs the program before the engine is built. When it is missing or
cannot be installed, `BrokerRuntime.launches` is false: a launch runs the agent as the app's
own process, while running brokers are still scanned, attached, drained and their agents
reaped. Nothing that runs under a broker is killed because the install failed.

### Launch, attach and the replay gate

`HostEngine.spawn(_:use:)` (`HostEngine+Drive.swift`) gives the driver a transport through
`transportMaker`. For `attach`:

- `ReplayGate` (`Sources/MCHost/Engine/ReplayGate.swift`) marks the session's events as a
  replay before `start()`. After `start()` returns, the driver's `EventCounting.emittedEvents`
  says how many events the restore queued; the gate ends with the last of them (`pumped`).
  Events emitted live in that moment count as replay: the gate errs towards quiet.
- While gated, events rebuild the timeline and the session's state and do nothing else: no
  push or notification (`turnEnded`, `agentExited`), no expiry on a finished turn (`commit`),
  and a request is kept in `DriveState.replayed` instead of being asked.
- When the gate ends, `settleRestore` (`HostEngine+Approvals.swift`) meets each kept request
  that the driver still has open (`openRequests`, not `answeredRequests`) with its stored
  decision, found by the agent's request id and digest and the agent process that asked
  (`DecisionRequestLink.agent`, from `BrokerTransport.identity()` when the request was
  asked; never `DecisionRecord.requestId`): request ids restart in every process, so a link of
  another process matches nothing and the request gets a fresh, quiet card. A pending one is
  held again under the same record (one that cannot be held is denied); a resolved
  one gets its answer written once (`redelivery`: never more than `ApprovalBroker.answer`
  gives with no scope, form or mode switch; a secret answer, a form and an expired record
  are a "no"); a request with none is asked anew without a push. Every other pending
  decision the session had expires (`closedOnRestoreReason`). The gate stays shut while this
  runs; a request that comes meanwhile is asked as a live one when it is done.
- Replayed sign-in states (`authRequired`, a replayed `ready`) change no lifecycle flag.
- **History and replay.** An attached session's earlier conversation is read from the
  agent's own files (`AgentSession.history`) and held (`holdHistory`, `ReplayGate.swift`)
  until the replay is in the timeline; then the history goes before it, cut by item id
  (`mergeHistory`, `historyBefore`): up to the first item the replay shows too. The drivers
  name items alike in both (Claude's assistant text as `<message id>:t<n>`,
  `ClaudeHistory.StreamTextIds`; tool calls by their tool-use id; a message by its client
  id), so neither clock matters. Only when no id is shared is the time of the replay's first
  record past the pinned handshake the cut (`replayStart`, `HandshakePinning`); with no
  replay, or no such record, the whole history is kept.
- A replayed `inputState` tells clients nothing: only the agent's live word about a message
  counts.
- The start-up waits for each re-attached session's restore to be settled, at most
  `DriveState.settleLimit` (30 s); a slower one goes on settling after the start.

### What the start does with each entry

`HostEngine.plan` (`HostEngine+Reattach.swift`) claims every stored session an entry speaks
for. A claimed session is never reaped by the process the store recorded for it
(`reapOrphans`): something else may speak for its agent.

| Entry for a stored session | At the start |
|---|---|
| `live` | attached and restored |
| `dead` | `agentAlive` reaped by identity, the journal collected |
| `incompatible` | drained, then read as `dead` |
| `unreachable`; a folder in `unjudged`; any session when the report is `unreadable` | unreachable, with `unreachableNotice` |
| `invalid(folder:)` named like the session | unreachable, with `untrustedFolderNotice` |

A later look at one folder (`recheckBroker`) answers `untrusted` for `invalid`: nothing is
started. "End session" on such a session does not read the folder: `reapRecorded`
(`HostEngine+BrokerEnds.swift`) kills the agent the store recorded at its launch, with its
group, only while pid, group, start time and program all match, and waits for it to go. The
session ends only when that process runs no more. A store that cannot be read, or a
process that outlives the wait, keeps the session, unreachable. The folder is never deleted
for it.

Only "End session" (`retire`, `stopAgent(of:ending: true)`) goes further; a restart, a mode
switch or a roll-back neither makes nor takes the offer. With no recorded process nothing
can prove that no agent runs (`endUntrusted`). The first end is refused with
`setAsideOfferNotice` and remembered (`DriveState.setAsideOffered`); the next one sets the
session aside. A session that ends either way (its recorded agent stopped, or set aside) is
recorded in `set_aside_folders` (`Store.setAside`), leaves `brokerOnly`, and ends as any
session does. Its folder stays.

Housekeeping looks at each such folder afresh, at a scan and again at a removal
(`LeftoverScanner.helperFolders`, `helperFolder(at:)`): a private folder whose `meta.json`
is missing or names its session is one a broker scan judges, so it is the engine's and not
listed; one in use (its `broker.lock` held, or anything at its socket's path) or that is a
link or not a folder is `never`; any other is a `helperFolder` item in `needsReview`, never
automatic. With the sessions unknown nothing is listed, and a removal finds the class
changed and leaves it.

When the start finds `agents` there and cannot read it (`BrokerScanReport.unreadable`: any
`lstat` error but `ENOENT`), every stored session shows `agentsUnreadableNotice`, and an End
that cannot be proven says the same (`notStoppedNotice(of:)`) until a look at one folder
answers anything but `unreachable` (`DriveState.agentsUnreadable`).

### Failures and ends

- **A start that failed** (`startFailed`, `HostEngine+Durability.swift`): a launch failure
  that may have left a broker running (anything but invalid arguments, a secret or a missing
  program) scans; a broker found `live` is attached (adopted), never launched again. `busy`
  shows the session in use by another Octopod; any other broker failure leaves it unreachable.
- **Events that end without `exited`** (`eventsEnded`): the broker was lost. The session is
  interrupted, nothing is started for it (`DriveState.unreachable`), and the broker is looked
  at again (`recheckBroker`): `live` attaches on the next start, `dead` reaps `agentAlive` by
  identity and collects the journal, nothing clears it, anything else keeps it held.
- **Unreachable until attached.** `recheckBroker` leaves a session with a `live` broker
  unreachable: only an attach that registers clears it (`spawn`). An attach that fails after
  the broker answered is let go of, and the session stays unreachable with
  `notReattachedNotice`, so the next start looks again and never launches beside the broker.
  An attach is admitted while the session is unreachable; a launch is not.
- **Without the broker program** (`BrokerRuntime.launches` false) every launch looks at the
  session's folder first: a `live` broker is attached, and only a folder with nothing in it
  lets the agent start as the app's own process.
- **Collecting a journal** (`collect`, `finishCollect`): one collection per session; a second
  caller waits for the first. The folder is deleted only after a read that reached the
  journal's end (the driver's events ended, or the journal holds no handshake,
  `readToItsEnd`). A read that was refused or failed to start keeps the folder and the
  journal; the session stays unreachable, and its next start collects it again.
  The read runs in a task of its own (`readJournal`). The start-up, and any caller of
  `collect`, waits for it at most `DriveState.collectLimit` (30 s, `collected`): the start
  goes on after that, so the control socket always opens, and the collection goes on.
  Only the pump of the collection's own driver (`DriveState.collectors`, its generation)
  finishes it (`eventsEnded`). One whose events end because the host quits (its driver let
  go of) did not read the journal to its end: `finishCollect(read: false)` keeps the folder
  for the next start; a session removed meanwhile wakes every waiter
  (`forgetDrive`, `wakeCollectWaiters`).
  While it runs, the collector's driver is registered, but no user path reaches it:
  `ensureRunning` (a send, a command, a resume), `stopAgent` (Stop, restart, a mode change,
  End), `stopColdAgent`, `hasBrokeredAgent`, `stopForTerminal` (a terminal hand-off) and an
  interrupt first wait for the collection, bounded the same way, then go on as for a
  session without a driver. A wait that runs out refuses: a send is answered
  `HostEngine.collectingMessage` (code `collectingCode`), a stop is not proven, and
  `hasBrokeredAgent` says an agent may run. So the collector is never stopped, and the
  journal is never deleted before every event was pumped.
  The checks that ask whether a session's agent runs take `HostEngine.liveDriver`, which
  hides a collection's driver: the wake check (`wakeRefusal`: a laptop's input to a
  collecting session in a wide mode needs presence), `grantedSessionRefusal` (a grant may not
  message it), `setSessionModel`, `switchMode` and the interrupts.
- **`exited`** with a broker failure is not taken as proof (`lostContact`): the session is
  unreachable until a scan says otherwise. One exception: a `.gone` broker hands over its
  journal's exit, and one that is not a crash is the broker's record that the agent ended,
  handled as any exit (`agentExited`: the recorded process is forgotten). A clean `exited` deletes the
  broker's folder once nothing holds it (`removeFolderWhenFree`); a new broker for the
  session waits for that.
- **A stop** (`stopAgent`) is proven only when the transport reports no `failure()`
  (`confirmStopped`); the folder is deleted only after that. A cold session's broker is
  attached and stopped (`stopColdAgent`, `stopBroker` in `HostEngine+BrokerEnds.swift`); one
  that is unreachable is looked at again first, so ending it needs no Resume.
  Unproven: the session stays, unreachable, with its row and checkout. A restart, a switch
  into bypass and `/add-dir` stop the agent the same way and fail with `notStoppedCode` when
  the stop is not proven: nothing is started again, no mode is stored and no folder is given.
- **A reaped agent** (`reapAgent`) counts as gone only once no process has its identity, polled
  until `drainLimit`; until then the session stays unreachable and its folder stays. A dead
  broker's agent is reaped at start even when its session is not stored.
- **After a turn ends**, `checkpointIfAtRest` asks the driver to cut the journal
  (`DurableSession.checkpoint`, which refuses while anything is open or untaken). The drivers
  pin their own handshake.
- **The quit** (`shutdownSessions`, `detachSessions`) detaches every durable agent.
- **A Codex session's policy** (`AgentEvent.policy`) is stored as it is reported
  (`keepPolicy`, `Store.setPolicy`) and handed back on every launch and attach
  (`AgentLaunchSpec.lastAppliedPolicy`), so a session restored from a cut journal keeps it.
- **The terminal hand-off** (`HostEngine+Handoff.swift`): after the stopped agent's `exited`,
  the window waits until its broker has written its final journal and let go of its folder
  (`brokerEnded`). A session with no driver counts as having an agent while it is
  unreachable or a scan still finds its broker (`hasBrokeredAgent`); a dead broker's journal
  is collected first.

## Tests

`Tests/MCHostTests/Broker/` also holds the broker's tests: `AgentBrokerTests.swift` (output,
replay, back-pressure, the exit), `AgentBrokerHostTests.swift` (attaching, writes, stops,
power), `BrokerServerTests.swift` (the socket and `BrokerChannel`), `BrokerArgumentsTests.swift`,
`AgentBrokerEndTests.swift` (the bounded end, `meta.json`, paced replay),
`JournalDropTests.swift`, `BrokerMainTests.swift` and `BrokerIntegrationTests.swift`, which runs `BrokerMain` in the
test process with a real socket and a `/bin/sh` agent. `BrokerTestSupport.swift` has the
scripted agent, the fake host and the manual clock.

`scripts/broker-smoke.sh` runs the real executable with `--detach`, kills the process that
started it and checks that the broker and its socket are still there, then that `SIGTERM`
ends it with a final journal. It runs only with `OCTOPOD_BROKER_SMOKE=1` and is not part of
`scripts/check.sh`.

For the host's side, in the same folder: `BrokerTransportTests.swift` (reaching the broker,
the replay, the live stream, a broker that is gone, detaching),
`BrokerTransportRequestTests.swift` (writes, the stop, checkpoints, the pin),
`BrokerLauncherTests.swift` (what the launcher program is given, the real runner with
`/bin/sh` scripts, the installed copies), `BrokerScannerTests.swift` and
`BrokerRoundTripTests.swift`, which runs `BrokerMain` in the test process behind a
`BrokerTransport`: launch, write, detach, attach, replay, stop, and a second launch that is
refused with 73. `Tests/MCHostTests/Support/Drive/FakeBroker.swift` is a broker in memory
that a test scripts: it can refuse, stall, drop the connection or vanish. The waits of
the transport, the launcher and the scanner are on a `ManualBrokerClock` in every suite but
the round trip, which uses the real clock and asserts no time.

For the journal and the wire, `Tests/MCHostTests/Broker/`: `JournalTests.swift` (also `SystemJournalFiles` and the
`FaultyJournalFiles` double that makes a full disk), `JournalCompactionTests.swift`,
`JournalReaderTests.swift`, `BrokerWireTests.swift` and `BrokerPathsTests.swift`. They work in
a temporary folder and never touch the app's data.
