# Security model

**The security policy is [SECURITY.md](../../SECURITY.md).** It states the boundary Octopod defends, what each control promises and does not promise, what is in scope, and how to report a vulnerability. This page does not repeat it.

This page is a map for people who change the code: where each control lives, and which invariants a change must keep.

## The boundary

SECURITY.md defines it: the user's macOS account on each Mac. Read "What the controls do and do not promise" there before changing any file listed below.

## Where each control lives

| Control | Code | Page |
|---|---|---|
| Only this user reaches the sockets | `UnixSocketServer` (0600 socket, 0700 folder, peer uid check), `HostPaths.prepare` | [architecture.md](architecture.md) |
| Deterministic allow and escalate rules | `Sources/MCCore/` | [rules-and-decisions.md](rules-and-decisions.md) |
| No allow on error; an allow only for what was shown, once, to the session that asked | `HostEngine+Approvals.swift`, `ApprovalBroker`, `PendingApprovals` | [rules-and-decisions.md](rules-and-decisions.md) |
| Audit trail | Triggers in `Migrations` | [store.md](store.md) |
| The app's restricted SSH key | `Sources/MCAccess/`, `Sources/MCRelayKit/`, `SSHIdentity` | [architecture.md](architecture.md#ssh-and-tailscale) |
| Who is connecting | `RelayPeerCheck`, `HostEngine+Clients.swift`, `NewDeviceLimiter` | [presence-and-phone.md](presence-and-phone.md) |
| Proof of presence | `PresenceGate`, `HostEngine+Presence.swift`, `PresenceKeyStore` | [presence-and-phone.md](presence-and-phone.md) |
| App lock | `AppLock` | [presence-and-phone.md](presence-and-phone.md#app-lock) |
| Phone approvals | `PhoneApprovals`, `PhoneTokenSigner`, `PhoneScope` | [presence-and-phone.md](presence-and-phone.md#approve-from-phone) |
| Trust questions are the user's | Nothing answers one: no pane is typed into; Codex runs read-only in an untrusted folder; Codex records a folder's trust only on the user's click on **Trust this folder in Codex**, through Codex itself (`CodexTrustProbe.record`), signed for that folder from a laptop | [rules-and-decisions.md](rules-and-decisions.md#trust-questions), [codex-app-server.md](codex-app-server.md#asking-codex-to-record-trust) |
| tmux clients cannot run commands | `TmuxLockdown` | [session-engine-tmux.md](session-engine-tmux.md#lockdown) |
| Git never runs a repository's programs or reads outside it | `HardenedGit`, `GitInstall` (the sandbox profile), `GitHardening`, `GitConfirmations` | [git-and-review.md](git-and-review.md#hardening) |
| Files served to a client stay in scope | `ArtifactScope`, `ReviewFileReader`, `PathGuard`, `SensitiveNames` | [artifacts-attachments-ports.md](artifacts-attachments-ports.md), [git-and-review.md](git-and-review.md) |
| Uploads are checked and re-encoded | `AttachmentService`, `AttachmentImage` | [artifacts-attachments-ports.md](artifacts-attachments-ports.md#attachments) |
| Only a live session's port is forwarded | `PortWatcher.authorize`, `RelayForward` | [artifacts-attachments-ports.md](artifacts-attachments-ports.md#ports) |
| The supervisor only reads and proposes; it acts without a click only inside a standing grant the owner gave | `SupervisorTool.Handler`, `SupervisorAppAccess`, `UntrustedFence`, `GrantGate`, `GrantExecutor`, `HostEngine.performGranted` | [supervisor.md](supervisor.md), [supervisor.md](supervisor.md#grants) |
| Housekeeping removes only what the host calls safe | `LeftoverScanner`, `DiskScope` | [health-and-housekeeping.md](health-and-housekeeping.md) |
| Signed updates only | `UpdateConfiguration`, `SparkleDelegate` | [updates.md](updates.md) |
| Logs carry no secrets | `LogRedaction`, `HostEngine+Logging.swift` | [resilience.md](resilience.md#logging) |
| Only this user's host reaches a session's broker, and a broker is started without a secret in its arguments | `BrokerServer`, `BrokerChannel.connect`, `BrokerLauncher`, `BrokerScanner` | [session-broker.md](session-broker.md#the-hosts-side) |

## Where secrets are kept

No secret is in the repository, in a log line or in a message to a client.

| Secret | Kept in | Code |
|---|---|---|
| The supervisor's Anthropic API key | The Studio user's Keychain. Read per run, sent only as a request header | `KeychainAPIKeyStore` |
| The phone-approval signing secret | The Studio user's login Keychain | `KeychainSecretStore` |
| The laptop's SSH private key | A 0600 file in a 0700 folder on the laptop, no passphrase | `AppKeyStore` |
| The laptop's approval key | The Secure Enclave. The file holds only the wrapped blob | `PresenceKeyStore` |
| The agents' own logins | Wherever `claude` and `codex` keep them. The host never reads them | |

The ntfy topics are in `config.json` (mode 0600). SECURITY.md treats both topics as public.

`Tests/` never reads any of these. See [testing.md](testing.md#safety-rules-for-tests).

## Invariants to keep when changing code

Each of these is true of the code today. A change that breaks one is a security change and needs to be called out in review.

### Text from a laptop

The threat: someone holds a copy of the app's SSH key but has no Touch ID. Two kinds of message text would otherwise go round the rules from such a connection, so the host asks for a proof bound to the exact text (`PresenceStatement.message`, and `startPrompt` for a new session's prompt):

- **`@` mentions.** The CLI may resolve `@path` by reading the file without asking for Read, so the rules never see it (the same reason `GrantText` refuses mentions under a grant). A mention that resolves outside the session's checkout, its project folder and its upload folder (absolute, `~`, or climbing out with `..`), or that names a secret by `SensitiveNames`, needs a proof. Look-alikes (U+FF20, U+FF0F) and hidden format scalars are folded first. The host applies `.` and `..` and then follows the links of the longest part that exists (`HostEngine.resolved`), so a link inside the project that leads out counts as out. Mentions inside the project stay free.
- **Configuration-writing commands.** Claude's `/config`, `/agents`, `/output-style`, `/import`, `/fast`, `/autocompact` and `/advisor` (`TextPresence.claudeConfigCommands`), and any name or alias of a catalog row marked `changesUserConfig`, go as text (ruling R13) but write the agent's configuration. From a laptop they need a proof, as `/mcp` and `/permissions` do through the palette.

The rule is in `Sources/MCCore/TextPresence.swift` and is shared by the host and the client, so the client asks for Touch ID with the exact text before it sends. The Studio's own window needs nothing. Whether a headless CLI expands `@` in a stream-json user line is not verified live; the check does not depend on it.

### Decisions

- Only a rule's `.allow` or an explicit user decision allows. Every error path yields no decision.
- A record whose detail was cut (`detailTruncated`) is never offered for approval.
- The first decision wins. A resolved record never changes.
- A question is answered, never approved. The phone never answers one.
- `HostEngine.handle` calls `presenceRefusal` before anything else.
- The supervisor never decides. `propose_decision_review` returns a request's id, a suggestion and a reason; the client draws its own record in the Inbox's `DecisionCard`, and only the user's click on it calls `AppModel.decide`. The tool refuses to suggest `allow` unless `DecisionReviewTools.mayAllow` holds: pending, `ruleReason == HostEngine.undecidedReason`, not secret-related, not truncated, and no question, plan or form. See [supervisor.md](supervisor.md#decision-review-tools).
- The supervisor's text never carries a clickable link. Its replies and summaries are drawn as Markdown with every link taken off (`MarkdownBlock.withoutLinks`): a link's words and its URL are plain text. See [supervisor.md](supervisor.md#how-replies-are-drawn).
- A wake runs with no one watching, and its one proposal may start under a grant, so it reads only its own project: `SupervisorTool.wakeTools` (no cross-project search or read, no other project's sessions), its context lists its own project only, and `SupervisorService.wakeAction` drops any card but a brief for a step of a goal it was woken for before the card is recorded or offered to the grants. See [supervisor.md](supervisor.md#events-and-wakes).
- A `messageOwnSessions` or `controlOwnSessions` grant never messages or compacts a session whose mode is now wider than `rules` (`acceptEdits`, `bypass`), however it got there: `HostEngine.grantedSessionRefusal` reads the session's current mode at use time and refuses with `HostEngine.grantWideMode(_:)`, which the executor logs and the proposal keeps as a card. A grant starts only `plan` or `rules` sessions, so a widened one would carry out the grant's text without asking. An interrupt still goes: it only stops the session.
- From a laptop, saving a proposed plan or note, or retiring a note, needs presence bound to the record's stored action (`PresenceStatement.actOnProposal`): a plan changes what a goal's grant covers, and a note changes what every later run reads.
- The supervisor never controls a session except by the user's click or inside a standing grant the owner gave. `propose_session_control` returns a session id, one of five controls (interrupt, compact, model or effort, stop a task, resume; none widens what the session may do) and a reason, checked against the session's live state; a session in a terminal is refused. The user's click on `SessionControlCard` sends, once, through the session's own intent, after `AppModel.controlAvailability` checks the state again; with a current host the client sends only `recordProposalControl`, and the host claims the card once across clients and runs the stored control through `handle`, with every check of the control's own request. A `controlOwnSessions` grant covers only an interrupt and a compact without instructions, of the Supervisor's own sessions; the host claims the card the same way and checks the session's state again itself (`HostEngine.grantedSessionRefusal`: listed, structured, agent running, not paused, no trust question, no pending approval or question, working for an interrupt and idle for a compact), because no client's `controlAvailability` runs. A model or effort change shows the current and the proposed model and effort, and no grant ever covers it. See [supervisor.md](supervisor.md#session-control-tools).
- The supervisor acts without a click only inside a standing grant, and only the owner creates one. This is the owner's decision in the assistant spec §16, item 2 (`docs/superpowers/specs/2026-11-29-supervisor-assistant-design.md`): "Grants: yes, within the limits of §7: created only by the owner, nothing granted by default, revocable, time-boxed, visible and audited, and never covering approval of a session's tool use." In the code:
  - **created only by the owner:** a grant comes to exist only through the client's `giveGrant`, which needs `SupervisorConfig.grantsEnabled`, Touch ID or the Mac's password on the client, and from a laptop a presence proof of exactly that draft (`PresenceStatement.giveGrant`). The brain's `propose_grant` only makes a card; `GrantGate` never performs `.giveGrant`, and `GrantExecutor.request(for:)` has no request for it;
  - **nothing granted by default:** the switch is off by default, and turning it off revokes every live grant;
  - **revocable:** `revokeGrants` (one, or all with ⌃⌘., or ⌘K's "Revoke all grants") takes effect at once, also after a use was counted. Liveness and the switch are checked again by `GrantStore.recordUse` inside its transaction, by `claimBriefStart(...grant:)` when the engine uses a start's claim, by `HostEngine.performGranted` (`SupervisorService.grantMayAct`) as the last step before `handle` for a message or a control, and by `HostEngine.begin` just before a start's agent launches and again just before its prompt is sent, so a revoked grant's agent is never launched, or is stopped having been told nothing (its claim stays and its card turns stale). Only a start whose prompt is being sent in that last instant can still go on; with "Revoke and interrupt its sessions" it is interrupted as soon as it is recorded (`interruptOnStart`, which holds only grants with a start in flight and drops each when it settles). A grant with an `expired` audit row is never live again, even when the clock goes back, and grants switched off are ended for good, so switching them on again revives none;
  - **time-boxed and bounded:** at most 8 hours, counted (`uses`, an hourly rate), one live grant of each kind per project, ended by itself on expiry, a closed goal, an unlisted project, three errored sessions, or grants being switched off. (The spec's "brain fails its surface check" end belongs to the subscription brain, which the owner dropped in §16, item 1; the API brain has no tool surface beyond its registry, so there is no such check to fail.);
  - **visible and audited:** the chip on every client, "Done under your grant" cards, "by Supervisor" sessions (started, messaged or controlled under a grant), every message a grant sent marked as the Supervisor's in the session's conversation (`TimelineItem.author`; the engine refuses to send one whose mark cannot be stored), and the append-only `supervisor_audit` (given, used before each act, revoked, expired), which survives restarts. If the `used` row cannot be written, nothing is sent;
  - **one act per card:** a brief's start, a message and a control are each claimed once, on the supervisor's actor, by a click or by the grant (`claimGranted`, `claimBriefStart(...grant:)`, `claimReply`, `claimControl`); the loser sends nothing, and the proposal is labelled by the winner;
  - **no command and no file mention:** a prompt or a message whose first non-blank scalar is `/`, or that holds an `@` followed by anything but white space, after control and format scalars are dropped and the rest compatibility-mapped (so U+FF0F, U+FF20 and U+FE6B count, and U+200B or U+FEFF hide nothing), stays a card at the gate (`GrantText`, in `grantVerdict`) and is refused again by `performGranted`, because the CLI may read a mentioned file without asking for Read;
  - **never covering approval of a session's tool use:** `HostEngine.performGranted` takes only a brief's start in `plan` or `rules`, a plain message to an idle own session, an interrupt, and a compact without instructions; never `decide`, `answerQuestion`, `answerTrustPrompt`, a hook test, a mode change, git, notes, plans or grants. It refuses a session that waits on an approval or a question. A session started under a grant asks the user for every escalated tool, as any other.
  - See [supervisor.md](supervisor.md#grants).

### Input from a client

- A client never names a directory. Sessions start only in a scanned project matched exactly. Git targets are resolved on the host.
- An artifact is named by an id from the session's own listing.
- Every `ClientMessage` field that reaches a command line is validated first: `HostAddress`, `BranchName.isSafe`, `SessionTitle.check`, `ModelCatalog.validate`, `HostEngine.checkPrompt`.

### Input from an agent, a repository or the network

- Agent protocol lines, transcripts, git output, GitHub data and tool results are untrusted. They are sanitised and bounded before they are stored, shown, logged or sent to a model.
- Text that goes to the model is fenced with `UntrustedFence`.
- A path from an agent is accepted only under the root it may write, by path and by file identity.
- **Sign-in links from a session** (`Sources/MCHost/Ports/HostEngine+SignIn.swift`) are read from the agent's streamed text, its replies and its tool calls' one-line summaries, never from a tool's output. The host offers only an `https` page whose `redirect_uri` is `http` on loopback, and only while the session listens on that port; the client checks the link again and opens nothing without a click. Residual risk: the agent's own words can carry a link a web page or a file put in front of it, and its page host is not checked, so a page that looks like a sign-in but is not one can be offered while the session listens on that port (for example a dev server). The card names the page's site, and the user decides.
- **Claude's sign-in terminal** (`openSignInTerminal`, and `beginLogin` for Claude) needs a presence proof from a laptop (`PresenceStatement.signIn`), like opening a session in a terminal.
- **Codex's own sign-in page** is passed on only when it is on `auth.openai.com` (`HostEngine.isCodexLoginPage`).
- **Forwarding the Codex sign-in's callback.** `PortWatcher.authorize` (what `mc-relay`'s `authorizeForward` asks) allows a port a session listens on, and one more: while a Codex sign-in this host started is under way, exactly the loopback callback port in the page the host itself received from Codex (`LoginCoordinator.setCallback`, `HostEngine.loginCallbacks`), and only when a fresh scan finds that sign-in's own process (`scanRoots(of: codexLoginOwner)`) listening on it. Another program on the port, any other port, and the same port before the sign-in or after it completes, is cancelled or times out are refused. As for sessions, a forward already authorized keeps its lease until its connection ends.

### Processes

- Every external process is started with an argument array, never a shell string.
- Where a shell reads text anyway, the text is fixed or built from checked parts:
  - the remote command ssh sends (`nc -U '<socket>'`, the tmux attach command), quoted by `ShellQuote`;
  - `LoginShellPath`'s fixed script.
- A prompt always follows `--`, so it can never be read as an option.
- Every process has a deadline and an output cap (`SystemProcessRunner`).
- **Suggested updates** (`Sources/MCHost/Initiative/UpdateRunner.swift`). After the user's click (and from a laptop a presence proof), the host may run exactly one of: `<brew> upgrade --formula <name>`, `<npm> install -g <name>@<version>`, `<pnpm> add -g <name>@<version>`, `<python3> -E -m pip install --user --upgrade <name>==<version>`, from the tool's fixed path (`ToolLocator`). The name and version come from a fresh run of the check, each passing `PackageName.parse` / `PackageVersion.parse`; the version must be exact; names that a tool could read as a file are refused; the agent CLIs are never updated here. The command is built by the host (`UpdatePlan`) and must equal the one the card showed. Casks and macOS updates are never run. One at a time, 15 minutes, own process group, the checks' fixed environment and folder, no shell, no `sudo`. **Open Software Update** runs only `/usr/bin/open x-apple.systempreferences:com.apple.Software-Update-Settings.extension`.
  - What the click allows is wider than the argument array: an update downloads and runs the package's own install code from the network, as the user. That includes npm and pnpm lifecycle scripts, building a pip source distribution, a Homebrew formula's Ruby and its tap, and the same for every dependency. Octopod bounds which command runs, not what the package does.
  - The user's own configuration of each tool applies, because `HOME` is the user's: `~/.npmrc`, `pip.conf` (`~/.config/pip/` and `~/Library/Application Support/pip/`), `~/.homebrew/brew.env` and the like. Registry, index and tap settings there decide where packages come from. A project's own files never apply: the working folder is the checks' private folder, emptied before each update.
- **Descriptors have one owner.** Each descriptor is closed exactly once, by the one object or thread that owns it, and never after it was handed on:
  - A type that wraps a descriptor closes it in its `deinit` (`BrokerChannel`, `SocketHandle`, `HostLock`, `OpenNode`, and `DescriptorChannel` through its `release` closure). `SubprocessTransport.closeStdin` takes the descriptor out of its slot under the lock before closing it, so a second call finds nothing.
  - A pipe end given to a reader thread is closed by that thread when it stops reading (`SpawnedHookProcess`, `CheckProcessRunner`, `StderrCollector`). The code that started the child closes only its own ends.
  - A descriptor given to a `FileHandle` is either the handle's (`closeOnDealloc: true`, closed only through the handle) or stays the caller's (`closeOnDealloc: false`). Foundation's `Process` does not close a handed-in `FileHandle`; it closes the child's end of a `Pipe` through the `Pipe`'s own handle.
  - A double close is a security bug, not a leak: the number may already belong to another socket or file, and closing it cuts off another part of the app.
- **Descriptors are close-on-exec.** Every `open` and `openat` passes `O_CLOEXEC` (`Store.prepareFile` included). macOS has no `SOCK_CLOEXEC` or `pipe2`, so sockets and pipes get `FD_CLOEXEC` right after they are made (`BrokerSocket.stream()` for every socket the broker code makes, `TmuxSocketProbe.connectResult`, `LoopbackPortProbe`, `SSHControlDirectory.connectError`, and in `mc-relay` `RelayBridge.connect` and `RelayForward.connect`, `Spawn.pipe`, `SocketHandle.adopt`, `BrokerChannel.init` for an accepted socket). Every child is started with `posix_spawn` and `POSIX_SPAWN_CLOEXEC_DEFAULT` (`Spawn.process`, `BrokerDetach.spawnDetached`) or with Foundation's `Process`. Both give the child only the descriptors they name, so the moment between `socket` and `fcntl` leaks nothing. `mc-relay` starts no child, but in attach mode it replaces itself with tmux (`execv`); it has no socket open then, and its sockets are close-on-exec in any case.
- **One broker binds a socket path at a time.** Two sessions whose ids share their first 12 hex digits share a socket path but not a folder or a `broker.lock`. `BrokerServer.start` therefore takes an `flock` on `agents/.<12 hex>.sock.lock` (`SocketPathLock.claim`) before its stale check, and holds it for as long as the socket listens: until `BrokerServer.stop` has removed the socket, or the process ends.
- **`ECONNREFUSED` alone never removes a socket.** A connect is refused at once both by a file nobody listens on and by a live listener whose backlog is full (Darwin), or one between `bind` and `listen`. So the rule is the lock, not the probe:
  - A broker socket file is removed only by a process that holds its path's lock right then: `BrokerServer.removeStale` (inside `start`) and `SafeRemover.removeSocket` (housekeeping, which tries the lock 5 times, `SafeRemover.socketLockAttempts`, and otherwise fails with `EBUSY` and keeps the file). Since every listening broker holds that lock, neither can meet a live broker's socket.
  - Housekeeping judges a socket with no session folder dead only when its path's lock is free (`SocketPathLock.isFree`: no lock file, or a regular file of this user that can be locked now) and connecting is refused. A lock path that is anything else counts as held.
  - The probe can still only keep a file: a connect that succeeds is `.alreadyRunning`, and any errno but `ECONNREFUSED` or `ENOENT` keeps it.
  - Brokers started by a build from before this rule held the lock only until they listened. For them the probe is still the only test, until they end.
  - A held lock is tried again for about 2 s (`SocketPathLock.attempts`, 10 ms apart); then the path is `.alreadyRunning` (exit 75). Anything but a regular file of this user at the lock's path is `.occupied` (73).
  - Housekeeping removes a lock file only while it holds that lock and no socket is at the path (`SocketPathLock.removeUnused`). After locking, a broker checks that the path still names the file it locked (same device and inode); if housekeeping removed it in between, the broker starts again on the new file. So every holder holds the one file the path names, and a third broker cannot lock a fresh file beside it.
  - `BrokerScanner` and housekeeping's judging skip dot-files.
- **A closed listener can answer for a moment.** While `posix_spawn` starts a child, the child holds a copy of every descriptor of the parent, close-on-exec or not, until its exec is done. A listener closed in that moment still accepts connections. `BrokerServer.removeStale`, `UnixSocketServer.removeStaleSocket` and `BrokerJournals.nobodyListens` read any accepted connect as "someone listens". That errs on the safe side: a stale file is at worst kept until the next check. The same copy can hold a path lock for a moment, which is why a lock is tried more than once.
- **The other `ECONNREFUSED` readers are guarded by a lock too.** `UnixSocketServer.removeStaleSocket` (the host's control socket) runs only while the host holds `HostLock`, so no other host listens there. A broker connection that is refused (`BrokerFailure.gone`, `BrokerScan.dead`) means the end of a session only when no process holds the folder's `broker.lock`, which a live broker holds for its whole life.
- **The laptop removes only its own dead ssh sockets.** `SSHControlDirectory` (0700, owned, `lstat`-checked) holds the multiplexing sockets. `SSHMaster.exit()` removes a socket only when its own `ssh -O exit` reported a refused connect on exactly the path `ssh -G` names as that master's expanded `ControlPath` (`SSHControlPathQuery`), the file is this user's socket, a `connect()` to it is refused, and its device and inode are unchanged (`SSHControlDirectory.removeDeadSocket`). ssh's temporary names, and other keys', channels', hosts' or folders' sockets are never removed. A socket under a live master is never removed either, except one whose mux backlog is full, which refuses like a dead one; it then keeps running until `ControlPersist` ends. Deleting a live master's socket leaves it running unreachable, so the next connect logs in again and starts a second master.
- **Codex folder trust** ([codex-app-server.md](codex-app-server.md#asking-codex-to-record-trust)). Octopod never writes `~/.codex/config.toml` and never answers Codex's trust question on its own. **Trust this folder in Codex** asks Codex itself to record the trust: a short-lived app-server, with the usage probe's scrubbed environment and hooks off, loads one `workspace-write` thread in that folder and no turn, and Codex writes its own `projects."<folder>"` entry. It runs only after the user's click on a confirmation that names the folder, only for a project the host lists (matched exactly), and from a laptop only with a proof bound to that agent and folder (`PresenceStatement.trustFolder`). Reading the trust (`readFolderTrust`) writes nothing and needs no proof. It is refused for the home folder, `/` and the refused system trees (`ProjectSourceGuard.placeRefusal`), for a path that is not its own `realpath`, and for a folder inside a Git repository that is not its top level (`rev-parse --show-toplevel` through the hardened git; a git that can't say refuses it): Codex keys trust by real path and by repository, so it could otherwise record trust for a folder the confirmation did not name. The probe compares Codex's merged `projects` table before and after and reports any other entry that appeared or changed (`TrustRecording.otherFolders`). Probes run in the background (`answersInBackground`), one at a time: one runs and at most three wait, a read never takes the last place (kept for Trust), and two reads of one folder share one probe. The thread load makes Codex load the folder's own settings, including MCP servers a user or project config defines; that is not switched off (no per-thread override for `mcp_servers` is evidenced; live check 2.18). The confirmation says so: "Codex will load this folder's own settings, including any MCP servers it defines, now and in every later session. Every later Codex session in this folder may then run without asking. Trust only folders you trust." A new trust widens what every later Codex session in that folder may do: that is the click's meaning.
- **MCP servers** ([mcp-servers.md](mcp-servers.md)). Octopod adds, edits and removes a server only by running the agent's own CLI (`claude mcp add-json|remove`, `codex mcp add|remove`), never by writing `~/.claude.json`, `.mcp.json` or `~/.codex/config.toml`. The host builds the commands (`McpCommandBuilder`) from a change that passed `McpValidation` on the host; nothing passes through a shell, and a name can never be read as an option. It runs only the commands a preview showed, once, within 5 minutes, after the user's Run; from a laptop with a proof bound to that preview (`PresenceStatement.mcpChange`). The project must be one the scan lists; the user's own servers are written from an empty folder of the host's. Secret values (variables and headers) reach Claude on stdin, never as arguments. Codex takes a program server's variables as arguments only (see Known gaps), and an address server's token through the name of the user's own variable (`--bearer-token-env-var`). Headers go only to an `https` address or to this Mac's loopback. A value is never shown, logged or sent back: previews mask every setting, kept ones included, so the proof binds every name that runs; entries carry only names; issues and the CLI's words are masked (every value and its JSON-escaped form, longest first) before they are cut. A cancelled preview is discarded and expired ones are purged. An edit reads the server again first and does not run when it cannot be read, was cut when read, or a kept value looks masked; a failed re-add puts the server back from what was read and says so. Changes of one agent run one at a time. The CLI's output is untrusted: capped at 256 KiB, read line by line or as JSON, lists capped, text cleaned. Signing in is the session's own request (`mcp_authenticate`, `mcpServer/oauth/login`), which needs presence from a laptop. The page is a plain `https` address shown with its host, and opens only on the user's click. A laptop forwards exactly one port for it: the one Claude says it waits on, and only when the page's `redirect_uri` names that port (host and client both check), or the loopback port of Codex's page. Adding a server lets the agent start a program or reach an address as the user: that is the click's meaning, not something Octopod limits.
- `mc-relay` compares the client's text. It never executes it.
- A broker gets the agent's environment as its own environment, scrubbed (`AgentEnvironment.scrubbed`), never as arguments. The scrub drops the agents' own variables (`CLAUDE*` but `CLAUDE_CONFIG_DIR`, `CODEX*`), every provider's (`ANTHROPIC*`, `OPENAI*`, `AZURE_OPENAI*`, and any name ending in `_API_KEY`, `_API_BASE`, `_API_URL`, `_API_HOST` or `_BASE_URL`), `AI_AGENT*` and `MC_*`, so no key bills a session and no base URL sends its requests elsewhere. `BrokerLauncher.launch` refuses agent arguments that hold a credential.
- A session's folder is called dead, and so may be deleted and its agent reaped, only when nobody listens on its socket and no process holds its lock (`BrokerScanner`, and the same test in `BrokerTransport`). What cannot be judged is `unreachable` and is shown to the user; nothing is stopped for it. What a `meta.json` or a journal says is never run.
- A `BrokerTransport` stream that ends without `exited` says nothing about the agent. The host never starts a second agent for that session by itself.

### Files

- The host folder and everything private in it is 0700 or 0600, checked before use, never loosened.
- Files are opened with `O_NOFOLLOW` where a link could be planted.
- The host never modifies the user's agent configuration under `~/.claude` or `~/.codex`, with one exception: the doctor's config change card (`CLAUDE.md`). It reads transcripts and rollouts there.
- The doctor's config change (`Sources/MCHost/Doctor/ConfigChange*.swift`, `ConfigWriter.swift`, `ConfigBackups.swift`, `Engine/HostEngine+ConfigChange.swift`) writes only after the user clicks Apply on a card that showed the whole diff:
  - only `~/.claude/settings.json`, `~/.codex/config.toml` and, in the attached project, `.claude/settings.json`, `.claude/settings.local.json`, `.mcp.json`, `AGENTS.md` and `CLAUDE.md`, by their real paths inside the home or the project;
  - never code that runs on the Mac, a permission, a credential or an environment value. What may change is an allowlist: in Claude settings only `enabledMcpjsonServers` (names removed) and `disabledMcpjsonServers` (names added); in `.mcp.json` only whole servers removed; in `config.toml` only `features.*` and `mcp_servers.*.enabled` (turned off), each to a bare `true` or `false`; `AGENTS.md` and `CLAUDE.md` any text without a secret. Hooks, plugins, an MCP server's command, arguments, URL or type, and a new server are never changed. JSON is checked by value and on every changed line; TOML by every key's full path and value (`ConfigChangeToml`): a file the scanner cannot read to the end or holds a line it cannot read, a result that says a key or the features twice, a changed line of any other shape, and a moved header that re-parents a key are refused;
  - a changed line that holds anything shaped like a secret is refused, and unchanged lines in the diff are redacted, so the card never shows a token of the file;
  - the host builds the change and its diff; the click carries only the message id, and the host takes the change from its own message, checks every rule again, checks each file's SHA-256 against the one the diff was made from, and replays the diff;
  - all files or none: backups first (in `<app data>/config-backups/`, folders 700, files 600, 30 days), then each file's hash checked once more and a temporary sibling renamed over it, with its mode, owner and group; a failure puts back what was written. Undo is all or none too, and only while every file is as the change wrote it. A change older than 30 days is neither applied nor undone;
  - from a laptop the click needs a presence proof bound to the message, to apply or undo, and to the files' new hashes;
  - tests use a temporary home through injected roots, and `ConfigWriter` refuses any path in the account's real home when the process runs tests.
- The supervisor's doctor reads agent configuration (`~/.claude/settings.json`, `~/.codex/config.toml`, `~/.codex/hooks.json`, a project's `.claude/` and `.mcp.json`, hook scripts) for the model, and only through `AgentConfigRoots` and `ConfigRedactor` (`Sources/MCHost/Doctor/`):
  - a config file is shown as an outline whose values come from a per-target allowlist. No allowlist holds an environment, a header, an argument, a URL or a credential helper. A permission rule shows its tool and first word only, and the status line's command its first word;
  - the commands of hooks and MCP servers are on the allowlist and are free text. They, hook scripts and the project's ordinary files pass a filter that redacts what is shaped like a secret (see Known gaps);
  - a project's `.mcp.json`, and every file below its `.claude` that is not a script or Markdown, read as a file shows keys and structure only;
  - a search in a doctor run shows a hit only when the searched text survives redaction, so it cannot confirm a hidden value;
  - `~/.codex/auth.json`, `~/.claude/.credentials.json`, keychains, any name holding `auth`, `credential`, `token` or `secret`, anything `SensitiveNames` refuses and anything outside the home and the attached project are never opened, by the path as written and by where it leads;
  - `~/.claude.json` is never shown: only MCP server names and the project's trust flag are taken from it. It and the shells' startup files are never read as hook scripts;
  - the home folder is given to `SupervisorService` by `HostRuntime`; nothing in the supervisor looks one up;
  - its read tools write nothing. See [supervisor.md](supervisor.md#doctor-tools).
- **A hook test runs the user's own hook as the user** (`runHookTest`, spec §15.3, ruling R25). It is not a sandbox, and the card says so. What limits it:
  - it runs only after the user's click on a card that showed the command (redacted), its config file and the whole sample, with a presence proof from a laptop that signs that content (`PresenceStatement.hookTest(messageId:agent:event:source:command:sample:projectFile:)`, rebuilt by the host from what it stored);
  - the click names only the message. The host stores the command redacted and finds the hook again in the config at the click: exactly one hook of that event, in that file, that reads the same once redacted. It runs that hook's real command, which never leaves the host. The model names a hook by index, never a command. Each test runs once;
  - a project's hook is tested only while the agent trusts the project (Claude Code's flag in `~/.claude.json`, Codex's `trust_level`), and its card says the command comes from the project's files;
  - `/bin/sh -c <command>` with the sample on stdin, its `cwd` set to the run folder, in a new empty folder under the host's folder (`HostPaths.hookTestsDir`) that is removed afterwards, never in a project. A sample may name relative paths only: no absolute path in any key or string (also inside a command or a flag), no `file:`, `~`, `$` or `..`, so nothing planted ahead of time under `/tmp` or elsewhere can be named; its top-level `cwd` is replaced by the run folder;
  - the environment is the agents' (`AgentEnvironment.scrubbed`): a denylist of API keys and agent variables, so `SSH_AUTH_SOCK` and other token variables of the app's environment pass, as in a real session;
  - anything still in its process group is killed at 10 s and when the shell exits; a descendant that left the group is not stopped;
  - its output reaches the model only cleaned, redacted line by line (`ConfigRedactor.redact`) and cut to 8 KiB a stream, inside the fence. The result's command is the redacted one.
  - only the app's entry point passes the real runner (`SpawnedHookProcess`); the engine has no default, and tests pass fakes.
  See [supervisor.md](supervisor.md#hook-tests).
- The one write to `~/.ssh/authorized_keys` happens when the user presses the install button on the Studio (`AuthorizedKeysInstaller`), after a backup.

### The network

- The host opens no TCP listener.
- The host's outbound connections are: the Anthropic API for the supervisor (`AnthropicClient`), the user's ntfy server (`NtfyNotifier`, `NtfySubscriber`), whatever the user's own `git` and `gh` reach, and the update feed (Sparkle).
- The laptop's outbound connections are ssh to the Studio, `ssh-keyscan` when the user pins the host key, and the update feed.
- The laptop listens only on 127.0.0.1, for port forwards it opened (`LoopbackListener`).

## Security-sensitive changes

The working agreement asks for security first. When a change touches any of these, review it against SECURITY.md and update that file if a promise changes:

- `Sources/MCCore/Policy.swift` and the rules engine;
- the decision flow and `PresenceGate`;
- `Sources/MCRelayKit/` and `AuthorizedKeyLine`;
- `PhoneScope` and `PhoneTokenSigner`;
- `GitHardening`, `HardenedGit` and `GitInstall` (and any new code that would start git another way);
- `ArtifactScope`, `ReviewFileReader`, `ProjectFiles`, `SensitiveNames`;
- `AgentConfigRoots`, `ConfigTarget.shownKeyPaths`, `ConfigRedactor`, `TomlOutline` and `HookCatalog.readableScript` (what of the agents' config reaches the model);
- `WritableTarget`, `ConfigChangePolicy`, `ConfigChangeLines`, `ConfigWriter` and `HostEngine+ConfigChange` (what of the agents' config the app writes);
- `UpdateConfiguration` and `Resources/Info.plist`;
- `.github/workflows/` and `scripts/release.sh`, `scripts/sign-app.sh`.

## Known gaps

- **Redaction by shape.** The doctor's second filter (`ConfigRedactor.redactLine`) guesses. What is shown as free text depends on it alone: the `command` of a hook and of an MCP server in a config file, a hook script, and an ordinary file of the project read in a doctor run. A secret there under a name the filter does not know, and with no known shape (a short password as a plain argument, for example), is sent to the model as it is. Other config values do not depend on it: environments, headers and arguments are never shown, permission rules and the status line show their first word, and agent config read as a file shows keys only.
- **Config change lines.** Whether a changed line of a config change may be shown depends on the same shape filter: a short secret with no known shape, on a changed line, would be shown on the card. It cannot be written into a protected key.
- **Config change context.** Unchanged lines around a change are shown with keys only (JSON), as `key = ‹redacted›` (TOML) or through the shape filter (`AGENTS.md`, `CLAUDE.md`, and JSON lines under an editable key). A plain secret in a Markdown file next to a change is shown as it is.
- **Agent instructions.** A config change may rewrite `AGENTS.md` or `CLAUDE.md`, which every agent working in the project reads, and the project's committed files reach its repository. The card says so with a chip ("Changes instructions every agent reads", "Shared with the project's repository"); the user reads the whole diff before Apply works.
- **Project paths.** The outline of `~/.codex/config.toml` keeps table headers, so the paths of the projects Codex trusts reach the model.
- **A remote push** runs the user's own ssh and credential helpers unsandboxed. Nothing of the repository's config reaches it.
- **Codex MCP variables.** `codex mcp add` takes a program server's environment variables as `--env NAME=VALUE` arguments: while it runs, other local users' processes that can read the process list can read them. The form and the confirmation say so ("Codex receives these values on its command line, which other local users can read while it runs"). Claude's are given on stdin; a Codex address server's token is never passed, only its variable's name.
- **Arguments read back from text.** `claude mcp get` joins a program's arguments with spaces, so an argument holding a space or a quote reads as several. An edit flags them and runs only after the user changed or confirmed them; the confirmation shows the server before and after. A server whose program, arguments or address were cut when read is not edited.
- **Sub-second edits.** An edit made in the same second as git's last index refresh, with its mtime put back, is invisible to git. A worktree holding only such an edit could be removed as clean.

Every other git the host starts on this Mac, and GitHub's `gh` with every git it starts, runs in a sandbox that lets it start only git's own programs (for gh, also itself and the keychain's `security`).

See [git-and-review.md](git-and-review.md#what-is-not-closed).

## Reporting

Do not open a public issue for a vulnerability. Follow "Reporting a vulnerability" in [SECURITY.md](../../SECURITY.md).
