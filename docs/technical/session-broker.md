# Session broker: journal, wire and replay contract

> This area is being rebuilt. The tmux engine is replaced by structured drivers and a durable
> per-session broker; see `docs/superpowers/specs/2026-11-29-structured-sessions-design.md`
> (§6a and §7a). Today the code holds the journal, the wire types, the paths and the replay
> contract. No broker process, transport or driver uses them yet.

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

## Tests

`Tests/MCHostTests/Broker/`: `JournalTests.swift` (also `SystemJournalFiles` and the
`FaultyJournalFiles` double that makes a full disk), `JournalCompactionTests.swift`,
`JournalReaderTests.swift`, `BrokerWireTests.swift` and `BrokerPathsTests.swift`. They work in
a temporary folder and never touch the app's data.
