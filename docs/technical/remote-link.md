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
| ssh options, masters | `Sources/MCClient/Network/SSHOptions.swift`, `SSHControlDirectory.swift`, `SSHMaster.swift`, `Sources/MCClient/SSHCommand.swift` |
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
- **When the client acknowledges.** `Pinger` (`Sources/MCProtocol/LinkAck.swift`) counts bytes
  with `ReceiveCounter`. A ping goes out: at once when the snapshot arrives (before the client
  asks for anything), every `Heartbeat.interval`, and whenever `LinkAck.ackEveryBytes` (8 KiB)
  arrived since the last ping.
- **The window.** `OutboundScheduler` counts bytes written and bytes acknowledged. With a
  window, a line starts only if it fits (`inFlight + line ≤ window`) or less than 8 KiB is on
  the way. The second rule means a host that waits is always owed an acknowledgement.
- **Its size.** `FlowWindow`: a fifth of a second (`horizon`) of the delivery rate, between
  16 KiB and 1 MiB. The rate is what was acknowledged over at least 200 ms, and the best of
  the last 5 samples counts.
- **Untrusted input.** An acknowledgement that goes backwards or exceeds the bytes written is
  ignored (`OutboundScheduler.acknowledge`).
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
| `push` | `timeline`, supervisor messages, port lists, health samples | 256 | the client is cut off (a health sample is just dropped) |
| `normal` | replies to slow requests | 32 | the sender waits |
| `bulk` | `artifactChunk`, `fileChunk`, `fileDiff` | 32 | the sender waits |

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
- `offer` and `answerPing` never wait and never cut off. The read loop uses them.

Lines cannot interleave. A line that has started is finished, so priority decides only which
line starts next. That is why line sizes matter (see Chunk sizes).

## The host keeps reading

`ControlServer.serve` only reads, and never waits for output or for a request. The client's
acknowledgements arrive on this loop; if it waited for room, the replies that need those
acknowledgements could never leave.

For each line:

- `ping` is answered at once through `ClientWriter.answerPing`, which also takes the
  acknowledgement.
- `hello`, `relayHello`, `watchHealth` and `unwatchHealth` are handled in the loop.
- Every other request goes to `RequestLanes`: two serial queues of 32 requests
  (`ControlServer.Limits.requestsPerLane`). `slow` takes the requests that can take long or
  answer with a large chunk (git, review, artifacts, attachments, leftover scans, logos,
  project lists and sources: `ClientMessage.isSlowRequest`). `interactive` takes the rest.
  Each lane keeps its order, and messages that depend on each other's order share a lane.
- A request that finds its lane full ends the connection with `error("too many requests")`.
- `prepareArtifactDownload` still runs beside the lanes (packing can take minutes).

An interactive request's replies go through `ClientWriter.push`, so deciding or interrupting
never waits for the client to take output. A slow request's replies go through `send`.

An invalid line ends the connection: what is queued is dropped, `error("invalid message")`
is written and the socket closes (`ClientWriter.finish(with:)`).

**Laptops that vanish.** For a connection announced by `mc-relay` (`relayHello`):

- from its first ping on, the socket has a 30 s receive timeout (`Limits.silentClient`);
- from the start, a write that makes no progress for 30 s fails (`Limits.stalledWrite`,
  `SO_SNDTIMEO`).

Either ends the connection and releases its watches, port leases and subscriber slot. The
Studio's own window is never timed out: its socket closes when it does.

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
| Nonces | acknowledgements (`LinkAck`) | plain counters |

A host without `linkAck` answers a ping in turn, behind a slow request, so it keeps the limits
it was built for. A host that announces neither is never pinged.

- **What counts as life.** Any line, and any bytes of a line still arriving
  (`ByteChannel.bytesReceived`, counted in `DescriptorChannel` as they are read). A 1 MiB
  snapshot on a slow link completes nothing for ten seconds; it is not silence.
- **Dead link.** At each beat, a link silent for `silenceLimit` is closed. With the default
  limits a link that dies is found within 8 s. `resetTransport` then runs `ssh -O exit` and the
  next attempt skips the backoff.
- **Probe.** `checkNow()` on a live link sends a ping and closes the link unless anything
  arrives within `probeTimeout`. When no link is up it cuts the backoff short and starts a
  fresh attempt at once.
- **Hello deadline.** A new channel that delivers nothing within `helloTimeout` (12 s) is
  closed as dead. While its first line is still arriving the deadline is renewed. This covers
  a hung master and a stalled key exchange, which ssh's `ConnectTimeout` does not.

`Backoff.default` waits 0.25, 0.5, 1, 2, then 3 s between failed attempts. After 10 failures
in a row (about 22 s) it waits 20 s between attempts. A check (below) starts over at once.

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

`SSHMaster.exit()` asks both masters of the key to exit, at the same time.

The longest socket name is `/k-c-` plus 40 hex characters plus ssh's 17-character temporary
suffix; `SSHControlDirectory.isUsable` checks it against the 103-byte limit.

## Chunk sizes

A chunk is one line, and a started line cannot be overtaken.

- **Downloads and uploads.** `ChunkPacer` sizes the chunks of `ArtifactDownloader` and
  `AttachmentUploader` so one takes about 250 ms: it starts at 64 KiB, at most doubles per
  chunk, and never goes below 16 KiB or above the protocol's limit (512 KiB). A fast link
  reaches full-size chunks after three; a 100 KB/s link settles near 25 KB.
- **Timeline.** `TimelineService.Settings.maxMessageBytes` is 64 KiB (it was 256 KiB). An
  item larger than that travels alone; an item over `maxItemBytes` (256 KiB) is dropped, as
  before.
- **Still large.** `fileChunk` (384 KiB), `fileDiff` (512 KiB) and the snapshot. They are
  text, which the control channel compresses, and they are answers to something the user
  asked for.

## Measured

`Tests/MCHostTests/Support/DegradedLink.swift` models the path on a virtual clock:

- a 2 MiB buffer for sshd;
- 75 ms each way and 1% loss per segment, each loss a 150 ms stall (fast retransmit in a
  flowing stream), at 114 KB/s between stalls: about 100 KB/s net of **wire** bytes;
- JSON lines take a third of their size on the wire (`ControlStreamCompressionTests` asserts
  at least that ratio); binary chunks take their full size;
- the client end runs the real `Pinger`: acknowledgements, heartbeat and the silence rule.

`DegradedLinkFlowTests`, 95th percentile over 5 seeds of 30 s each, with 5 MB queued:

| What | Budget (spec §8a.1) | Measured |
|---|---|---|
| An event (approval card) behind timeline history (64 KiB messages) | ≤ 500 ms | 468 ms |
| An event behind a download (20 KB binary chunks) | ≤ 500 ms | 274 ms |
| An interactive reply behind history / a download | ≤ 600 ms | 468 ms / 274 ms |
| An event behind 256 KiB timeline messages (the old size) | | 1.1 s |
| An event, client that does not acknowledge | | over 10 s (not delivered within 30 s) |
| 120 s of backlog: link declared dead | never | never; longest gap between pongs 0.64 s |
| A 1 MB line (about 10 s on the wire) | not silence | link kept |
| A 10 MB/s link: 5 MB of 64 KiB chunks | | under 1.5 s; events under 100 ms |

The numbers depend on the model. With a 300 ms stall per loss (133 KB/s between stalls) the
card behind history measures 613 ms and behind a download 401 ms. Behind uncompressed 64 KiB
chunks it measures 862 ms: that is why downloads are paced to smaller chunks.

`HeartbeatTests` and `StalledLinkTests` run `HostConnection` on `VirtualClock`
(`Tests/MCClientTests/Support/PingChannel.swift`): a dead link is found at 6 s, a probe at
its timeout, a silent channel at the hello deadline, a line that trickles in for 10 s keeps
the link, an older host keeps 15 s / 30 s, and all of the first three still work while a
write hangs.

## Not covered here

- A message has no id yet: text written into a link that then dies is not resent, and an
  interrupt is not queued while reconnecting.
- `hello(cursor:)` is always answered with a full snapshot.
- A timeline update carries whole items, and a cold open sends the oldest items first.
