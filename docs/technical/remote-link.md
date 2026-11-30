# The laptop's link: transport

How a MacBook client reaches the Studio's host and what keeps that link fast and honest on a
slow or lossy network. The path is:

`HostConnection` → `SSHChannel` (`/usr/bin/ssh … nc -U <socket>`) → sshd → `mc-relay` (the
forced command of the app's key) → the host's control socket → `ControlServer`.

Everything on it is newline-framed JSON (`LineCodec`, at most 1 MiB per line). The messages
are in `Sources/MCProtocol/Messages.swift`. This page covers the transport under them. The
findings it answers are in `docs/research/2026-11-29-remote-link-audit.md`.

The restricted key is unchanged by anything here: the `authorized_keys` line
(`Sources/MCAccess/AuthorizedKeyLine.swift`), the commands `mc-relay` accepts
(`Sources/MCRelayKit/RelayRequest.swift`) and the pinned host key. Every ssh option below is
a client-side option or is negotiated by the transport.

## Where the code is

| What | File |
|---|---|
| The client's connection, reconnects | `Sources/MCClient/HostConnection.swift` |
| Sending: queue and writer task | `Sources/MCClient/HostConnection+Sending.swift`, `Sources/MCClient/Network/SendQueue.swift` |
| Liveness: pings, silence, probe, hello deadline | `Sources/MCClient/Network/Heartbeat.swift` |
| Reconnect delays | `Sources/MCClient/Backoff.swift` |
| Wake, network change, return to the app | `Sources/MCClient/Network/ReconnectTriggers.swift` |
| ssh options, masters | `Sources/MCClient/Network/SSHOptions.swift`, `SSHControlDirectory.swift`, `SSHControlPathQuery.swift`, `SSHMaster.swift`, `Sources/MCClient/SSHCommand.swift` |
| Pipe and socket I/O | `Sources/MCClient/DescriptorChannel.swift` |
| Chunk sizes of downloads and uploads | `Sources/MCClient/Network/ChunkPacer.swift` |
| Acknowledgements and the client's `Pinger` (shared by both sides) | `Sources/MCProtocol/LinkAck.swift`, `HostFeature.swift` |
| The host's connection loop | `Sources/MCHost/Engine/ControlServer.swift` |
| The host's one writer per connection | `Sources/MCHost/Engine/ClientWriter.swift`, `OutboundScheduler.swift`, `FlowWindow.swift` |
| The host's request lanes | `Sources/MCHost/Engine/RequestLanes.swift` |

## Flow control

Between the host and the laptop sit `mc-relay`, sshd and the network. sshd alone takes about
2 MiB from the host before the host's writes slow down. On a link that carries 100 KB/s that
is 20 s of data in front of anything the host sends next, and the host cannot see it.

So the client says how much it has received, and the host keeps only a window of
unacknowledged bytes on the way.

- **Negotiation.** A host that does this announces `HostFeature.linkAck` in its snapshot. Only
  then does a client send acknowledgements and use the fast liveness limits (see Liveness).
- **The acknowledgement rides in the ping.** `ClientMessage.ping(nonce:)` is unchanged on the
  wire. `LinkAck.nonce(received:sequence:)` packs into the nonce a mark (bit 62), the bytes
  received on this connection (50 bits; every line plus its newline) and a 12-bit sequence.
  The host echoes the nonce in `pong` as before. This is the interim form; a message case of
  its own may replace it.
- **Compatibility.** A nonce without the mark (an older client, or a current client talking to
  a host without `linkAck`) carries no acknowledgement: `LinkAck.received(in:)` returns nil and
  the host never holds that client back.
- **What it counts.** The larger of two numbers: the bytes of the lines received
  (`ReceiveCounter`), and the bytes the channel has read (`ByteChannel.bytesReceived`), which
  includes a line still arriving.
- **When the client acknowledges.** `Pinger` (`Sources/MCProtocol/LinkAck.swift`) keeps the
  count. A ping goes out: at once when the snapshot arrives (before the client
  asks for anything), every `Heartbeat.interval`, whenever a step arrived since the last ping,
  and, while at least `LinkAck.minimumAckBytes` (256) are unacknowledged counting the bytes of
  a line still arriving (`Pinger.owesAck`), every `Pinger.ackPoll` (100 ms;
  `HostConnection.scheduleAckPoll`). The poll ends at the first look that finds less owed, so an
  idle link has none, and a pong (about 40 bytes) never starts one.
- **Only a client that announced `ClientFeature.adaptiveAck`, talking to a host that announced
  `HostFeature.adaptiveAck`,** takes the step and the poll below (`Pinger.adapts`, set from
  the snapshot's features with each connection, like `acknowledges`; false with an L1-era host,
  which would answer each poll with a pong), and only for it does the host use the floor rules
  (`ClientWriter.useAdaptiveAck`, `OutboundScheduler.adaptsToSlowLinks`). An L1-era client
  acknowledges every 8 KiB and at the heartbeat; admitted by time it would get a fraction of the
  link and could be cut off, so it keeps the window's rule
  (`SlowLinkFlowTests.anOlderClientIsNotStarvedAtTheFloor`).
- **The step** (`ReceiveCounter.step`) is a tenth of a second of the link (`ackHorizon`), at the
  best rate of the last 5 samples of 200 ms, between 256 bytes and `LinkAck.ackEveryBytes`
  (8 KiB). It is 8 KiB until the client has measured the link; a gap of over a second is no
  sample.
- **The window.** `OutboundScheduler` counts bytes written and bytes acknowledged. With a
  window, a line starts only if it fits (`inFlight + line ≤ window`) or less than 8 KiB is on
  the way. The second rule means a host that waits is always owed an acknowledgement. So
  what may be on the way is the window plus one line: at its 16 KiB floor, 16 KiB plus the
  line that started under 8 KiB (urgent and interactive lines may add 16 KiB more).
- **Its size.** `FlowWindow`: a fifth of a second (`horizon`) of the delivery rate, between
  16 KiB and 1 MiB. The rate is what was acknowledged over at least 200 ms, and the best of
  the last 5 samples counts.
- **Pongs to a busy client that adapts** (`OutboundScheduler.answersPing`): a ping that
  acknowledges gets a pong at most every 2 s (`pongInterval`) while more than 256 bytes or a
  queued line are on the way; those lines prove the link as well. A pong for every
  acknowledgement would take a fifth of a 16 kbit/s link. Every other ping is answered, and an
  idle link always answers, so a probe is never left without a reply.
- **At the floor** (`FlowWindow.isAtFloor`): when the link carries less than 16 KiB in half a
  second (below about 32 KB/s), 16 KiB on the way would hold an approval back for over half a
  second. Then:
  - the link's rate (`FlowWindow.rate`) is the best of the last 5 samples the link limited:
    lines waited for the window, or more was on the way than twice what the sample delivered
    at both its start and its end. A quiet or bursty sample never counts, so a fast link that
    is idle is not taken for a slow one. At the floor, a sample in which lines waited only for
    the host's own admission may raise the rate but never lower it: only a standing queue says
    the link is slower, so the host never takes its own throttling for the link;
  - a line of a lane without a reserve (`push`, `normal`, `bulk`) starts only when it fits
    `admissionBytes` (0.4 s of the link plus one piece, at most the window: the piece keeps the
    next line going while the last one's acknowledgement is on its way back) or when less
    than 256 bytes are on the way; the client's small step and its poll keep the host from
    waiting for the heartbeat;
  - a long line goes in pieces of `pieceBytes` (0.2 s of the link, at least 512 bytes) to a
    client that joins them (see Chunk sizes).

  Bound: in front of an approval there is at most `admissionBytes` plus one piece: 0.4 s of
  the link and two pieces (about 0.8 s at 2 KB/s), against 16 KiB plus one line before. A
  current client still gets the whole link: on 16 kbit/s, as many lines as an L1-era client
  in the same feed (`anOlderClientIsNotStarvedAtTheFloor`). Urgent and interactive lines
  keep the window's rule. The degraded link of spec §8a.1 (about 100 KB/s) is never at the
  floor.
- **Untrusted input.** An acknowledgement that goes backwards is ignored
  (`OutboundScheduler.acknowledge`).
- **When the two counts drift.** Both sides count bytes on their own, and nothing else keeps
  them equal.
  - A client that counts *more* than was written: the acknowledgement is taken as "everything
    written" and the host logs it once per connection. The stream keeps flowing; flow control
    is off for that connection.
  - A client that counts *less*: the window never empties. After 15 acknowledgements in a row
    that bring nothing new while lines wait (30 s at one ping every 2 s), the host logs it and
    ends the connection with `error("link out of step, reconnect")` (a `failure` to a client
    that announced structured errors), so the client reconnects
    with both counts at zero (`OutboundScheduler.isMute`, `ClientWriter.acknowledge`). The
    error makes it a failed link for the client's backoff.
  - A slow line is not a stall. The acknowledgement carries the channel's own byte count
    when that is ahead of the finished lines, so a 533 KiB logo at 15 KB/s (36 s) advances
    the count with every ping.
- **Before the first acknowledgement** the host does not limit a client. A current client
  pings as soon as the snapshot is in.

## Priority lanes on the host

`ClientWriter` is the only thing that writes to a control connection. Replies, the event
stream, timeline and supervisor pushes (`ClientOutbox`), health samples (`HealthWatch`) and
port lists (`PortWatcher.intercept`) all go through it.

`OutboundScheduler` picks the next line: pongs first (always, window or not; only the newest
8 are kept), then the lanes in this order.

| Lane | Carries | Holds | When full |
|---|---|---|---|
| `urgent` | every `ServerMessage.event`: decisions, session state, the snapshot | 1 024 | the client is cut off |
| `interactive` | replies to interactive requests (deciding, interrupting, sending, watching) | 64 | the client is cut off |
| `push` | `timeline`, `timelineAppend`, `inputState`, supervisor messages, port lists, health samples | 256 | the client is cut off (a health sample is just dropped) |
| `normal` | replies to slow requests | 32 | the sender waits |
| `bulk` | `artifactChunk`, `fileChunk`, `fileDiff`, `projectLogo`, `projectLogoCandidates` | 32 | the sender waits |

- The whole event stream is one lane because a client drops an event whose `seq` is not above
  the last one it saw.
- `urgent` and `interactive` lines may exceed the window by 16 KiB.
- After 8 lines of `interactive`, `push` or `normal` in a row, a waiting bulk line goes.
- A lane keeps its own order.

**Three ways in** (`ClientWriter`):

- `push` never waits. If the lane is full the client is cut off at once and reconnects from a
  snapshot. The event stream and `ClientOutbox` are drained as they fill
  (`ControlServer.forward`), so "a client that falls behind is cut off" holds even while the
  window is full, and nothing is silently missing.
- `send` waits while its lane is full. Only the replies to slow requests use it.
- The timeline is the one producer that paces itself: `ClientOutbox.room` says how many
  messages fit (half the push lane, less what waits in it), and `TimelineService` sends no
  more than that per tick. A slow link gets history at the rate it carries instead of being
  cut off.
- `offer` and `answerPing` never wait and never cut off. The read loop uses them.

Lines cannot interleave. A line that has started is finished, so priority decides only which
line starts next. That is why line sizes matter (see Chunk sizes).

**Squashing in the push lane** (`Sources/MCHost/Engine/OutboxSquash.swift`, spec §8a.7). A
message of one line queued in `push` is squashed into what waits there
(`OutboundScheduler.enqueue(squashing:line:in:encode:)`, which keeps each line's message in
`OutboundScheduler.Queued`):

- an append to an item merges into the last waiting message for that item when that one is an
  append ending where the new one starts (merged text at most 8 KiB, `maxMergedBytes`);
- a whole item drops the appends to it that wait after its last whole message, and replaces
  that message in place when it carries the item alone. A message of several items is never
  changed: the item goes again later instead, which keeps every row where it was;
- a reset drops every timeline message and append that waits for its session, never across
  it: nothing waiting before a reset is changed by what comes after it;
- events and `inputState` are never squashed and go before every timeline update that waits.

A squashed message is encoded again. One that cannot be, or comes out longer than both the new
line and 32 KiB, leaves the lane as it was, and the new line is queued at its end. Pieces of a
long line (below) are queued as bytes without a message and are never squashed. A client
applying the squashed lane ends with the same conversation as one applying every message.

## The host keeps reading

`ControlServer.serve` only reads, and never waits for output or for a request. The client's
acknowledgements arrive on this loop; if it waited for room, the replies that need those
acknowledgements could never leave.

For each line:

- `ping` is answered at once through `ClientWriter.answerPing`, which also takes the
  acknowledgement.
- `hello`, `relayHello`, `watchHealth` and `unwatchHealth` are handled in the loop.
- Every other request goes to `RequestLanes`: four serial queues, each bounded by 256
  requests and 4 MiB of queued lines (`ControlServer.Limits`), chosen by
  `ClientMessage.requestLane`.
  - `slow` takes the requests that can take long or answer with a large chunk (git, review,
    artifacts, attachments, leftover scans, logos, project lists and sources:
    `ClientMessage.isSlowRequest`).
  - `decisions` takes `decide` and `answerQuestion`.
  - `watches` takes `watchTimeline` and `unwatchTimeline`.
  - `interactive` takes the rest, among them `sendText`, `startSession`, `resumeSession` and
    `restartSession`, which may wait for a cold agent to start.

  Each lane keeps its order, and messages that depend on each other's order share a lane: a
  session's input, its cancel and its interrupt (an interrupt never overtakes the text sent
  before it); a watch and its unwatch. A send that starts a cold agent therefore holds only
  `interactive`: a verdict or a watch sent after it is handled at once. A verdict and an
  interrupt sent one after the other may be handled in either order; the first to reach the
  decision wins, as with two clients.
- **Coalescing.** A read of the current state replaces an older one for the same thing that
  is still queued: `gitStatus` per target, `fileDiff` per file and base, `listChanges` per
  session and base, `listArtifacts` per session (`ClientMessage.coalescingKey`). Switching
  sessions quickly costs one request, not one per switch. A request that changes something
  is never coalesced.
- **A full lane.** The request that finds no room is answered with
  `error("too many requests")`. The connection stays up.
- `prepareArtifactDownload` still runs beside the lanes (packing can take minutes).

The replies of every lane but `slow` go through `ClientWriter.push`, so deciding or
interrupting never waits for the client to take output. A slow request's replies go through
`send`.

An invalid line ends the connection: what is queued is dropped, `error("invalid message")`
is written and the socket closes (`ClientWriter.finish(with:)`).

**Laptops that vanish.** For a connection announced by `mc-relay` (`relayHello`):

- from `relayHello` until its first ping, the socket has a 120 s receive timeout
  (`Limits.silentBeforePing`), so a laptop that vanishes before it pings lets go of its slot;
- from its first ping on, the receive timeout is 30 s (`Limits.silentClient`);
- from the start, a write that makes no progress for 30 s fails (`Limits.stalledWrite`,
  `SO_SNDTIMEO`).

Either ends the connection and releases its watches, port leases and subscriber slot. The
Studio's own window is never timed out: its socket closes when it does.

A client cut off because a lane it must not wait on is full (`ClientWriter.push`) has its
connection closed at once (`ClientWriter.close` calls its `hangUp`, which shuts the socket
down). A write blocked on a client that takes nothing then fails, so the slot is let go
also for a local peer, which has no send timeout.

## The client never waits for the link

`HostConnection.send` queues a line in `SendQueue` and returns. One task per channel
(`runWriter`) writes. A full ssh pipe holds up that task only: reading, the heartbeat and
`checkNow()` go on.

- **Order.** The newest ping first (older unwritten pings are replaced), then every other
  message in the order sent, then attachment messages. An interrupt never overtakes the text
  sent before it. A decision sent during an upload waits for one chunk at most.
- **Bound.** At most `HostConnection.defaultSendLimitBytes` (4 MiB) wait. Past that, `send`
  throws `ConnectionError.backpressure`. A ping is always accepted.
- **Failure.** A write that fails on a live link marks it dead: the next attempt starts at
  once on a fresh transport. A channel that never took `hello` just ends and the backoff
  applies.
- **Pipes.** `DescriptorChannel.write` runs on its own dispatch queue, so a blocked write
  never holds a thread of the cooperative pool. Closing the channel ends ssh, which ends the
  write.

`send` succeeding means queued. It does not mean written or processed.

## Liveness

| | `Heartbeat.default` | `Heartbeat.legacy` |
|---|---|---|
| Used with a host that announces | `ping` and `linkAck` | `ping` only |
| Ping every | 2 s | 15 s |
| Dead after silence of | 6 s | 30 s |
| Probe timeout | 2 s | 3 s |
| Hello deadline, renewed up to | 12 s, 60 s in all | 12 s, 60 s in all |
| Nonces | acknowledgements (`LinkAck`) | plain counters |

A host without `linkAck` answers a ping in turn, behind a slow request, so it keeps the limits
it was built for. A host that announces neither is never pinged.

- **What counts as life.** Any line. Bytes of a line still arriving count too
  (`ByteChannel.bytesReceived`, counted in `DescriptorChannel` as they are read), 2 KiB at a
  time (`Pinger.progressFloorBytes`): a 1 MiB snapshot on a slow link is not silence, but a
  byte now and then is. The floor works out at about 340 bytes a second.
- **Dead link.** At each beat, a link silent for `silenceLimit` is closed. With the default
  limits a link that dies is found within 8 s. `resetTransport` then runs `ssh -O exit` and the
  next attempt skips the backoff.
- **Probe.** `checkNow()` on a live link sends a ping and closes the link unless the host is
  heard after that moment and within `probeTimeout`: a line, or 2 KiB of one. What arrived
  before the probe does not answer it. When no link is up it cuts the backoff short and starts a
  fresh attempt at once.
- **Hello deadline.** A new channel that delivers nothing within `helloTimeout` (12 s) is
  closed as dead. While its first line is still arriving (2 KiB or more since the last
  deadline) the deadline is renewed, up to `helloLimit` (60 s) in all. This covers a hung
  master and a stalled key exchange, which ssh's `ConnectTimeout` does not.

`Backoff.default` waits 0.25, 0.5, 1, 2, then 3 s between failed attempts. After 10 failures
in a row (about 22 s) it waits 20 s between attempts. A check (below) starts over at once.
A link the host ended with an error (`error` or `failure`) as its last word counts as a failed attempt, so a host
that keeps refusing is not asked again every quarter second. A pong after the error shows
the host went on, and the drop that follows is an ordinary one.

`ReconnectTriggers` call `checkNow()` on wake, when the app returns after 60 s away, and when
the network changes. `PathChangeDetector` counts a change when the path becomes usable, or
its interfaces or its gateways change (two Wi-Fi networks share `en0` but not a gateway).

## ssh options

`SSHOptions.common` for every ssh: `BatchMode=yes`, `ConnectTimeout=10`, and keep-alives:
`ServerAliveInterval=3`, `ServerAliveCountMax=3` for the control channel (ssh itself gives up
on a dead connection after about 9 s), 15 and 2 for terminals and port forwards.

With multiplexing (`SSHControlDirectory`), each key has two masters:

| Master | `ControlPath` name | Carries | Compression |
|---|---|---|---|
| Control, user's keys | `c-%C` | the control channel | yes |
| Shared, user's keys | `%C` | live terminals | no |
| Control, app's key | `k-c-%C` | the control channel | yes |
| Shared, app's key | `k-%C` | live terminals | no |

ssh compresses per connection, not per channel. A separate master is what lets the JSON
stream be compressed while terminals are not. It also keeps a busy terminal off the TCP
connection that carries approvals. `SSHCommand.arguments` always builds the control
channel's argv with `SSHOptions.forControlChannel`. `Tests/MCProtocolTests/LinkAckTests.swift`
checks that a representative stream shrinks at least 3 times under zlib.

A port forward uses no master: `PortForwardCommand` sets `ControlMaster=no` and opens its own
connection.

`SSHMaster.exit()` asks both masters of the key to exit, at the same time. Beside each
`ssh -O exit` it runs `ssh -G` with the same options (`SSHControlPathQuery`,
`Sources/MCClient/Network/SSHControlPathQuery.swift`). `ssh -G` prints the configuration ssh
would connect with, the user's ssh config applied, and exits without connecting; its
`controlpath` line is the master's `ControlPath` with `%C` expanded (the SHA-1 of the local
host, host, port, user and jump host). Output that does not end within the timeout, is over
64 KiB, or has no single `controlpath` line names nothing.

A master's socket is removed only when that master is proven dead
(`SSHControlDirectory.removeDeadSocket(reportedBy:expandedPath:controlPath:)`):

- its own `ssh -O exit` wrote `Control socket connect(<path>): Connection refused`;
- `<path>` is exactly the path `ssh -G` printed for that master, and has the master's shape:
  the directory, the master's prefix (none, `c-`, `k-` or `k-c-`) and exactly 40 lowercase hex
  characters;
- the file is a socket owned by this user (`lstat`, no symlink is followed);
- a `connect()` to it fails with `ECONNREFUSED`;
- it is still the same file (device and inode) when it is unlinked.

Nothing else in the directory is touched. A master whose `-O exit` timed out keeps its socket.
So do ssh's temporary socket names (the 17-character suffix), the other key's and the other
channel's masters, other hosts' masters (same key included), and anything in another folder.
One exception: a live master whose mux backlog is full refuses a connect like a dead one
(Darwin), so its socket is removed; that master then keeps running until `ControlPersist` ends.
The dev and the installed app share `~/Library/Caches/mc-ssh`. For the same host and key they
compute the same `%C` name, so they share that master; it is removed only when dead. ssh itself
also unlinks a socket nobody listens on when the next connection with `ControlMaster=auto`
starts. Names are not made per app: that would leave the masters running under the old names
unreachable.

The longest socket name is `/k-c-` plus 40 hex characters plus ssh's 17-character temporary
suffix; `SSHControlDirectory.isUsable` checks it against the 103-byte limit.

## Chunk sizes

A chunk is one line, and a started line cannot be overtaken. So the lines that carry bulk
are kept small. To a client that announced `ClientFeature.lineParts`, every line outside the
event stream that is longer than the window's `pieceBytes` (32 KiB, less at the floor) goes in
pieces (`ServerMessage.linePart`, see
[wire-protocol.md](wire-protocol.md#long-lines-in-pieces)). Until the link has been measured
(the first sample the link limited) the piece size is 8 KiB (`LineParts.unmeasuredPieceBytes`),
so a long line at the start of a slow link holds a card back for less. The scheduler cuts a line when it
is next to go (`OutboundScheduler.cutLongLines`), so the pieces fit the link as it is then, and
a line still waiting can still be squashed whole. A line in pieces takes one place in its lane
(`Queued.rest`), so its pieces never take another message's room. An older client gets each
line whole, as in the table.

| What | Line size | Who decides |
|---|---|---|
| `timeline` messages | 32 KiB (`TimelineService.Settings.maxMessageBytes`; an item larger than that travels alone, up to `maxItemBytes`, 768 KiB) | host |
| `fileChunk` | 32 KiB of text (`ReviewLimits.chunkBytes`) | host |
| Download and upload chunks | 16 KiB at first, doubling to 512 KiB while a chunk takes under 250 ms (`ChunkPacer`); a 100 KB/s link settles near 25 KB | client |
| `fileDiff` | up to 512 KiB, in pieces of at most 32 KiB (`LineParts`) | host |
| `projectLogo`, `projectLogoCandidates` | in pieces of at most 32 KiB (`LineParts`) | host |
| A single `timeline` item over 32 KiB | in pieces of at most 32 KiB (`LineParts`) | host |
| `timelineAppend` | at most 15.5 KiB of text (`TimelineService.appendBytes`), cut like any line when longer than the link's piece | host |
| The snapshot | up to 1 MiB, once per connection | host |

- **History is not slower for being cut small.** `TimelineService` sends up to
  `maxBytesPerTick` (256 KiB) per watcher every 100 ms, in as many messages as that takes:
  about 2.5 MiB/s, what one large message per tick gave before. It sends fewer when the
  client has no room (`TimelineClient.room`).
- **Logos** are asked for 4 at a time (`ProjectLogos.batch` in
  `Sources/MCUI/Model/Project/ProjectLogos.swift`), never more: each answer lets the next
  one go. A logo that does not check out, or the host's "the project has no logo: <path>" (an
  older host names no path; it is then taken for the oldest fetch out), frees its place too
  and is asked for again only after the next project list. So do "unknown project" and
  "too many requests", which name nothing: they free the oldest place and are still shown.
  On the host logos go through the bulk lane.
- **Older clients.** A client that does not announce `lineParts` gets a diff, a logo (a PNG
  of up to 400 KiB, `ProjectLogoLimits.maxPNGBytes`, 533 KiB as base64) or a large item as
  one line, and a card behind it waits as long as that line takes (see Measured).

## Measured

`Tests/MCHostTests/Support/DegradedLink.swift` models the path on a virtual clock. Its
assumptions decide the numbers, so here they are:

- sshd takes 2 MiB from the host before the host's writes block;
- 75 ms each way; 1% of segments (1 200 bytes) are lost;
- a lost segment stalls the link for 225 ms. One round trip (150 ms, fast retransmit) is the
  floor and 300 ms a full retransmission timeout; the budgets are asserted at 225 ms;
- the rate between stalls is set so that the net rate is 100 KB/s of **wire** bytes whatever
  the stall;
- JSON lines take a third of their size on the wire (`ControlStreamCompressionTests` asserts
  at least that ratio on a sample; nothing was measured on a real link); binary chunks take
  their full size;
- the client end runs the real `Pinger`: acknowledgements, heartbeat and the silence rule.

`DegradedLinkFlowTests`: 95th percentile over 20 seeds of 30 s each, one probe a second,
with 5 MB queued. "Card" is an event; "confirm" is an interactive reply and measures the same.

| Stall per loss, compression | Card behind timeline history (32 KiB) | Card behind a download (20 KB chunks) |
|---|---|---|
| 150 ms, 3× | 172 ms | 299 ms |
| **225 ms, 3× (asserted: card ≤ 500 ms, confirm ≤ 600 ms)** | **244 ms** | **370 ms** |
| 300 ms, 3× | 289 ms | 399 ms |
| 225 ms, 2× | 335 ms | 363 ms |
| 300 ms, 2× | 417 ms | 400 ms |

Every row is asserted to stay within the 500 ms budget of spec §8a.1.

| Other cases (225 ms, 3×) | Result |
|---|---|
| Card behind 256 KiB timeline messages (the size before) | 1.1 s |
| Card behind a 512 KiB `fileDiff`, one line (an older client) | 1.8 s |
| Card behind 200 KB binary lines (a large logo, an older client) | 2.3 s |
| Card behind the largest logo, 533 KiB of base64, one line (an older client) | about 5.6 s (from the review's run of this harness) |
| A 533 KiB line at 15 KB/s (36 s), other lines waiting | never declared mute, link kept |
| Card, client that does not acknowledge | not delivered within 30 s |
| 120 s of backlog: link declared dead | never; longest gap between pongs under 2 s |
| A 1 MB line (about 10 s on the wire) | link kept |
| A 10 MB/s link: 5 MB of 64 KiB chunks | under 1.5 s; events under 100 ms |

`LongLinePieceTests` (`Tests/MCHostTests/Engine/DegradedLinkTests.swift`): the same link, 20
seeds of 30 s, the long line sent again and again in its pieces, a card every second. Every
piece's line is at most 32 KiB and the pieces join to the message.

| Card behind, in pieces (asserted ≤ 500 ms) | p95 |
|---|---|
| a 512 KiB `fileDiff` | 153 ms |
| a 400 KiB logo (533 KiB of base64, counted uncompressed) | 358 ms |
| a 768 KiB timeline item | 130 ms |

`DegradedLinkTests` streams through the real `TimelineService` and the real
`OutboundScheduler` behind `DegradedLink`, with the client end decoding and applying what
arrives (`Tests/MCHostTests/Support/StreamRig.swift`): an answer every 2.5 s at 2 000
characters per second, text reaching the service every 10 ms, a card every second.
`DegradedLink(rtt:loss:kbps:)` is the plan's form of the link.

| Case | Asserted | Measured |
|---|---|---|
| One answer of 20 000 characters, 20 deltas/s, steady link: bytes received | ≤ 90 000 (the brief's 60 000 plus the final whole copy) | about 61 KB, of which about 21 KB is the final copy; an older client (whole items every 250 ms) over 200 KB |
| 150 ms, 1% loss, 256 kbit/s, 30 s: lines waiting in the push lane | ≤ 8 | 2 |
| same: updates per second | ≥ 4 | about 20 |
| same: first token on screen, p95 | ≤ 450 ms | about 160 ms |
| same: card on screen, p95 | ≤ 500 ms | about 80 ms |
| 20 ms, no loss: updates per second; first token, median | ≥ 20; ≤ 65 ms | about 20; 12 ms |
| 16 kbit/s, uncompressed (slower than the stream): lines waiting; card on screen, p95, and the first two; updates per second | ≤ 12; ≤ 1 s; fewer than half the fast link's | 9 or fewer; about 700 ms, the first two about 630 and 530 ms (the poll's acknowledgements show the standing queue before the stream piles up); about 1.2 |
| An older client: updates of one item | at least 250 ms apart, the last one whole | holds |

On the 16 kbit/s link the stream itself is more than the link carries: the reply falls behind
by tens of seconds there, while cards still come within a second (see At the floor).

`HeartbeatTests` and `StalledLinkTests` run `HostConnection` on `VirtualClock`
(`Tests/MCClientTests/Support/PingChannel.swift`): a dead link is found at 6 s, a probe at
its timeout, a silent channel at the hello deadline and an endless first line at 60 s; a
line that trickles in at 1 KiB/s keeps the link and one byte per beat does not; an older
host keeps 15 s / 30 s; and the first three still work while a write hangs.

## Not covered here

- An interrupt is not queued while reconnecting. A message carries an id (`sendText`'s
  `clientId`); with a host that announces `confirmsInput`, the client re-sends a message the
  host never confirmed, and the host delivers each id once (`RecentInputs`, see
  [session-engine-structured.md](session-engine-structured.md)).
- `hello(cursor:)` is always answered with a full snapshot.
- A cold open sends the oldest items first.
