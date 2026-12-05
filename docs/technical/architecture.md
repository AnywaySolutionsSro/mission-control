# Overview and architecture

Octopod is a native macOS app. It runs AI coding agents on one Mac, the Studio, and lets the user answer their permission requests from the app, on the Studio itself or from a laptop.

- One Swift package, `Package.swift`, Swift 6 language mode, macOS 26.
- One app, `Octopod`, and two helper executables: `mc-relay` and `octopod-agentd` (the session broker, see [session-broker.md](session-broker.md); the host's side exists, and nothing in the app starts a broker yet).
- No server and no TCP listener. Everything goes through Unix sockets in one private folder, and through ssh.

[targets.md](targets.md) lists every target. The user's view is in the manual: [../manual/README.md](../manual/README.md).

## The pieces

```
 Laptop (role: client)                         Studio (role: both)
┌───────────────────────┐                  ┌──────────────────────────────────────────┐
│ Octopod.app           │                  │ Octopod.app                              │
│  MCUI window          │                  │  MCUI window ──────────┐                 │
│  HostConnection       │   ssh            │                        │ control.sock    │
│   └ SSHChannel ───────┼──────────────────┼─► sshd ─► mc-relay ────┤                 │
│                       │  (Tailscale or   │                        ▼                 │
│  TerminalPane ────────┼─  the LAN)       │  HostRuntime ── ControlServer            │
│  port forwards ───────┼─                 │       │              │                   │
└───────────────────────┘                  │       │          HostEngine (actor)      │
                                           │       │           ├ Store (SQLite)       │
                                           │       │           ├ RuleEngine           │
                                           │       │           ├ SupervisorService    │
                                           │       │           ├ GitService …         │
                                           │       │           └ TmuxController       │
                                           │       │  └ SessionRegistry               │
                                           │       │     └ ClaudeSession / CodexSession│
                                           │       │        └ SubprocessTransport      │
                                           │       │           └ claude -p / codex app-server
                                           └──────────────────────────────────────────┘
```

## Roles

`AppRole` (`Sources/MCUI/App/RoleStore.swift`) says what this Mac does. The app asks on first launch. `RoleStore` keeps the answer in `UserDefaults`.

| Role | Where | What runs |
|---|---|---|
| `both` | The Studio | The host engine and the full window |
| `client` | The laptop | The window only. It talks to the Studio's host over ssh |
| `host` | Headless | The host engine without a window. Started with `--host-only`, for tests and e2e |

`ClientConfig` holds what the laptop needs: the ssh destination (`HostAddress`) and the path of the Studio's control socket. The laptop cannot compute the Studio's home folder, so the path is stored.

## The host inside the app

There is no separate daemon. On the Studio the host runs inside the app's process.

- `HostRuntime` (`Sources/MCUI/App/HostRuntime.swift`) owns it. It builds the `HostEngine`, starts `ControlServer` on `control.sock`, and runs the maintenance loop. Each session's agent is a child process the engine drives through its structured protocol ([session-engine-structured.md](session-engine-structured.md)). The host opens no hook socket.
- `HostEngine` (`Sources/MCHost/Engine/HostEngine.swift`) is one actor. It holds sessions, decisions and the event stream. See [host-engine.md](host-engine.md).
- The Studio's own window is a client like any other. It connects to `control.sock` through `LocalSocketChannel`.

The host keeps everything in one folder, mode 0700. See [store.md](store.md).

Both sockets are Unix sockets with mode 0600. `UnixSocketServer` (`Sources/MCSocket/UnixSocketServer.swift`) closes a connection whose peer's uid differs from its own before the handler sees it.

## The window

`Sources/Octopod/OctopodApp.swift` is the `@main` entry point. It declares three scenes: the main window, a menu bar extra and Settings.

- `AppShell` (`Sources/MCUI/App/AppShell.swift`) holds the phase (`AppShell.Phase`): `choosingRole`, `running(AppRole)` or `failed`. In role `both` it starts the host. Role `host` is started by `HeadlessHost` instead.
- `AppCoordinator` (`Sources/MCUI/App/AppCoordinator.swift`) owns the connection. `Endpoint` is either the local socket or the Studio through ssh. The protocol is the same either way.
- `AppModel` (`Sources/MCUI/Model/AppModel.swift` and its extensions) holds what the window shows. It applies `ServerMessage`s and sends `ClientMessage`s.
- Views are in `Sources/MCUI/Views/`. They format what the model holds.

The menu bar extra's label is `MenuBarLabel` (`Sources/MCUI/App/AppScenes.swift`): the octopus mark as a template image, `BrandMark.menuBarImage`, made once by `BrandMark.templateImage()` (`Sources/MCUI/Theme/BrandMark+Template.swift`), followed by `AppModel.waitingCount` when it is above zero. A `MenuBarExtra` label renders images and text, not SwiftUI shapes, so the image is drawn from `BrandMark`'s own paths into a 16-point `NSImage` with `isTemplate` set. macOS then tints it for light and dark menu bars and for the highlighted item. The drawing handler is `@Sendable`, because AppKit may draw the image off the main thread.

All text from the host is sanitised when the model takes it in (`TextSanitizer`), with the display limits in `AppModel.Limits`.

## The laptop's link

`HostConnection` (`Sources/MCClient/HostConnection.swift`) is the client's link to one host. It works over a `ByteChannel`:

- `LocalSocketChannel` connects straight to the socket.
- `SSHChannel` runs `/usr/bin/ssh` and speaks through its stdin and stdout.

### The ssh command

`SSHCommand` (`Sources/MCClient/SSHCommand.swift`) builds the argv. It is an argument array, never a shell string:

```
ssh -T <options> -- <host> "nc -U '<socket>'"
```

`SSHOptions` (`Sources/MCClient/Network/SSHOptions.swift`) holds the options every connection uses: `BatchMode=yes`, a 10 s connect timeout, `ServerAliveInterval` 3 with a count of 3 for the control channel (15 and 2 for terminals and forwards), and connection multiplexing (`ControlMaster`) with 60 s of `ControlPersist`. A multiplexed channel opens on an authenticated TCP connection without a new handshake. Each key has two masters: one for the control channel, with `Compression=yes`, and a shared one for live terminals. An `ssh -L` port forward (`PortForwardCommand`) sets `ControlMaster=no` and uses a connection of its own.

`SSHControlDirectory` holds the multiplexing sockets in a private (0700) directory. `SSHMaster.exit()` closes both masters of a key when the link died, so the next ssh opens a fresh connection. It removes only the socket of one of those masters that ssh found nobody listening on (see [remote-link.md](remote-link.md#ssh-options)).

### Staying connected

- **Backoff.** `Backoff.default` waits 0.25, 0.5, 1, 2, then 3 s between attempts, and 20 s after 10 failures in a row. `HostConnection` retries until `stop()`.
- **Connected.** A link counts as `.connected` only once the host has sent a valid line. Over ssh, writing `hello` succeeds as soon as ssh starts.
- **Heartbeat.** With a host that announces `HostFeature.linkAck`, `Heartbeat.default` pings every 2 s. Anything from the host proves the link, also bytes of a line still arriving; after 6 s of silence it is dead. A host that announces only `ping` keeps `Heartbeat.legacy`: 15 s and 30 s. A channel that delivers nothing within 12 s of `hello` is dead too. A dead link is closed, the ssh masters are dropped and the next attempt starts without waiting for the backoff.
- **Sending.** `HostConnection.send` queues and returns; one task per channel writes. A full ssh pipe never holds up reading or the heartbeat.
- **Triggers.** `ReconnectTriggers` (`Sources/MCClient/Network/ReconnectTriggers.swift`) checks the link at once after wake, after a network change, and when the app becomes active after at least 60 s away.
- **Version.** A snapshot with a higher `protocolVersion` stops the reconnecting. The user is asked to update.

`ConnectionState` is `connecting`, `connected`, `reconnecting(attempt:)` or `failed`.

Flow control, the host's priority lanes, the two ssh masters and the measured numbers are in [remote-link.md](remote-link.md).

### Working offline

- `OfflineCache` (`Sources/MCClient/Offline/OfflineCache.swift`) keeps the last state on disk: sessions, pending and resolved decisions, and the conversations of the 10 most recently viewed sessions, 500 items each. It is one JSON file, mode 0600, in a 0700 directory, at most 20 MiB. It is bound to one Studio and removed when the Mac's role changes.
- `OfflineCacheKeeper` (`Sources/MCUI/App/OfflineCacheKeeper.swift`) saves it every 30 s.
- `OfflineQueue` (`Sources/MCUI/Model/Offline/OfflineQueue.swift`) holds verdicts given while the link is coming back. It holds at most 20. After the next snapshot, a verdict is sent only while its decision is still pending. A verdict that has waited `OfflineQueue.verdictLifetime` (10 minutes) is dropped at the next tick or snapshot: its card comes back and a note asks to decide again (`AppModel.expiredMessage`).
- `HeldSends` (`Sources/MCUI/Model/Session/HeldSends.swift`) holds messages typed while the link is coming back. It holds at most 50 and never expires them. How they, and messages lost in a drop, are sent after a reconnect is in [client-structured-sessions.md](client-structured-sessions.md#after-a-drop-the-catch-up).

## SSH and Tailscale

The laptop reaches the Studio only through ssh. Octopod does not use Tailscale's API. Tailscale is a network the user sets up, and the app's `authorized_keys` line limits the key to Tailscale's address ranges by default (`AuthorizedKeyLine.tailscaleSources`: `100.64.0.0/10` and `fd7a:115c:a1e0::/48`).

There are two ways to authenticate.

**The user's own ssh setup.** The app runs ssh with the user's keys and config. On the Studio, sshd starts the login shell, which runs `nc -U <socket>`. This key is a full shell on the Studio.

**The app's own key.** `Sources/MCAccess/` sets it up from Settings › Security.

- `AppKeyStore` makes an Ed25519 key with `/usr/bin/ssh-keygen`, in a 0700 folder, without a passphrase. The folder is `AI Mission Control/ssh` in the laptop's Application Support. The folder kept its name when the app was renamed.
- `HostKeyPinner` fetches the Studio's host key with `ssh-keyscan`, shows its fingerprint and writes it to the app's own `known_hosts` only after the user confirms.
- `AuthorizedKeyLine` builds the Studio's `authorized_keys` line. `AuthorizedKeysInstaller` adds it, only when the user presses the button on the Studio, after a timestamped backup.
- `SSHIdentity` (`Sources/MCClient/SSHIdentity.swift`) then makes ssh offer that key and nothing else: `IdentitiesOnly=yes`, `IdentityAgent=none`, `StrictHostKeyChecking=yes` against the pinned file, and no forwarding.

The line has this shape:

```
restrict,pty,command="'<host folder>/bin/mc-relay' --socket '<host folder>/control.sock' --key SHA256:… [--presence <key>]",from="…" ssh-ed25519 AAAA… ai-mission-control
```

Every field is validated to a closed alphabet before it is placed, so no input can end a quoted option early or start a second line.

## mc-relay

`mc-relay` is the forced command behind the app's key. sshd runs it for every connection made with that key, whatever the client asked for. All logic is in `Sources/MCRelayKit/`.

- `RelayConfig` parses the relay's own arguments from the `authorized_keys` line: `--socket`, `--key`, `--presence`. The client cannot change them.
- `RelayRequest.classify` reads `SSH_ORIGINAL_COMMAND`. The text is only compared. It is never executed or passed to a shell.

| Request | Recognised as | What the relay does |
|---|---|---|
| `control` | No command, or `nc -U <socket>` | Writes `relayHello`, then copies bytes between ssh and the control socket (`RelayBridge`) |
| `attach(session:proof:)` | `attach <window> <unix-seconds> <signature-base64url>`, with a name of `[a-z0-9-]{1,64}` and the laptop's presence signature over `PresenceStatement.attach(window:)`. The older `tmux -L mission-control attach -t '=<name>'` is refused | Writes `relayHello` and `authorizeAttach(window:proof:)` on the control socket, reads one line, and only on `attachAuthorized(window:allowed: true)` closes it and replaces itself with `tmux attach` to that one window (`Relay.swift`, `RelayAttach.swift`). Any other answer, or none in time, refuses. See [presence-and-phone.md](presence-and-phone.md#terminal-attach) |
| `forward(port:)` | `forward <port>`, a plain decimal in 1024…65535 | Asks the host, then carries one TCP connection to the Studio's loopback (`RelayForward`) |
| `refused` | Anything else | Prints "this key only opens Octopod" and exits with status 77 |

The relay never starts a shell. It always opens its own socket path, not the one the client named.

The `relayHello` line tells the host the client's address (from `SSH_CONNECTION`), the key's fingerprint and the presence key. The host honours it only from its own copy of `mc-relay`. See [presence-and-phone.md](presence-and-phone.md).

## Where the helpers come from

`mc-relay` and `octopod-agentd` ship inside the app bundle next to the main executable (`HostRuntime.helperFolder`, `Sources/MCUI/App/HostRuntime.swift`). At start the host copies `mc-relay` to `bin/` in its folder (`HostPaths.installRelay`), and installs `octopod-agentd` for its build ([session-broker.md](session-broker.md)). The `authorized_keys` line names that copy, so it outlives the bundle being moved, renamed or updated. When the copy cannot be installed (no `mc-relay` in the bundle, or the write fails), the host removes the old one (`HostPaths.installRelayFailingClosed`) and logs a `SECURITY` line: the app's key then reaches nothing, and no relay hello is honoured, rather than an older relay serving it.

## A permission request, end to end

1. The agent wants to run a tool. It asks through its own protocol: Claude Code writes a `can_use_tool` control request, Codex a JSON-RPC server request.
2. The session's driver maps it to an `ApprovalRequest` and emits `AgentEvent.approval`. The session's pump hands it to `HostEngine.approvalArrived`.
3. `ApprovalBroker.dispose` asks `RuleEngine`. A safe request is recorded and answered at once.
4. Otherwise the engine holds the request (`PendingApprovals`), stores a pending `DecisionRecord`, emits `decisionCreated` to every client and tells the phone.
5. The window shows a card. The user approves or denies. The window sends `ClientMessage.decide`.
6. From a laptop, an approval of an escalated request carries a `PresenceProof` for exactly that approval.
7. The engine checks that the held request still reads as the record shows it, stores the resolution, emits `decisionResolved`, and writes the one answer with `AgentSession.answer`.
8. The agent goes on, or stops.

If anything fails on the way, nothing is allowed: the request stays unanswered, is denied, or expires. See [rules-and-decisions.md](rules-and-decisions.md).

## Design rules that hold everywhere

These show in every target:

- **Argument arrays, never shell strings.** Every external process runs through `ProcessRunning` (`Sources/MCHost/Process/`) or `ProcessLauncher` with an argv.
- **Bounded everything.** Lines, files, listings, buffers, process output and waiting times all have a named limit.
- **Untrusted text.** What agents, repositories, GitHub or a peer wrote is sanitised and bounded before it is stored, shown or sent to a model.
- **Fail safe.** An error never allows a request.
- **Nothing in the user's global agent configs is modified.** Settings travel per session, as flags or a per-session settings file.
- **Seams for tests.** Processes, the network, the Keychain, the clock and power assertions are protocols or closures, so tests replace them.
