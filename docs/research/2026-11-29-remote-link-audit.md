# Remote link audit (MacBook → Studio)

Date: 2026-11-29. Read-only audit of the path
`HostConnection` → `SSHChannel` (`ssh … nc -U`) → sshd → `mc-relay` → `ControlServer`, against the
binding requirement "a reliable replacement for terminal sessions, as fast as a terminal" and
the budgets in `docs/superpowers/specs/2026-11-29-structured-sessions-design.md` §7a rows 3–5 and
§8a.1/§8a.7. No code was changed.

Findings are ranked by user impact on the MacBook. Each one gives evidence (file:line), a
proposal and a test with fakes. Every proposal keeps the restricted-key model: the app key's
`restrict,pty,command="mc-relay …",from=…` line (`Sources/MCAccess/AuthorizedKeyLine.swift:24-27`)
and its own master (`Sources/MCClient/Network/SSHOptions.swift:34-39`) stay unchanged. See §S
at the end.

## Summary

| # | Finding | Impact | Kind of fix |
|---|---|---|---|
| 1 | No end-to-end flow control. The host's bounded queues cannot see the ~2 MiB that piles up in sshd, so live events wait behind stale bulk and the heartbeat can declare a slow link dead (a reconnect loop) | Critical | protocol (acks + credit window) |
| 2 | One unprioritised byte stream. Three writers per connection, bulk replies up to ~700 KB per line, and a host read loop that waits for each reply (ping included) | Critical | host + protocol |
| 3 | The client writes block the `HostConnection` actor: a full ssh pipe freezes delivery, the heartbeat and `checkNow` | High | client |
| 4 | Liveness is slow and fragile: 30–45 s to detect, only a pong counts as proof, no handshake deadline, and a 30 s backoff after the link is back | High | client + SSH options |
| 5 | No compression. The shared ControlMaster means compression, QoS and TCP head-of-line blocking are per master, not per channel | High | SSH options (separate masters) |
| 6 | Sends lost in the gaps: `sendText` has no id or ack, `interrupt` is not queued, and state lag turns sends into "couldn't send" toasts | High | protocol + client |
| 7 | The cold open of a long conversation sends the **oldest** items first, so the tail arrives last | High (on a degraded link) | host |
| 8 | Streaming framing: whole items per update, FIFO outbox that cannot squash, 100 ms file polling | Medium–High (becomes Critical once text streams) | protocol + host |
| 9 | Every reconnect costs a full snapshot plus serial round trips (`cursor` is ignored) | Medium | protocol |
| 10 | Zombie host connections after a silent drop: no send or idle timeout, sshd keep-alive off | Medium | host + sshd/relay |
| 11 | Nagle and IPQoS on a non-pty exec channel (to verify) | Medium (to verify) | SSH options / measurement |
| 12 | Network-change detection compares interface names only, and DERP-relayed Tailscale is not shown | Low–Medium | client |
| 13 | Reconnect UI: the chip shows at once with an attempt counter, and there is no "stale" mark on the conversation | Low | client |
| 14 | Client per-message costs on the main actor | Low | client |

---

## 1. No end-to-end flow control; the host's back-pressure is blind (Critical)

**Evidence**

- Host queues: events use `AsyncStream` `.bufferingOldest(1024)`
  (`Sources/MCHost/Engine/HostEngine+Events.swift:12-13`, `HostEngine.swift:22`). Timeline and
  supervisor pushes go to `ClientOutbox` `.bufferingOldest(256)` (`ClientOutbox.swift:15,31-41`).
  Overflow cuts the client off (`HostEngine+Events.swift:74-81`, `ClientOutbox.swift:37-41`).
- These queues drain as fast as `LineConnection.write` returns (`ControlServer.swift:51-55,
  111-114`). A write returns once the bytes are in the Unix socket buffer. `mc-relay` then
  copies them into sshd's stdin (`RelayBridge.swift:50-68`, 64 KiB at a time), and sshd buffers up
  to the SSH channel window (OpenSSH default ≈ 2 MiB) plus the TCP send buffer.
- So the host sees "drained" while up to ~2–3 MiB sits between sshd and the laptop. At the
  ~100 KB/s that one TCP flow gets at 150 ms RTT with 1% loss (see §D), that is **20–30 s of
  backlog**. Nothing on the host can observe it.
- The heartbeat only accepts a pong as proof of life (`Network/Heartbeat.swift:51-56`), and a
  pong queues behind that backlog. After two unanswered 15 s pings the link is declared dead
  (`Heartbeat.swift:6,34-39`; `HostConnection.swift:134-139`). The reconnect then sends a fresh
  snapshot and the open session is watched again with a paced full resend (`TimelineService.swift:
  106-115,239-255`). That rebuilds the same backlog. The result is a **reconnect loop on a slow
  link** during a cold open of a long conversation or a download.
- §8a.7 "adaptive coalescing while the outbox is behind" and "squashing in the outbox" depend on
  the outbox being behind. With 2 MiB of buffering downstream, it almost never is.

**Proposal (protocol v3, feature `flowControl`)**

1. The client sends `ack(rx: Int64)` with the count of bytes, or lines, it has received. It
   sends one at least every 250 ms while data flows and always piggybacks one on `ping`.
2. Each client on the host gets an **in-flight budget**: the bytes written minus the bytes
   acked, at most `max(64 KiB, 2 × BDP)`, where BDP comes from the measured RTT × delivery rate.
   The one writer (see #2) stops taking from the queues when the budget is spent. Queues then
   really are "behind", and squashing and adaptive coalescing (§8a.7) start to work.
3. Any received line resets the client's missed-ping count, not only a pong (`Heartbeat.swift:
   51-56`). A link that delivers is alive, however slowly.
4. Guard the ack on the host: ignore an ack that goes backwards or above the bytes written; such
   a value comes from the remote client and is untrusted.

**Tests with fakes**

- `ImpairedLink` (new test support, see §T): bandwidth 100 KB/s, 75 ms each way, and a **2 MiB
  intermediate buffer** to model sshd. Without acks the test shows the approval taking more than
  10 s and a dead-link reconnect. With acks: `decisionCreated` reaches the client within 1 s,
  p95, while a 5 MB timeline reset is streaming. No reconnect happens for 120 s of virtual time.
- A host unit test: `ClientWriter` with an injected byte counter never has more than the budget
  unacked, and a backwards or oversized ack is ignored.
- `HeartbeatTests`: a stream of `timeline` lines without pongs for 60 s of virtual time does not
  close the channel.

## 2. One unprioritised stream, and the host read loop waits for each reply (Critical)

**Evidence**

- Three independent writers share one `LineConnection`. The `ClientOutbox` writer
  (`ControlServer.swift:51-55`), the subscription task (`:111-114`) and a reply task for each
  request (`:97-100`) interleave in whatever order `writeQueue` accepts them
  (`MCSocket/UnixSocketClient.swift:227-236`). Nothing makes approvals "jump the queue" (§8a.7,
  last bullet).
- Bulk replies are single lines on the same stream: `artifactChunk` up to 512 KiB of data,
  about 700 KB of base64 JSON (`MCProtocol/Artifacts.swift:9`). There are also `fileChunk` at
  384 KiB (`MCProtocol/Review.swift:215`), `fileDiff` up to 512 KiB (`Review.swift:209`) and
  attachment chunks at 512 KiB from the client (`MCProtocol/Attachments.swift:10`). At about
  100 KB/s, **one artifact chunk holds every live event for about 7 s.**
- The host's read loop waits for every reply except `prepareArtifactDownload`
  (`ControlServer.swift:96-104`, `Artifacts/HostEngine+Artifacts.swift:88-92`). That includes
  `ping` (`HostEngine+Messages.swift:17-18`). So a `decide`, an `interrupt` or a `ping` that comes
  after a slow `gitStatus`, `listChanges`, `scanLeftovers` or `readArtifactChunk` (its reply write
  waits for the bulk line to leave) is not even read until that reply is out. The wake probe gives
  up after 3 s (`Heartbeat.swift:6`, `:94-107`), so a probe sent during a download over a
  degraded link closes a healthy link.
- Artifact downloads are stop-and-wait, one chunk per round trip (`Artifacts/ArtifactDownloader.
  swift:252-253`). Uploads are too (`Attachments/AttachmentUploader.swift:79-81`).

**Proposal**

1. **One writer per connection on the host** (`ClientWriter`) with priority lanes:
   - P0: `pong`, `error` replies to control messages, `decisionCreated`, `decisionResolved`,
     `inputState`, `interrupt` acknowledgements, and session status changes.
   - P1: timeline appends and items, keyed so they can be squashed (see #8).
   - P2: other replies (git, review, lists).
   - P3: bulk (`artifactChunk`, `fileChunk`, `fileDiff`, attachment progress).
   P0 is always taken first. P3 gets at most one line in flight and only when P0 and P1 are empty
   or a fairness timer expires.
2. **Smaller bulk lines**: 64 KiB of data per chunk (about 88 KB on the wire). A download then
   keeps 4–8 chunks in flight, a window limited by #1's budget. The total rate stays the same, and
   the longest stall a P0 line can see falls from about 7 s to about 0.9 s at 100 KB/s, and to
   about 0.15 s once #5 puts bulk on its own master.
3. **The read loop never waits for a reply**: every request is handled in its own task, and
   ordering is kept for each session where it matters (`sendText` / `interrupt` / `decide` to one
   session go through a per-session serial queue). `ping` is answered right in the read loop
   through the P0 lane. A concurrency cap, for example 8 in-flight requests per client, replaces
   the implicit cap of 1 and keeps rate limits meaningful.
4. Better still, move bulk off the control channel entirely (#5): a separate ssh channel, also
   through `mc-relay` in a new `fetch` mode classified like `forward`. Only after review, since
   that adds a relay mode.

**Tests with fakes**

- Host: `ControlServer.serve` over a socketpair. A fake `engine.handle` for `gitStatus` sleeps
  for 5 s of virtual time. A `ping` sent after it gets its `pong` before the `gitInfo`.
- Writer: queue 20 `artifactChunk`s, then one `decisionCreated`. The decision is the next line
  written, or the one after the chunk already in flight.
- Through `ImpairedLink` at 100 KB/s, an approval card arrives within 1 s, p95, while a 20 MB
  download runs.

## 3. A client write blocks the `HostConnection` actor (High)

**Evidence**

- `HostConnection.send` awaits `channel.write` on the actor (`HostConnection.swift:113-116`).
  `SSHChannel.write` calls `DescriptorChannel.write` (`SSHChannel.swift:121-123`), and that does a
  **blocking** `Darwin.write` loop on ssh's stdin pipe (`DescriptorChannel.swift:65-72`,
  `LineIO.swift:84-93`).
- macOS pipes hold about 64 KiB. An attachment chunk line is about 700 KB, so on a slow link the
  write blocks for seconds. On a dead TCP connection it blocks until ssh's `ServerAlive` gives up
  (about 30–45 s). The whole time the actor is stuck: `connectOnce` cannot deliver incoming lines
  (`:196-224`), the heartbeat cannot run (`Heartbeat.swift:83-91`), and `checkNow()` after a wake
  cannot get in (`HostConnection.swift:123-132`). It also holds one of the cooperative pool's few
  threads.

**Proposal**

- Give each channel a dedicated writer thread or `DispatchQueue` with a bounded queue. `write`
  enqueues and returns at once, failing with `.backpressure` past, say, 1 MiB queued. The actor
  never blocks. Bulk senders (the uploader) wait on a credit signal instead of the pipe.
- Use `O_NONBLOCK` with a `DispatchSourceWrite` on the write fd, so `close()` can always
  interrupt a writer.

**Tests with fakes**

- A `StallingChannel` whose `write` never completes, the way a full pipe behaves. While it is
  stalled, incoming lines are still delivered on `messages`, and `checkNow()` + `probe` closes the
  channel after `probeTimeout` of virtual time.
- A real-pipe test that writes 2 MiB into a pipe nobody reads, with a 100 ms deadline. `send`
  returns or throws `.backpressure` within the deadline.

## 4. Liveness is slow and fragile; the backoff is long once the link is back (High)

**Evidence**

- Heartbeat: 15 s interval, 2 misses (`Heartbeat.swift:6`). The first ping goes out 15 s after
  the snapshot. A drop is detected **30–45 s** later. ssh's own keep-alive is the same:
  `ServerAliveInterval=15`, `ServerAliveCountMax=2` (`SSHOptions.swift:13-14`). §7a row 3 wants a
  chip after 1 s and the link current within 1–3 s of its return.
- There is no deadline between `hello` and the first line: `connectOnce` waits on `lines` for as
  long as ssh lives (`HostConnection.swift:194-224`), and the heartbeat only starts after a
  snapshot (`:221-223`). An attempt stuck in key exchange, or a mux client on a hung master
  (`SSHMaster.swift:6-9`), stays "reconnecting" until ssh's own timeouts or a trigger.
  `ConnectTimeout=10` (`SSHOptions.swift:15`) bounds only the TCP connect and the banner.
- Backoff: 1, 2, 4, 8, 15, 30 s (`Backoff.swift:3`), skipped only after a dead link or a
  trigger (`HostConnection.swift:152-160`). When the Studio or Tailscale comes back without a
  local path change, the client waits **up to 30 s**, against a 3 s budget.
- `resetTransport` (`ssh -O exit`) waits up to 3 s before the next attempt
  (`SSHMaster.swift:12,33-37`), one after the other.
- Only a pong proves the link alive (`Heartbeat.swift:51-56`). See #1.

**Proposal**

1. App heartbeat at 3 s while the window is active and 10 s in the background. Any inbound line
   counts as liveness. The link is suspect after 2 × max(3 s, 4 × SRTT) of silence and dead after
   3 ×. Show the chip at "suspect", not at "dead". The extra cost is about 25 bytes every 3 s,
   compressed.
2. A deadline on `hello`: if no line arrives within `ConnectTimeout + 4 × SRTT` (about 12 s),
   close the channel, mark the link dead and reset the transport.
3. Backoff while `NWPath` is satisfied: 0.25, 0.5, 1, 2, 3 s with ±20% jitter, capped at 3 s.
   The long schedule applies only while the path is unsatisfied, and then an attempt can only be
   started by a path change. An attempt is a cheap `ssh` start; with #5's separate masters the
   handshake costs about 6–8 RTT.
4. Run `ssh -O exit` in the background with a 0.5 s budget while the new attempt starts with
   `-o ControlMaster=no` on a fresh `ControlPath`. That attempt then becomes the next master.
5. `ServerAliveInterval=5`, `ServerAliveCountMax=3` on the control master, so ssh itself drops a
   dead TCP within about 15 s. Keep the app heartbeat as the main signal.

**Tests with fakes**

- `HeartbeatTests` with the virtual `tick` and `now`. A blackhole channel (writes accepted,
  nothing read): the link is suspect within 6 s, dead within 9 s, and reconnect starts at once.
- A `HostConnection` test: `makeChannel` returns a channel that never yields a line. After the
  hello deadline it closes and `resetTransport` runs once.
- Backoff: with path satisfied, attempts at 0.25 s, 0.5 s, 1 s, … never more than 3 s apart. When
  the fake channel starts succeeding at t = 40 s, the state becomes `.connected` by t ≤ 43 s.

## 5. No compression; the shared master ties every channel together (High)

**Evidence**

- `SSHOptions.common` sets no `Compression` and no `IPQoS` (`SSHOptions.swift:46-61`).
  The JSON lines are repetitive: sorted keys, ISO dates, `"event":{"seq":…,"_1":{…}}` wrappers
  (`LineCodec.swift:15-23`, `Messages.swift:370-401`). Base64 bulk inflates by 33%.
- Every app-key connection shares one master per host (`SSHOptions.swift:34-39,53-58`). With
  `ControlMaster`, **compression, IPQoS, keep-alives and the TCP connection belong to the
  master**, that is, to whichever ssh started it: the control channel, a live terminal or a
  port forward. §8a.7's "compression on the control channel, artifact and port-forward channels
  left as they are" is therefore impossible with one master.
- One TCP connection carries control, the tmux terminal, port forwards (`Ports/
  RelayPortForwarder.swift`) and artifact bulk. One lost segment stalls all of them (TCP
  head-of-line blocking), and a dev-server download fills sshd's send queue ahead of an approval.

**Proposal**

- **Two masters for the app key**, by `ControlPath` prefix (the directory and its checks stay as
  they are, `SSHControlDirectory.swift:19-41`):
  - `k-c-%C`, the control channel and the live terminal: `Compression=yes`,
    `IPQoS=lowdelay` (or `af21 af21`), `ServerAliveInterval=5`. The terminal is interactive
    too, and compressing keystroke-sized packets costs nothing.
  - `k-b-%C`, port forwards and (after #2.4) bulk: `Compression=no`, `IPQoS=throughput`.
  Both use the same key, the same pinned host key and the same forced command. The
  `authorized_keys` line is unchanged, because compression is negotiated by the transport and
  `restrict` does not touch it.
- The expected win on the control stream is 4–8× fewer bytes for snapshots, timeline resets
  and reviews. On a 100 KB/s link a 300 KB snapshot falls from about 3 s to about 0.5 s.
  zlib's CPU cost is negligible at these rates.

**Tests with fakes**

- `SSHOptionsTests`: the control channel's argv contains `-o Compression=yes` and the
  `k-c-` ControlPath. The forward's argv contains the `k-b-` path and no compression. No argv
  ever contains `ForwardAgent`, `-A`, `-R` or `PermitLocalCommand`, and the identity's options
  come first (`SSHOptions.swift:63-69`).
- A bench test (not in CI) compresses a recorded 1 000-item timeline reset and a snapshot with
  zlib level 6 and asserts a ratio of at least 3×, so a format change that kills compressibility
  shows up.
- Acceptance (`scripts/terminal-parity.sh`): run with `dnctl` / `pfctl` dummynet
  (`delay 75ms plr 0.01 bw 1Mbit/s` on the Tailscale interface). A cold open of a 2 000-item
  session shows its tail within 1 s (with #7).

## 6. Sends are lost in the gaps (High)

**Evidence**

- `sendText` carries no id (`Messages.swift:105`). "Success" means only that the line was
  written to ssh's pipe (`HostConnection.swift:111-116`). Text written into a link that died
  unnoticed (#4: up to 45 s) is gone. It stays as a "stale" queued bubble
  (`AppModel+Queued.swift:20-37`) with no resend, and a resend would risk a duplicate, because the
  host cannot tell a repeat. Verdicts are better off: they are re-sent once against the next
  snapshot (`AppModel.swift:544-556`).
- The model's connection state comes from the `states` stream (`AppCoordinator.swift:162-176`),
  but `HostConnection.liveChannel` is cleared at once (`HostConnection.swift:236`). In between,
  `sendText` sees `isQueueing == false` (`AppModel+Intents.swift:210-219`), `pumpOutbox` gets
  `.notConnected` and shows "couldn't send" (`AppCoordinator.swift:199-207`), and
  `sendComposer` has already cleared the draft (`AppModel+Timeline.swift:191-200`). **The typed
  text is lost.**
- `interrupt` is never queued (`AppModel+Intents.swift:222-226`). During `reconnecting` it shows
  "Interrupt sent" and then "couldn't send", and nothing reaches the agent. Interrupt is the most
  time-critical action. `watchTimeline`, `listChanges` and the rest are dropped the same way, which
  is harmless because they are re-issued.

**Proposal (in line with §7a row 3, which this makes concrete)**

1. Every user-originated mutation (`sendText`, `interrupt`, `decide`, `answerQuestion`,
   `runCommand`, `setSessionMode`) carries a `clientId: UUID`. The host keeps the last N (for
   example 512) ids per session for 10 minutes and answers a repeat with the original
   result instead of acting again. The host answers each one with `inputState(clientId, …)` or
   `ack(clientId)`.
2. The client keeps a **durable send log**: unacked mutations, in memory and in the offline
   cache. It replays them in order after each snapshot and stops when they are acked. It never
   drops a mutation because of a "not connected" error. `HostConnection.send` returns `.queued`
   instead of throwing while a channel is opening or reopening. This removes the state-lag race,
   because the decision moves into `HostConnection`, which knows the truth.
3. Queue `interrupt` like `sendText`, and let a newer interrupt for the same session replace an
   older one. On flush, drop an interrupt older than 30 s and show "Interrupt not delivered".
4. The draft is cleared only once the mutation is in the send log, never on a failed send.

**Tests with fakes**

- `AppCoordinatorTests` with `ScriptedChannel`: close the channel, send text before the states
  stream updates the model, reopen it. Exactly one `sendText` with the same `clientId` arrives
  on the new channel, and no error toast is shown.
- Host: two `sendText` lines with the same `clientId` type the text once. The second gets the
  same `inputState`.
- Blackhole fake: text written during the undetected drop is replayed after the reconnect and
  is delivered once.

## 7. The cold open of a long conversation sends the oldest items first (High on a degraded link)

**Evidence**

- `watch(after: nil)` sends `timeline.store.all` in position order: the **first** chunk is the
  oldest 256 items (≤ 256 KiB), and the rest follow one per 100 ms tick
  (`TimelineService.swift:22-25,106-115,260-270,284-293`). The store holds up to 5 000 items
  (`:31`). The client jumps to the bottom on reset (`AppModel+Timeline.swift:146-148`), so the
  first frame shows the very start of the conversation, and the newest rows (what the user came
  for) arrive last.
- At about 100 KB/s, uncompressed, a 3 MB store takes about 30 s to reach its tail. §8a.1 allows
  ≤ 1 s for a degraded cold open.
- A `watchTimeline(after:)` whose anchor was evicted gets a full reset (`TimelineStore.swift:
  81-86`, `TimelineService.swift:109-111`). An offline-cached store is cut to 500 items
  (`Offline/CachedState.swift:62-63`), so its last id is usually still in the host's 5 000 and the
  reconnect is incremental. Good.

**Proposal**

- `watchTimeline(sessionId, after, window: Int?)`: on reset the host sends the **newest**
  `window` items first (default 200, the client's row window) with `reset: true` and a
  `hasEarlier: Bool`. Older items come only on request:
  `timelineBefore(sessionId, beforeId, limit)`, paged when the user scrolls up. An older client
  sends no `window` and keeps today's behaviour.

**Tests with fakes**

- `TimelineServiceTests`: a store of 5 000 items and a watch with `window: 200`. The first message
  holds items 4 801–5 000 with `reset: true, hasEarlier: true`, and no other message is queued.
  `timelineBefore` pages backwards without gaps or repeats.
- Client: after a windowed reset the follower is at the bottom, and loading earlier items keeps
  the scroll anchor (no jump).

## 8. Streaming framing: whole items, FIFO outbox, polling (Medium–High; Critical once text streams)

**Evidence**

- `ServerMessage.timeline(items:reset:)` always carries whole items. A replacement re-sends the
  item in full (`Messages.swift:257-260`; `TimelineService.swift:227-237`), including `ToolCall.
  detail` up to 4 KiB (`Timeline.swift:89-90`). Today the transcript appears only in whole
  records, so this is tolerable. With §4.5 deltas coalesced every 50 ms, whole items would mean a
  10 KB answer sent 20 times a second, about 200 KB/s for one session, which is twice what the
  degraded link carries.
- `ClientOutbox` is an `AsyncStream` FIFO (`ClientOutbox.swift:31-41`). Once an item is yielded
  it cannot be replaced, so §8a.7 "squashing" needs a different structure. Note that `Watcher.
  pending` (`TimelineService.swift:331-366`) already squashes by id, but **before** the outbox,
  once per tick, and the outbox then holds duplicates if it is behind.
- The host polls the transcript every 100 ms (`TimelineService.swift:29,197-201`). That adds about
  50 ms on average to every update. The rebuild removes it for live sessions (§4.5).

**Proposal**

- Implement §8a.7 `timelineAppend(sessionId, itemId, offset, text)` with the offset in UTF-8
  bytes. The client checks `offset == itsLength` and otherwise sends
  `watchTimeline(after: itemBefore(itemId))` for that item. The complete item goes out once at
  `item` or turn end and replaces the appended text, so any drift heals.
- Replace the FIFO with a **keyed pending set** in the per-client writer (#2): the P1 lane holds
  `[itemId: latest]` for items and `[itemId: concatenated appends]` for deltas. The writer takes
  from it only when #1's budget allows. That gives squashing and adaptive coalescing for free,
  because the interval is simply "when credit is available, at least 50 ms apart".
- Keep deltas **out of the event log**. `emit` writes every event to the store
  (`HostEngine+Events.swift:62-71`), and a disk write for each delta would be the wrong cost.
  Deltas belong to the timeline service, as today.

**Tests with fakes**

- `ImpairedLink` at 30 KB/s with an agent emitting 2 000 chars/s. The client's text is never
  more than 1 s behind the host's. The host's per-client pending stays below one entry per
  streaming item. Message count per second ≤ 1 / max(50 ms, drain time).
- A drift test: drop one `timelineAppend` in the fake. The client detects the offset mismatch,
  asks again, and ends identical to the host.

## 9. Every reconnect costs a full snapshot and serial round trips (Medium)

**Evidence**

- The `hello` cursor is ignored: "Every subscription starts from a snapshot, so `cursor` is not
  needed" (`HostEngine+Events.swift:7-11`). The snapshot holds every session, up to 200 pending
  decisions with details and 50 resolved (`:41-46`, `HostEngine.swift:15,30`), up to the 1 MiB
  line cap (`ControlServer.swift:131-141`).
- The order is serial. `hello` gets the snapshot, and the first line makes the state `.connected`
  (`HostConnection.swift:211-215`). Only then does the model send `watchTimeline`
  (`AppModel.swift:487-490` → `syncWatch`), `listAgents` and `listProjects`
  (`AppCoordinator.swift:172-175`), and re-subscribe the project page and the supervisor panel
  (`AppModel.swift:493-496`). That is 2 RTT after the snapshot before the open conversation is
  current, plus the snapshot's transfer time.
- The client correctness is fine: the snapshot resets `lastSeq`, replays at or below it are
  dropped (`HostConnection.swift:266-283`), and subscribe yields the snapshot and registers the
  subscriber with no suspension between them (`HostEngine+Events.swift:15-23`). So **no event is
  lost or doubled**. Pending verdicts are checked against the snapshot
  (`AppModel+Offline.swift:69-119`).

**Proposal**

1. A host epoch: a random id per store, in the snapshot. `hello(cursor, epoch)` with a matching
   epoch and a cursor ≥ the oldest kept event (`eventsKept` 10 000, `HostEngine.swift:13`) gets
   `resume(fromSeq)`, then the events after it, then live events. Otherwise it gets a snapshot as
   today. `usage`, `agentInventory` and the budget are always re-sent, since they are small.
2. **Pipeline the resubscriptions into `hello`**:
   `hello(cursor, epoch, watch: [(sessionId, after, window)], open: [projectPath])`. The host
   answers the snapshot (or resume) followed directly by the timeline and project state.
   Reconnect becomes 1 RTT after ssh is up.
3. Do the presence and rate checks exactly as for the separate messages. `hello` must not become
   a way around `presenceRefusal` (`HostEngine+Messages.swift:11-13`).

**Tests with fakes**

- Host: subscribe, emit 10 events, then subscribe with `cursor = seq of event 4` and the same
  epoch. The client gets events 5–10 and no snapshot. With another epoch or an evicted cursor it
  gets a snapshot.
- Client: with `ImpairedLink` (RTT 150 ms), the time from the first line to the watched timeline
  being current is ≤ 1 RTT plus the transfer time.
- A property test: random drop points during a burst of `decisionCreated` / `decisionResolved`.
  After the resume, the client's pending set equals the host's, and no decision appears twice in
  `decided`.

## 10. Zombie host connections after a silent drop (Medium)

**Evidence**

- The control server's sockets have no idle timeout (`ControlServer.swift:28`, `idleTimeout:
  nil`) and no `SO_SNDTIMEO` (`UnixSocketClient.swift:143-170`). After a laptop sleeps without
  closing, `mc-relay` blocks writing to sshd (`RelayBridge.swift:60-66`, a single-threaded
  poll/write loop, so it stops reading as well). The host's writer then blocks in `writeAll`.
  The subscription task never sees its stream end (`ControlServer.swift:111-117`), and `serve`
  never reaches cleanup (`:119-125`).
- sshd's `ClientAliveInterval` is off by default and TCP keep-alive takes hours. With data
  outstanding, the zombie lasts until TCP gives up retransmitting (minutes). Meanwhile it holds
  one of 64 connection slots (`UnixSocketServer.swift:91-92`). It also stays in
  `remoteSubscribers` and inflates `remoteClientCount` (`HostEngine.swift:63-66`, used for
  presence and notification logic), and keeps its timeline watches tailing.

**Proposal**

- Host: for a relay connection (`isRemote`), if no line arrives for 3 × the client's heartbeat
  interval plus slack (for example 45 s once #4 ships), close it. Set `SO_SNDTIMEO` (for
  example 30 s) on accepted control sockets, so a write that can never complete fails and runs
  cleanup. A local window connection keeps no timeout.
- When a new relay connection from the same key fingerprint completes `hello`, the host may
  close older connections with that fingerprint that have been silent longer than one heartbeat
  interval.
- sshd: recommend `ClientAliveInterval 15`, `ClientAliveCountMax 3` in the setup instructions,
  in a `Match` block for the app key's user. This is optional; the host-side timeout above is
  the real fix and needs no sshd change.

**Tests with fakes**

- `ControlServer.serve` over a socketpair whose client side stops reading and writing. Within
  the idle timeout of virtual time, `clientGone` and `clientDisconnected` run and the
  subscriber count drops.
- Two relay connections from one fingerprint. The second's `hello` closes the silent first.

## 11. Nagle and IPQoS on a non-pty exec channel (Medium, to verify)

**Evidence and reasoning**

- The control channel runs `ssh -T … nc -U …` (`SSHOptions.swift:66-68`, `SSHCommand.swift:
  15-24`). OpenSSH marks a session "interactive" (`TCP_NODELAY` and the interactive QoS) only
  for a pty or X11 session. sshd does the same for an exec without a pty. So host→client events
  probably travel with Nagle on. With a live terminal on the same master (it uses `-t` and the
  key has `pty`), the client side may switch to `TCP_NODELAY` for the whole master, so client
  behaviour depends on whether a terminal was opened.
- Nagle holds a small write until the previous segment is acked: up to +1 RTT for a lone
  approval right after another small write. Default `IPQoS` marks non-interactive traffic with a
  low-priority DSCP (CS1 on many OpenSSH versions), which Wi-Fi WMM maps to *background*. Inside
  Tailscale the outer UDP packets probably do not carry the inner DSCP, so this matters mainly
  without Tailscale.

**Proposal**

- Measure first. Capture `tcpdump` on the Studio's `utun` interface for one approval and check
  the inter-packet gaps, then run `ssh -G` with the app's argv to see the effective `ipqos`.
- If Nagle is confirmed, request the session as interactive without a real pty. The options are
  limited, because `-tt` would put a tty discipline on the JSON stream (CR/LF, ^C). The practical
  mitigation is #2/#8 at the application layer: one writer that flushes whole batches, so Nagle
  rarely sees a lone small segment behind an unacked one. Set `IPQoS=lowdelay throughput`
  explicitly on the control master (#5).

**Tests**

- Not unit-testable. Add a manual and acceptance step to `scripts/terminal-parity.sh`: the
  approval latency p95 over dummynet, with and without a terminal open, must not differ by more
  than 1 RTT.

## 12. Network change, and Tailscale path quality (Low–Medium)

**Evidence**

- `PathChangeDetector` fires only when a path becomes satisfied or the *list of interface names*
  changes (`ReconnectTriggers.swift:111-118`). Moving between two Wi-Fi networks on `en0` without
  an unsatisfied gap fires nothing, and Tailscale's `utun` stays the same. That is often fine,
  because WireGuard roams and the inner TCP survives, but then only the heartbeat (#4) notices a
  drop.
- `becameActive` only probes after 60 s in the background (`ReconnectTriggers.swift:145`).
- When Tailscale falls back to a DERP relay, the link becomes TCP over TCP over HTTPS, with
  higher RTT and loss amplification. The client cannot see this today; it only sees a bigger RTT.

**Proposal**

- Also trigger on changes to `NWPath.gateways` and the local addresses of the primary interface.
  A trigger only *probes* (cheap, a ping), so false positives cost one ping.
- Show "relayed" in the link chip when the host or client reports DERP. That needs
  `tailscale status --json` on the client (read-only, no credentials). It tells the user why the
  link is slow.

**Tests with fakes**

- `ReconnectTriggersTests`: paths with the same interfaces and a new gateway trigger
  `.networkChanged`, and an identical path does not.

## 13. Reconnect UI (Low)

**Evidence**

- The status line shows "reconnecting · attempt N" on the first state change
  (`Views/ConnectionView.swift:41-43`). The spec wants a quiet chip after 1 s, not an attempt
  counter. Until a dead link is detected (#4) the UI says "connected" while nothing flows. After a
  drop the cached state is labelled "Offline — showing cached state from HH:MM"
  (`ConnectionView.swift:27-33`, `AppModel+Offline.swift:121-127`), but the open conversation
  itself carries no stale mark.
- Drafts are local and survive the reconnect (`AppModel+Timeline.swift:37-49`). Queued verdicts
  and messages show as chips and are flushed in order after the snapshot (`AppModel+Offline.swift:
  29-53,105-119`). Both are good and should be kept.

**Proposal**

- Three link states in the UI: `live`, `suspect` (from #4, chip "Reconnecting…" after 1 s,
  composer fully usable) and `offline` (cached-state banner). Drop the attempt counter from the
  primary line and keep it in a tooltip.
- A thin "as of HH:MM:SS" divider at the bottom of a conversation whose watch is not live. It is
  removed when the watch's first answer arrives.

**Tests**

- `ConnectionDescription` and `AppModel` unit tests with a virtual clock: no chip for a 900 ms
  blip, a chip at 1 s, and the divider shown and then removed around a re-watch.

## 14. Client per-message costs (Low)

**Evidence**

- `messages` is an unbounded `AsyncStream` (`HostConnection.swift:81`), and so is the reader's
  line stream (`DescriptorChannel.swift:46`). Every message runs `model.apply` on the main
  actor (`AppCoordinator.swift:178-184`). Many messages also run `rebuild`, `syncWatch` and
  `flushQueueIfLive` (`AppModel.swift:480-485`) and `cache.record`. `TimelineRecorder.merge` does a
  linear `firstIndex` per item over up to 500 items, copying arrays (`Offline/CachedState.swift:
  73-90`).
- `LineCodec` builds a new `JSONEncoder` / `JSONDecoder` per line and sorts keys
  (`LineCodec.swift:15-39`). That is fine at today's rates and measurable at 20 updates/s ×
  several sessions.

**Proposal**

- Coalesce on the client: drain all available messages, apply them in one main-actor hop per
  frame, and rebuild once (§8a.2 "the client applies at most one update per frame").
- Index `TimelineRecorder` by id, and record only on a timer (every 2 s) rather than per message.
- Reuse the codec instances (each one per thread or actor) and drop `.sortedKeys` on the hot path
  (keep it in tests).

**Tests**

- A micro-benchmark in `MCUITests`: 1 000 timeline messages applied, with main-actor time
  ≤ 4 ms median per frame batch (the §8a.2 budget).

---

## D. Degraded link estimate: 150 ms RTT, 1% loss

Assumptions: one TCP flow through Tailscale, MSS about 1 200 B, and a loss-limited rate from
Mathis et al. of ≈ (MSS / RTT) × 1.22 / √p ≈ 8 KB/s × 12.2 ≈ **100 KB/s**. CUBIC or RACK may get
2× that, and DERP fallback less. A lost segment that no later segment follows (a lone small
message) is recovered by tail-loss probe or RTO, about +200–600 ms. That hits about 1–2% of small
messages, which is p99 territory rather than p95.

| Interaction | Round trips today | Estimate today (p95) | After #1–#9 |
|---|---|---|---|
| Keystroke in the composer | 0 (local; nothing is sent per key) | local | local |
| `/` completion, palette | 0 (local) | local | local |
| `@` file search (new in §8) | 1 + 60 ms debounce | ~250–400 ms | same; never blocks typing |
| Send message → host confirms | 0.5 RTT up + host + 100 ms transcript poll + 0.5 RTT down | ~300–450 ms; **lost** in the gaps of #6 | ~200 ms; never lost |
| Approval card appears | 0.5 RTT + possible Nagle wait (#11) + **any backlog** (#1/#2) | 75–250 ms idle; **seconds to tens of seconds** behind a reset or download | ≤ 300 ms |
| Approve / interrupt reaches the host | 0.5 RTT, but behind slow requests (#2) | 75 ms idle; seconds behind a slow request; interrupt **dropped** while reconnecting (#6) | ≤ 150 ms; queued |
| Cold open of a long session | 1 RTT + oldest chunk first | first rows ~2.6 s (256 KiB), **tail after ~30 s** for 3 MB (#7) | tail ≤ 1 s (200 items, compressed) |
| Warm switch | cached rows at once; re-watch 1 RTT | rows at once; current after ~150 ms + transfer | same |
| Review file / diff page | 1 RTT + 384–512 KiB | ~4–5 s per page | ~0.6–1 s (compressed, smaller pages) |
| Artifact download | stop-and-wait, 512 KiB per RTT | link rate, blocks everything else | link rate on its own master |
| Drop → chip | heartbeat 30–45 s | 30–45 s | ≤ 1 s (suspect) / ≤ 9 s (dead) |
| Link back → current | backoff wait (≤ 30 s) + ssh 6–8 RTT (~1.2 s) + snapshot transfer + 2 RTT | **2–35 s** | ≤ 3 s |
| Background chatter | ping every 15 s, `health` every 10 s while watched, ports on change | small | ping every 3 s active; still < 0.1% of the link |

What will feel slow today: an approval or interrupt stuck behind bulk or a slow request (#1/#2),
the cold open (#7), the reconnect after a drop (#4/#9), and the lost-message cases (#6). Typing
itself is fine: nothing per keystroke crosses the link.

## T. Test harness to add (fakes, no network)

1. **`ImpairedLink`** (in `Tests/MCClientTests/Support/`): a pair of in-memory byte pipes driven
   by a virtual clock (the same `Sleep` / `Now` injection `HostConnection` already takes,
   `HostConnection.swift:22-24,72-91`). Knobs:
   - one-way delay, and bandwidth as a token bucket;
   - an **intermediate buffer size**, the model for sshd's channel window (#1);
   - loss modelled as TCP sees it: a per-segment probability of an extra RTO stall. TCP is
     reliable, so loss shows up as head-of-line delay, never as missing bytes;
   - `blackhole()`: writes accepted, nothing delivered, the shape of a dead TCP behind a live ssh
     process;
   - `stallWrites()`: the shape of a full pipe (#3);
   - `halfOpen()`: one direction dies.
   It implements `ByteChannel` on the client side and hands a `LineConnection`-compatible end
   to `ControlServer.serve` (a socketpair plus a pump thread, the way `RelayBridge.pump` does it),
   so host and client run end to end in one test process.
2. Scenario tests on top of it, one per budget row in §8a.1 "MacBook, degraded": approval under
   load, cold open, reconnect after a blackhole, interrupt during a reconnect, no reconnect loop
   under backlog, and exactly-once delivery across a drop.
3. Existing fakes to extend: `FakeChannel`, `PingChannel` (`Tests/MCClientTests/Support/`),
   `ScriptedChannel` (`Tests/MCUITests/AppCoordinatorTests.swift:10`) and `PongChannel`
   (`Tests/MCUITests/OfflineCoordinatorTests.swift:11`).
4. Acceptance on real hardware: `scripts/terminal-parity.sh` with dummynet
   (`dnctl pipe 1 config delay 75ms plr 0.01 bw 1Mbit/s`; `pfctl` anchor on the Tailscale
   interface) for #5, #11 and the end-to-end p95 table.

## S. Security constraints kept by every proposal

- **The key and the forced command are unchanged.** Compression, IPQoS, keep-alives and
  ControlPath are client-side ssh options or transport negotiation. `restrict`, `from=` and
  `command="mc-relay …"` (`AuthorizedKeyLine.swift:24-27,123`) still bound what the key can do.
  `mc-relay` still interprets nothing it carries (`RelayBridge.swift:4-6`).
- **The masters stay separate per key**, as today (`SSHOptions.swift:34-39`). The two new
  app-key masters (`k-c-`, `k-b-`) both use the app key and the pinned host key. A user-key
  connection never rides them. The control directory keeps its 0700 and ownership checks
  (`SSHControlDirectory.swift:71-88`). Both prefixes must fit the 103-byte socket limit
  (`:21-25`): `k-c-` adds 2 bytes over `k-`, so `expandedNameLength` must be updated and tested.
- **New wire fields are untrusted input.** `ack` values are bounded by bytes written, a
  `clientId` dedupe table is bounded per session and in time, and `hello`'s pipelined watches
  pass the same `presenceRefusal` and rate limits as the separate messages.
- **No new relay mode without review.** Moving bulk to its own channel (#2.4) means a `fetch`
  classification in `RelayRequest.classify` (`RelayRequest.swift:70-83`), validated as strictly
  as `forward`. Until then, bulk stays on the control channel, with priorities.
- **Rejected:** mosh (an extra server binary outside the forced command), a plain TCP listener
  on the Tailscale address (bypasses the restricted key), Tailscale SSH (bypasses
  `authorized_keys` restrictions), `-tt` on the control channel (adds a tty discipline to the
  JSON stream), and `ControlMaster` sharing with user keys.
