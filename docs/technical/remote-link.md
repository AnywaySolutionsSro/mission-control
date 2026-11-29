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
| Acknowledgements (shared by both sides) | `Sources/MCProtocol/LinkAck.swift` |
| The host's connection loop | `Sources/MCHost/Engine/ControlServer.swift` |
| The host's one writer per connection | `Sources/MCHost/Engine/ClientWriter.swift`, `OutboundScheduler.swift`, `FlowWindow.swift` |
| The host's request lanes | `Sources/MCHost/Engine/RequestLanes.swift` |

## Flow control

Between the host and the laptop sit `mc-relay`, sshd and the network. sshd alone takes about
2 MiB from the host before the host's writes slow down. On a link that carries 100 KB/s that
is 20 s of data in front of anything the host sends next, and the host cannot see it.

So the client says how much it has received, and the host keeps only a window of
unacknowledged bytes on the way.

- **The acknowledgement rides in the ping.** `ClientMessage.ping(nonce:)` is unchanged on the
  wire. `LinkAck.nonce(received:sequence:)` packs into the nonce a mark (bit 62), the bytes
  received on this connection (50 bits; every line plus its newline) and a 12-bit sequence.
  The host echoes the nonce in `pong` as before.
- **Compatibility.** An older client's nonces are small counters without the mark:
  `LinkAck.received(in:)` returns nil and the host never holds that client back. An older host
  just echoes the nonce.
- **When the client acknowledges.** `Pinger` (in `Heartbeat.swift`) counts bytes with
  `ReceiveCounter`. A ping goes out: at once when the snapshot arrives (before the client asks
  for anything), every `Heartbeat.interval`, and whenever `LinkAck.ackEveryBytes` (16 KiB)
  arrived since the last ping.
- **The window.** `OutboundScheduler` counts bytes written and bytes acknowledged. With a
  window, a line starts only if it fits (`inFlight + line ≤ window`) or less than 16 KiB is on
  the way. The second rule means a host that waits is always owed an acknowledgement.
- **Its size.** `FlowWindow`: a quarter second (`horizon`) of the delivery rate, between
  64 KiB and 1 MiB. The rate is what was acknowledged over at least 200 ms, and the best of
  the last 5 samples counts.
- **Untrusted input.** An acknowledgement that goes backwards or exceeds the bytes written is
  ignored (`OutboundScheduler.acknowledge`).

## Priority lanes on the host

`ClientWriter` is the only thing that writes to a control connection. Replies, the event
stream, timeline and supervisor pushes (`ClientOutbox`), health samples (`HealthWatch`) and
port lists (`PortWatcher.intercept`) all go through it.

`OutboundScheduler` picks the next line:

1. **Pongs.** Always, window or not. Only the newest 8 are kept.
2. **`urgent`**: every `ServerMessage.event` (decisions, session state, the snapshot). The
   whole event stream is one lane because a client drops an event whose `seq` is not above
   the last one it saw. Urgent lines may exceed the window by 64 KiB.
3. **`normal`**: replies, `timeline`, supervisor messages, health, ports.
4. **`bulk`**: `artifactChunk`, `fileChunk`, `fileDiff`. After 8 normal lines in a row a
   waiting bulk line goes, so bulk is never starved.

A lane keeps its own order. A lane holds 32 lines; `ClientWriter.send` waits while its lane is
full. That wait is how a slow client pushes back: the event stream's buffer (1 024) and
`ClientOutbox` (256) then overflow and cut the client off, as before, and it reconnects from a
snapshot.

Lines cannot interleave. A line that has started is finished, so priority decides only which
line starts next. Large lines are kept small at the source where the client controls them
(see Chunk sizes).

## The host keeps reading

`ControlServer.serve` only reads. For each line:

- `ping` is answered at once through `ClientWriter.answerPing`, which also takes the
  acknowledgement.
- `hello`, `relayHello`, `watchHealth` and `unwatchHealth` are handled in the loop; they do
  not wait for the client.
- Every other request goes to `RequestLanes`: two serial queues of 8 requests each.
  `slow` takes the requests that can take long or answer with a large chunk (git, review,
  artifacts, attachments, leftover scans, logos, project lists and sources:
  `ClientMessage.isSlowRequest`). `interactive` takes the rest: deciding, interrupting,
  sending, watching. Each lane keeps its order, and messages that depend on each other's
  order share a lane.
- `prepareArtifactDownload` still runs beside the lanes (packing can take minutes).

A decision or an interrupt sent after a slow request is handled while that request runs. If a
lane is full, the loop waits for room.

An invalid line ends the connection: what is queued is dropped, `error("invalid message")`
is written and the socket closes (`ClientWriter.finish(with:)`).

**Silent clients.** Once a client has pinged, the socket gets a 30 s receive timeout
(`ControlServer.silentClientTimeout`, `LineConnection.setReceiveTimeout`). A laptop that slept
or lost its network without closing is dropped then, and its watches, port leases and
subscriber slot are released. A client that never pings is never timed out.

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

`Heartbeat.default`: ping every 2 s, dead after 6 s of silence, probe timeout 2 s, hello
deadline 12 s.

- **Any line is proof of life.** Not only a pong. A slow link that still delivers history is
  alive.
- **Dead link.** At each beat, a link silent for `silenceLimit` is closed. A link that dies is
  found within 8 s. `resetTransport` then runs `ssh -O exit` and the next attempt skips the
  backoff.
- **Probe.** `checkNow()` on a live link sends a ping and closes the link unless any line
  arrives within `probeTimeout`. When no link is up it cuts the backoff short and starts a
  fresh attempt at once.
- **Hello deadline.** A new channel that delivers no line within `helloTimeout` is closed as
  dead. This covers a hung master and a stalled key exchange, which ssh's `ConnectTimeout`
  does not.
- **An older host** that does not announce `HostFeature.ping` is never pinged.

`Backoff.default` waits 0.25, 0.5, 1, 2, then 3 s between failed attempts. The last delay
repeats.

`ReconnectTriggers` call `checkNow()` on wake, when the app returns after 60 s away, and when
the network changes. `PathChangeDetector` counts a change when the path becomes usable, or
its interfaces or its gateways change (two Wi-Fi networks share `en0` but not a gateway).

## ssh options

`SSHOptions.common` for every ssh: `BatchMode=yes`, `ServerAliveInterval=3`,
`ServerAliveCountMax=3` (ssh itself gives up on a dead connection after about 9 s),
`ConnectTimeout=10`.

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

A chunk is one line. `ChunkPacer` sizes the chunks of `ArtifactDownloader` and
`AttachmentUploader` so one takes about 250 ms: it starts at 64 KiB, at most doubles per
chunk, and never goes below 16 KiB or above the protocol's limit (512 KiB). A fast link
reaches full-size chunks after three; a 100 KB/s link settles near 25 KB.

The host decides the size of `fileChunk` (384 KiB), `fileDiff` (512 KiB), a `timeline` reset
(256 KiB per message) and the snapshot. Those are text, which the control channel compresses.

## Measured

`Tests/MCHostTests/Support/DegradedLink.swift` models the path on a virtual clock: a 2 MiB
buffer for sshd, a link of 133 KB/s with a 300 ms stall for each lost segment at 1% loss
(about 100 KB/s net) and 75 ms each way. The client end runs the real `ReceiveCounter`.
`DegradedLinkFlowTests` asserts, while 5 MB of other lines is queued:

| Case | Result |
|---|---|
| An urgent line, other lines up to 64 KiB | 95th percentile under 1 s (measured 0.47–0.86 s) |
| An urgent line, other lines of 256 KiB | 95th percentile under 4 s (measured 2.9 s) |
| The same to a client that does not acknowledge | over 10 s (measured 18 s) |
| Pongs during the backlog | at least one every 2 s |
| A 10 MB/s link | 5 MB in under 1.5 s; urgent lines under 100 ms |

`HeartbeatTests` and `StalledLinkTests` run `HostConnection` on `VirtualClock`
(`Tests/MCClientTests/Support/PingChannel.swift`): a dead link is found at 6 s, a probe at
its timeout, a silent channel at the hello deadline, and all of them still work while a write
hangs.

## Not covered here

- A message has no id yet: text written into a link that then dies is not resent, and an
  interrupt is not queued while reconnecting.
- `hello(cursor:)` is always answered with a full snapshot.
- A timeline update carries whole items, and a cold open sends the oldest items first.
