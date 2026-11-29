# Artifacts, attachments and ports

Three features move bytes between the Studio and the laptop. All three travel over the control connection or through `mc-relay`. None opens a TCP listener on the Studio.

| Feature | Direction | Host code | Client code |
|---|---|---|---|
| Artifacts | Studio to laptop | `Sources/MCHost/Artifacts/` | `Sources/MCClient/Artifacts/`, `Sources/MCUI/Views/Artifacts/` |
| Attachments | Laptop to Studio | `Sources/MCHost/Attachments/` | `Sources/MCClient/Attachments/`, `Sources/MCUI/Model/Attachments/` |
| Ports | A Studio port, opened on the laptop | `Sources/MCHost/Ports/` | `Sources/MCClient/Ports/`, `Sources/MCUI/Views/Ports/` |

## Artifacts

An artifact is a file a session made or changed. Protocol types are in `Sources/MCProtocol/Artifacts.swift`.

### What is listed

`ArtifactLister` finds candidates for a session. `ArtifactOrigin` says why each is listed:

| Origin | Source |
|---|---|
| `changedInGit` | Files git sees as untracked or modified |
| `buildOutput` | Files in `build`, `dist`, `out`, `release`, `artifacts` or `Products`, and top-level `app`, `dmg`, `pkg`, `zip`, `ipa`, `apk`, `xcarchive` |
| `pinned` | Paths the user pinned (`pinArtifact`) |
| `mentioned` | Paths the agent wrote in its messages (`MentionedPaths`) |

- The scan goes at most 3 levels deep and visits at most 5 000 entries.
- A listing holds at most 500 items (`ArtifactLimits.maxListed`).
- `ArtifactKind.classify` names the kind: `html`, `pdf`, `image`, `markdown`, `text`, `archive`, `appBundle`, `diskImage`, `package`, `other`.
- Pins are kept in memory, at most 100. They are lost when the host restarts.

### Roots

`ArtifactRoot` is the folder a `relativePath` is relative to (`ArtifactRoots.swift`).

- `project`: the session's project.
- `scratchpad`: the session's own Claude Code scratchpad (`ClaudeScratchpad`). It is the only place outside the project that artifacts are served from, and only for that exact session.

A mentioned path outside both is dropped.

### The scope check

Every candidate, and every read, goes through `ArtifactScope` (`Sources/MCCore/ArtifactScope.swift`).

- The path must lie inside the root by path and by file identity, with symlinks resolved.
- A secret name anywhere in the path is refused (`SensitiveNames`).
- Only regular files and bundle directories are served.
- The size is at most 2 GiB (`ArtifactLimits.maxDownloadBytes`).
- The file that is read is identified again by device and inode. What was checked is what gets read.
- A read that fails (`pread` answers an error) is refused like a changed file. It is never served as an empty chunk.

An artifact is named by its id, and the id must be in the session's listing.

### Reading and downloading

| Request | Answer |
|---|---|
| `listArtifacts(sessionId:)` | `artifacts(sessionId:items:)` |
| `pinArtifact`, `unpinArtifact` | `artifacts` again |
| `readArtifactChunk(sessionId:artifactId:offset:length:)` | `artifactChunk(id:offset:data:eof:)` |
| `prepareArtifactDownload(sessionId:artifactId:)` | `artifactPrepared(PreparedDownload)` |
| `readDownloadChunk(downloadId:offset:length:)` | `artifactChunk`, with the download id as `id` |
| `releaseArtifactDownload(downloadId:)` | Deletes the packed file |

A refusal is `artifactError(id:code:message:)`. `ArtifactErrorCode` is `notFound`, `refused`, `tooLarge`, `rateLimited`, `busy`, `unknownDownload` or `failed`.

- A chunk is at most 512 KiB (`ArtifactLimits.maxChunkBytes`).
- Chunk reads are rate-limited per client by a `TokenBucket`: 32 at once, 32 per second.
- A bundle or directory is packed first. `ArtifactPacker` runs `/usr/bin/ditto` to make a zip that keeps code signatures. `PreparedDownload` carries the zip's size and SHA-256.
- Packed files live in a private (0700) temporary directory. They belong to the client that asked. A client holds at most 3. Each is deleted on release, on disconnect, or after an hour.
- `prepareArtifactDownload` is the one request answered in a background task, because packing can take minutes.

### Client side

`ArtifactDownloader` (`Sources/MCClient/Artifacts/ArtifactDownloader.swift`) pulls chunks one at a time.

- It resumes from the last offset after a timeout or a dropped connection.
- It writes to `<root>/<project>/<relative path>` and never overwrites. A taken name gets " 2", " 3" and so on.
- A partial file has the suffix `.mcdownload`.
- A packed bundle is checked against its SHA-256, listed with `zipinfo`, then unpacked with `ditto` (`DittoExtractor`).
- Cancelling the task removes the partial files.

## Attachments

An attachment is a screenshot, image or file the user sends with a message. Protocol types are in `Sources/MCProtocol/Attachments.swift`.

### The upload

`AttachmentUploader` (`Sources/MCClient/Attachments/AttachmentUploader.swift`) sends one attachment and waits for the host's answer to each step.

1. `beginAttachment(uploadId:sessionId:name:sizeBytes:sha256:)`. Answer: `attachmentProgress` with 0 bytes.
2. `attachmentChunk(uploadId:index:data:)` for each chunk, in order. Answer: `attachmentProgress`.
3. `endAttachment(uploadId:)`. Answer: `attachmentStored(AttachmentStored)` with the file's absolute path on the host.

`cancelAttachment` drops an unfinished upload. A refusal is `attachmentError(uploadId:code:message:)`, and the upload is discarded.

The message then typed into the session is the user's text followed by each attachment's host path on its own line (`AttachmentPrompt`). Both agents read files by path.

### Host checks

`AttachmentService` (`Sources/MCHost/Attachments/AttachmentService.swift`):

- An upload belongs to the connection that began it. Another connection cannot add to it, finish it or cancel it.
- Chunks must come in order. Each is at most 512 KiB (`AttachmentLimits.chunkBytes`). They never pass the declared size.
- The whole file must hash to the declared SHA-256.
- A file whose name looks like a secret is refused (`SensitiveNames`).
- The stored name is generated by the host. The client's name contributes only letters, digits, `-` and `_`.
- Files are written with mode 0600 into `attachments/<session id>/` (0700) in the host folder.

Images are decoded and written again (`AttachmentImage`):

- Only formats with a recognisable signature are accepted.
- Orientation is applied. The longer side is at most 4 096 pixels.
- The result is PNG, or JPEG for photos. No metadata survives.
- A file named as an image that does not decode is refused (`notDecodable`).
- The header is checked first (`checkHeader`: frames, sides, pixels). Pixels are read in one step only, `Formats.decode`. `AttachmentHardeningTests` counts its calls: a refused header decodes nothing.
- Conversion runs on its own queue (`StoreJob`), never on the service's actor.

### Limits

| Limit | Value |
|---|---|
| Attachments per message | 10 (`AttachmentLimits.maxPerMessage`) |
| Uploads in progress, all connections | 16 |
| Uploads in progress, one connection | 4 |
| Files in one session's folder | 200 |
| Bytes in one session's folder | 1 GiB |
| Life of an unfinished upload | 10 minutes |
| Retention of a session's folder | 7 days |

A session's folder is deleted when the session is removed. `HostEngine.sweepAttachmentsIfDue` sweeps old folders at start and from the maintenance loop, at most once an hour.

## Ports

A session often starts a dev server. Octopod finds the ports a session listens on and opens one on the laptop on request. Protocol types are in `Sources/MCProtocol/Ports.swift`.

### Finding ports

`PortScanner` (`Sources/MCHost/Ports/PortScanner.swift`) finds one session's listeners:

1. the session's root processes, from a closure: `HostEngine.rootPIDs(of:)` (`Sources/MCHost/Engine/HostEngine+Processes.swift`), the transport's process for a driven session or the pane processes of a session open in a terminal;
2. their process trees, from `/bin/ps` (`ProcessTree`);
3. those processes' TCP listeners, from `/usr/sbin/lsof` (`ListenerParser`).

Each command is an argument array with a 5 s deadline and bounded output. The app's own process tree is never scanned.

`PortFilter` reduces the result to `SessionPort`s:

- Only ports in `SessionPort.range`, 1024 to 65535.
- Only listeners on loopback or the wildcard address (`ListenAddress`).
- At most 32 ports per session.

### Watching

`PortWatcher` (`Sources/MCHost/Ports/PortWatcher.swift`) is served per connection by `ControlServer`. `ControlServer` has no watcher of its own: `HostRuntime` passes `engine.makePortWatcher(runner: portRunner)`, and only the composition root (`Sources/Octopod/OctopodApp.swift`) makes that runner a real `SystemProcessRunner` (with `PortScanner.timeout` and `outputLimit`). Without one, `watchPorts` is answered "ports not available".

- `watchPorts(sessionId:)` answers `ports(sessionId:ports:)` now and whenever they change.
- A watched session is rescanned every 5 s (`PortWatcher.defaultInterval`), only while a client watches it.
- A client may watch at most 32 sessions.
- A session that ends is reported with no ports.

### Opening a port on the laptop

`AutoPortForwarder` (`Sources/MCClient/Ports/PortForwarding.swift`) picks how each forward travels.

**With the app's own SSH key.** The key's `authorized_keys` line allows no ssh forwarding, so each connection goes through `mc-relay` (`RelayPortForwarder`).

1. The laptop listens on 127.0.0.1 only (`LoopbackListener`).
2. For each accepted connection it starts `ssh … -- <host> forward <port>`, with the connection's socket as stdin and stdout.
3. On the Studio, `mc-relay` sends `authorizeForward(port:)` on the control socket.
4. `PortWatcher.authorize` answers `forwardAuthorized(port:address:)`. The address is `nil` unless a live session listens on that port right now (the scan it uses is at most 2 s old), or a Codex sign-in under way listens on its own callback port, by a fresh scan of that sign-in's process (see [agents-and-lifecycle.md](agents-and-lifecycle.md#signing-an-agent-in)).
5. The relay connects to the Studio's loopback and carries the bytes (`RelayForward`). It holds its control connection open for the life of the forward. That connection is the host's lease.

Limits: 32 leases on the host (`PortWatcher.maxForwards`), 8 forwards on the laptop, 32 connections per forward.

**With the user's own ssh setup.** Each forward is its own process (`PortForwarder`, `PortForwardCommand`):

```
ssh -N -T … -L 127.0.0.1:<local>:127.0.0.1:<remote> -- <host>
```

At most 8 run at once. A forward waits up to 15 s to become ready.

**With the app's key required but not set up,** nothing is forwarded.

In every case the local end is a port that is free on both 127.0.0.1 and ::1 (`PortSelector`, `LoopbackPortProbe`). For a relay forward, the bind decides: `RelayPortForwarder.open` passes over a port that the probe found free but that cannot be bound. A process being started holds a copy of every open socket for a moment. A forward that must keep its port number (`exactLocalPort`) is refused with `noFreePort` instead. A forward ends when it is stopped, when its session or port goes away, when ssh exits, or on quit.

### Orphaned forwards

After a crash, `ssh -L` processes live on with launchd as their parent. At launch, `OrphanedForwards` (`Sources/MCClient/Ports/OrphanedForwards.swift`) finds them and asks them to exit. `OrphanedForwards.sweep(listing:terminate:)` runs nothing itself: the composition root (`LiveSystem` in `Sources/Octopod/OctopodApp.swift`) gives it the `ps` listing and the SIGTERM, and tests give it a listing and a recorder. A process counts as one of ours only when it belongs to this user, its parent is launchd, and its command line has the exact shape `PortForwardCommand` writes.

## Sign-in links

A session sometimes shows a sign-in page that waits on a localhost callback: MCP OAuth, `/login`, Codex. From the laptop, the browser must open there with `localhost:<port>` forwarded to the Studio.

- `SignInLinks` (`Sources/MCProtocol/SignIn.swift`) accepts only an `https` page with no user or password, whose `redirect_uri` is plain `http` on a loopback host with an unprivileged port.
- `HostEngine+SignIn.swift` looks for such links in what the session's agent wrote lately: streamed text, assistant replies and tool calls' one-line summaries (never a tool's output), kept per session in a `RecentOutput` (`Sources/MCHost/Drive/RecentOutput.swift`, at most 64 KiB, of which the newest 16 KiB are read). Lines are read newest first; a link counts only when the session listens on its callback port, and at most 4 are kept, so links on other ports never crowd out the one that matters. See [security.md](security.md#input-from-an-agent-a-repository-or-the-network) for what is left open. No pane is read. A session open in a terminal shows its sign-in pages there.
- `PortWatcher` reports them as `signInLinks(sessionId:links:)` to clients that watch the session's ports.
- `SignInModel` (`Sources/MCUI/Model/SignIn/SignInModel.swift`) forwards the port and opens the page.

This is separate from signing an agent in on the host. See [agents-and-lifecycle.md](agents-and-lifecycle.md).
