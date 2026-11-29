# Structured Sessions Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace Octopod's tmux/TUI session engine with structured drivers (Claude Code stream-json, Codex app-server) that are a reliable replacement for terminal sessions used from the MacBook: sessions outlive the app, every function of both CLIs stays reachable, the app feels as fast as the CLI, and the old engine is deleted.

**Architecture:** One `AgentSession` protocol with two actor drivers (`ClaudeSession`, `CodexSession`) over one `AgentTransport` (`SubprocessTransport`: `posix_spawn`, own process group, bounded lines). Drivers emit a single `AgentEvent` vocabulary. A per-session broker (`octopod-agentd`) owns the agent process and a journal, outlives the app, and is reached through `BrokerTransport`; the host re-attaches and replays at start. `HostEngine` pumps events through `SessionReducer`, `LiveTimeline` and `ApprovalBroker` into the existing `SessionInfo`, `TimelineItem` and `DecisionRecord` types. tmux survives only as the "Open in terminal" hand-off.

**Tech Stack:** Swift 6 (strict concurrency), SwiftPM, Swift Testing, SwiftUI (macOS 26), system SQLite, SwiftTerm, swift-snapshot-testing. `claude` ≥ 2.1.332, `codex-cli` 0.172.x. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-11-29-structured-sessions-design.md` (read §3–§7 and §9 before any task; §8 and §8a before any UI task). Research: `docs/research/2026-11-28-structured-sessions/`.

## Global Constraints

- Security first; 100% test coverage enforced by `scripts/check.sh` (strict, 0 missed regions/lines/branches/functions); everything reviewed.
- Tests must never touch the user's real app data, real `~/.claude`, `~/.codex`, or the user's tmux server (`-L mission-control`). Tests use fake CLIs (scripted fake `claude`/`codex` executables or an injected process transport) that replay recorded protocol lines. Optional live smoke tests must be opt-in via env var and are never run by `check.sh`.
- Never modify `~/.claude/settings.json`, `~/.codex/config.toml`, `~/.codex/hooks.json` or other global user configs, from code or tests.
- Sessions use subscriptions only, never API keys. The supervisor's own API-key path is separate and unchanged.
- Codex trust and hook-review dialogs are never auto-answered. Approvals only via the protocol.
- Keep files 200–400 lines (800 max), functions < 50 lines, immutable value types, explicit error handling, validate all external input (the CLIs' output is untrusted: bounded line sizes, tolerant decoding).
- TDD: every behaviour starts as a failing test. Each task ends with `swift test --filter <its suites>` and `scripts/check.sh` green in its worktree.
- Fail safe: no error path sends an allow. Outbound protocol messages are built only from the closed enums `ClaudeOutbound` and `CodexMethod` (spec §7.2).
- No `print`, `debugPrint`, `dump`, `NSLog` or to-do markers in `Sources/` (the gate greps for them).
- Commit style `<type>: <description>`; one commit per green step group; nothing is pushed.
- Each task: code review and security review before merge. CRITICAL and HIGH block.
- **Feel (spec §8a) is a requirement, not polish.** No UI task is done until its budget assertions pass. Nothing on a budgeted path may wait on the host, sleep, poll, or run synchronous work on the main actor that grows with conversation length. Budgets live in `FeelBudget`; wall-clock assertions multiply by `FeelBudget.headroom` (5 in the gate, 1 with `OCTOPOD_PERF_STRICT=1`), and every budget also has a deterministic count assertion (R19).
- **Reliability (spec §6a, §7a) is a requirement.** A session, a running turn and an open approval survive an app quit, crash and update. Nothing the user sent or decided is lost or applied twice; nothing the agent wrote is lost or shown twice. Every such claim has a test that kills or disconnects something.
- **Remote first.** Every budget is asserted for the MacBook path too (spec §8a.1): local interactions never touch the link, and link-bound ones are tested over `DegradedLink` (150 ms RTT, 1% loss).
- The broker is protocol-agnostic: no file under `Sources/MCHost/Broker/` may import or name a driver type or parse an agent line beyond the prefix test.
- **Replace in place:** a task that replaces a `HostEngine` extension or a view deletes the old file and its tests in the same change. Tasks D1–D3 remove what nothing references any more.
- **File ownership:** a task edits only the files it lists. Shared files have one owner at a time: `HostEngine.swift`, `Migrations.swift`, `Store*.swift` → I1; `HostRuntime.swift` → I1, then I6, then D2; `Messages.swift`, `Models.swift`, `Timeline.swift` → F1 (after it merges, N2 adds one case to `Messages.swift`); `Package.swift` → B2, then D2.

## Review Focus

1. **An allow that nobody gave.** Decode failure, store failure, unknown request id, a cancelled prompt answered late, a `permission_suggestions` entry with a settings-file destination, a Codex amendment decision. None may produce an allow or a persistent rule. Owners: F5, C3, X3, I2.
2. **Two drivers on one conversation.** Open in terminal while a turn runs; Return while the TUI still runs; a crashed host's orphan still alive at relaunch; double-click on Resume. Owners: I1, I4.
3. **Hostile CLI output.** A 100 MB line, a line that never ends, invalid UTF-8, 10 000 lines per second, deeply nested JSON, an item id reused with another type, ANSI and RTL text in every string. Owners: F2, F4, C2, X2.
4. **Global config writes.** Any Codex request with `workspace-write` in an untrusted folder; any banned method (spec §7.2); any test or probe that could reach the real home. Owners: X1, X3, P0, F3.
5. **API-key billing.** `apiKeySource != "none"`, a Codex account that is not `chatgpt`, an inherited `ANTHROPIC_API_KEY`. The session must stop before a turn. Owners: F2, C3, X3.
6. **Orphan kill by mistake.** Pid reuse after a reboot; a pgid that now belongs to another program. Owner: I1.
7. **Parity.** Every row of spec §9 has an owner task below and is walked in Z2.
8. **Feel.** Focus lost after a transient closes; an approval stealing focus mid-word; `a` falling back to a plain allow; Esc interrupting while a palette is open; a scroll that pulls a reading user down; a keystroke that reaches the host; work per delta that grows with history. Owners: U6–U10, F4.
9. **Durability.** A host killed between "decided" and "written"; a write retried after a reconnect; a replay that re-fires pushes; a restore that re-sends `initialize`; two hosts on one broker; a journal that drops essential records to make room; a broker that delivers what it could not journal; a peer of another uid; a `meta.json` or journal crafted to escape the data folder. Owners: B1–B3, C5, X5, I6.
10. **The link.** A row lost or doubled across a drop; a message or decision applied twice after a resend; a queue that grows on a slow client; a local interaction that waits for the Studio. Owners: N1, N2.

## Execution order and parallelism

```
P0 probes ──────────────────────────────────────────────────────────────┐ (informs R2, R3, R5, risk 3; blocks nothing)
F1 contracts + wire
 ├─► F2 transport ─┐
 ├─► F3 fixtures ──┤
 ├─► F4 timeline ──┤
 ├─► F5 approvals ─┤
 ├─► BROKER TRACK  B1 ─► B2 (needs F2) ; B1 ─► B3 (round-trip step needs B2)
 ├─► CLAUDE TRACK  C1 ─► C2 ─► C3 ─► C4 ; C3,B1 ─► C5          (C3 needs F3)
 ├─► CODEX TRACK   X1 ─► X2 ─► X3 ─► X4 ; X3,B1 ─► X5          (X3 needs F3)
 └─► UI TRACK      U1 ─► U2 ─► U3 ─► U7 ; U1 ─► U5 ─► U8 ; U4      (needs only F1)
                   U2,U3,U4,U5 ─► U6 ;  U6,U8 ─► U9 ;  U6,U7,U9,I3 ─► U10

F2,F4,F5,C3,X3 ─────────► I1 ─► I2, I4, I5 (parallel) ; I3 (also needs C4, X4, I2)
I1,I2,B2,B3,C5,X5 ──────► I6 durable sessions
I3,U7,U8 ─► N1 link ─► N2 remote efficiency (also I1) ;  I6 ─► N3 failures
I2–I6, N2 ─► D1 ∥ D3 (U1–U10, N1) ─► D2 ─► Z1 ∥ N4 soak + acceptance ─► Z2
```


- After F1 merges, **ten tasks can run at once** in separate worktrees: P0, F2, F3, F4, F5, B1, C1, X1, U1 and U4. C2 and X2 start as soon as C1 and X1 land.
- The Claude track owns `Sources/MCHost/Agents/Claude/Stream/**`; the Codex track owns `Sources/MCHost/Agents/Codex/AppServer/**`; the UI track owns `Sources/MCUI/**` (its tasks that share a file are sequenced: `ComposerEditor.swift` U2 → U3 → U7; `ConversationList.swift` U1 → U5 → U8; `AppModel+Intents.swift` U4 → U6; `SessionView.swift` U5 → U6 → U9); foundation owns `Sources/MCHost/Drive/**`; the broker track owns `Sources/MCHost/Broker/**`, `Sources/octopod-agentd/**` and one new file, `Drive/ReplayingTransport.swift`. No two parallel tasks share a file.
- Merge order within a wave is numeric. Each worktree is removed right after its merge.
- The dev app is relaunched once, after Z2.

| Task | Depends on | Parallel with |
|---|---|---|
| P0 | — | everything |
| F1 | — | P0 |
| F2, F3, F4, F5 | F1 | each other, C1, X1, U1, U4 |
| B1 journal, wire, replay contract | F1 | F2–F5, C1, X1, U1, U4 |
| B2 broker daemon | B1, F2 | B3, agent tracks, UI track |
| B3 broker transport, launcher, scanner | B1 (last step: B2) | B2, agent tracks, UI track |
| C1 → C2 → C3 → C4 | F1 (C3: F3) | Codex track, UI track, F2–F5 |
| C5 Claude restore | C3, B1 | C4, X5 |
| X5 Codex restore | X3, B1 | X4, C5 |
| X1 → X2 → X3 → X4 | F1 (X3: F3) | Claude track, UI track, F2–F5 |
| U1 → U2 → U3; U1 → U5; U4 | F1 | both agent tracks; U2/U3 ∥ U5 ∥ U4 |
| U6 keyboard and focus | U2, U3, U4, U5 | U7, U8 |
| U7 composer speed | U3 | U5, U6, U8 |
| U8 streaming performance | U5 | U6, U7 |
| U9 motion | U6, U8 | U7 |
| U10 loops and latency | U6, U7, U9, I3 | D1 |
| I1 | F2, F4, F5, C3, X3 | U*, C4, X4 |
| I2, I4, I5 | I1 | each other |
| I3 | I1, I2, C4, X4 | I4, I5 |
| I6 durable sessions | I1, I2, B2, B3, C5, X5 | I3, I4, I5 |
| N1 link resync | I3, U7, U8 | I6, N3 |
| N2 remote efficiency | I1, U7, U8, N1 | I6, N3 |
| N3 visible failures | I6 | N1, N2 |
| D1, D3 | D1: I2–I6, N2; D3: U1–U10, N1, I3 | each other |
| N4 soak and acceptance | I6, N1–N3, D2, D3 | Z1 |
| D2 | D1 | — |
| Z1 | D2, D3 | N4 |
| Z2 | Z1, N4 | — |

---

### Task P0: Probes (no product code) — parallel with everything

Proves the spec's **[V]** facts. **Needs the user's go-ahead before it runs**, because it starts real CLI processes. It runs no model turn and never uses the real `~/.codex` for a thread.

**Files:**
- Create: `docs/research/2026-11-29-structured-sessions/probes.md`
- Create: `scripts/probe-codex-trust.sh`, `scripts/probe-claude-init.sh` (both refuse to run without `OCTOPOD_PROBE=1`)

- [ ] **Step 1 (Codex trust, spec §7.3).** `probe-codex-trust.sh` makes a temp dir, sets `CODEX_HOME=<temp>/home` (empty, 0700, no `auth.json`) **for the probe process only**, creates `<temp>/ws` with `git init`, and drives `codex app-server --disable hooks` with four scripted cases, each in a fresh home: (a) `thread/start {sandbox:"read-only"}`; (b) `thread/start {sandbox:"workspace-write"}`; (c) (a) then `thread/settings/update {sandboxPolicy:{type:"workspaceWrite"}}`; (d) (b) with `config:{"projects.\"<ws>\".trust_level":"untrusted"}`. After each it prints whether `<home>/config.toml` exists and contains `trust_level`. It asserts before and after that the md5 of the real `~/.codex/config.toml` is unchanged and aborts loudly otherwise. If `thread/start` needs a login, record "inconclusive without credentials" and stop: do not copy credentials.
- [ ] **Step 2 (Codex history and trust read).** In the same isolated home: does `thread/read` / `thread/turns/list` answer for a thread that is not loaded? Does `config/read {cwd}` return a `projects` table?
- [ ] **Step 3 (Claude, no turn).** `probe-claude-init.sh` runs the spec §4.2 launch line in a temp folder with `CLAUDE*`/`ANTHROPIC*` stripped, sends only `initialize` (and, where noted, one control request), then closes stdin. Cases: `--permission-mode default` vs `manual` (which starts; what `current_permission_mode` says); `--permission-mode bypassPermissions` with and without `--allow-dangerously-skip-permissions`; `set_permission_mode bypassPermissions` on a session launched without the flag; `apply_flag_settings {"effortLevel":"low"}` (success or error); whether `--resume-session-at` is accepted with `--fork-session` (`claude --help` does not list it); `claude auth login --help`.
- [ ] **Step 3a (detached survival, spec risk 3; no agent, no model).** `scripts/probe-detach.sh` (also behind `OCTOPOD_PROBE=1`) builds a ten-line helper that re-spawns itself with `POSIX_SPAWN_SETSID` and then writes a heartbeat file every second in a temp folder. Start it from (a) a plain shell child that exits, (b) a child that is `kill -9`ed, (c) a throwaway `.app` bundle that is then moved aside and replaced, as Sparkle does, (d) a process started by a `launchctl`-loaded LaunchAgent plist in the temp folder (as `RelaunchAgent` starts the app) which then exits. In each case the heartbeat must continue for 30 s after the parent is gone. Record the result; if (c) or (d) fails, record whether `launchctl bootstrap gui/$UID` with a transient plist keeps it alive (the fallback of risk 3). Remove everything it loaded.
- [ ] **Step 4.** Write `probes.md`: one table row per case with the exact request, the exact reply and the conclusion for R2, R3, R4, R5 and risk 7. If a conclusion differs from the spec's shipped fallback, add a "Spec change" section and flag it to the user; do not edit product code here.
- [ ] **Step 5.** Commit: `docs: record structured-session probes`.

---

### Task F1: Contracts and wire types — first, alone

**Files:**
- Create: `Sources/MCHost/Drive/AgentSession.swift`, `AgentEvent.swift`, `AgentApproval.swift`, `AgentCommand.swift`, `AgentLaunchSpec.swift`, `AgentTransport.swift`, `AgentRuntime.swift`
- Create: `Sources/MCProtocol/AgentCatalog.swift`, `Sources/MCProtocol/SessionCommands.swift`
- Modify: `Sources/MCProtocol/Models.swift`, `Messages.swift`, `Timeline.swift`, `HostFeature.swift`, `Questions.swift`
- Test: `Tests/MCProtocolTests/StructuredWireTests.swift`, `Tests/MCHostTests/Drive/DriveContractTests.swift`

**Interfaces — Produces (exact):**

```swift
// MCHost/Drive/AgentTransport.swift
public struct ProcessIdentity: Sendable, Equatable, Codable { public let pid: Int32; public let pgid: Int32; public let startedAt: Date }
public struct AgentExit: Sendable, Equatable {
    public enum Reason: String, Sendable { case requested, endOfStream, crashed }
    public let status: Int32?; public let signal: Int32?; public let reason: Reason; public let stderrTail: String
}
public enum TransportEvent: Sendable, Equatable { case line(Data), oversizedLine(bytes: Int), exited(AgentExit) }
public enum TransportFailure: Error, Equatable, Sendable { case notExecutable(String), spawnFailed(errno: Int32), notRunning, writeFailed(errno: Int32), lineTooLong(bytes: Int) }
public struct TransportSpec: Sendable, Equatable {
    public let executable: URL; public let arguments: [String]; public let environment: [String: String]; public let workingDirectory: URL
}
public protocol AgentTransport: Sendable {
    func start() throws(TransportFailure) -> AsyncStream<TransportEvent>
    func write(_ line: Data) async throws(TransportFailure)
    func closeInput() async
    func stop(grace: Duration) async -> AgentExit
    func identity() async -> ProcessIdentity?
}

// MCHost/Drive/AgentLaunchSpec.swift
public struct AgentLaunchSpec: Sendable, Equatable {
    public enum Conversation: Sendable, Equatable { case new(id: String), resume(id: String), fork(id: String, at: String?) }
    public let sessionId: String; public let agent: AgentKind; public let executable: URL
    public let workingDirectory: URL; public let conversation: Conversation
    public let mode: PermissionMode; public let model: String?; public let effort: String?
    public let extraDirectories: [String]; public let folderTrusted: Bool; public let environment: [String: String]
}
public enum AgentFailure: Error, Equatable, Sendable {
    case notRunning, launchFailed(String), handshakeFailed(String), timedOut(String), refused(String)
    case unsupported(String), apiKeyInUse, versionUnsupported(found: String, supported: String)
    public var message: String { get }   // user-facing, no agent text
}

// MCHost/Drive/AgentApproval.swift
public struct AgentRequestID: Hashable, Sendable { public let raw: String }
public struct ApprovalRequest: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case tool(name: String, input: JSONValue)
        case question(QuestionPrompt?, raw: JSONValue)
        case plan(text: String, raw: JSONValue)
        case elicitation(server: String, message: String, form: FormPrompt?, url: String?)
    }
    public let id: AgentRequestID; public let kind: Kind; public let toolUseId: String?
    public let cwd: String?; public let offersSessionScope: Bool; public let alwaysEscalate: Bool; public let readable: Bool
}
public enum ApprovalAnswer: Sendable, Equatable {
    case allow(scope: DecisionScope, switchMode: PermissionMode?)
    case deny(message: String?)
    case answers([QuestionAnswer]), skipQuestion
    case form(accepted: Bool, values: [String: JSONValue])
}

// MCHost/Drive/AgentEvent.swift
public struct AgentReady: Sendable, Equatable { public let conversationId: String; public let model: String?; public let mode: PermissionMode; public let cliVersion: String?; public let subscription: String? }
public struct TurnEnd: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable { case completed, interrupted, failed(FailureKind, String) }
    public enum FailureKind: String, Sendable { case auth, usageLimit, context, other }
    public let outcome: Outcome; public let startedByAgent: Bool
}
public struct SessionMetrics: Sendable, Equatable { public let model: String?; public let contextUsedPercent: Double?; public let costUSD: Double? }
public struct AgentLimits: Sendable, Equatable { public let windows: [UsageWindow]; public let rejected: Bool; public let observedAt: Date }
public enum AgentNotice: Sendable, Equatable { case authRequired, compacting, compacted(String?), modelRerouted(String), warning(String), oversizedLine(Int) }
public enum AgentEvent: Sendable, Equatable {
    case ready(AgentReady), catalog(SessionCatalog)
    case turnStarted(id: String?), turnEnded(TurnEnd)
    case item(TimelineItem), textDelta(itemId: String, text: String)
    case approval(ApprovalRequest), approvalCancelled(AgentRequestID)
    case inputState(clientId: UUID, InputState)
    case metrics(SessionMetrics), limits(AgentLimits)
    case background([BackgroundTaskInfo]), mcp([McpServerInfo])
    case notice(AgentNotice), exited(AgentExit)
}

// MCHost/Drive/AgentSession.swift
public struct AgentInput: Sendable, Equatable { public let clientId: UUID; public let text: String; public let mentions: [Mention]; public let queueForNextTurn: Bool }
public enum SendReceipt: Sendable, Equatable { case startedTurn, injected, queued }
public enum SessionSettingsChange: Sendable, Equatable { case model(String), effort(String), mode(PermissionMode), thinkingTokens(Int?) }
public protocol AgentSession: Sendable {
    nonisolated var events: AsyncStream<AgentEvent> { get }
    func start() async throws(AgentFailure)
    func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt
    func cancelInput(_ clientId: UUID) async throws(AgentFailure)
    func interrupt() async throws(AgentFailure)
    func answer(_ id: AgentRequestID, with answer: ApprovalAnswer) async throws(AgentFailure)
    func apply(_ change: SessionSettingsChange) async throws(AgentFailure)
    func perform(_ command: SessionCommand) async throws(AgentFailure) -> CommandOutput
    func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch]
    func history() async throws(AgentFailure) -> [TimelineItem]
    func stop() async -> AgentExit
}

// MCHost/Drive/AgentRuntime.swift
public struct AgentRuntime: Sendable {
    public var makeTransport: @Sendable (TransportSpec) -> any AgentTransport
    public var makeSession: @Sendable (AgentLaunchSpec, _ makeTransport: @escaping @Sendable (TransportSpec) -> any AgentTransport) -> (any AgentSession)?
    public var clock: @Sendable () -> Date
}
```

```swift
// MCProtocol (wire). All new fields optional on decode; unknown enum values decode to a neutral case.
public enum PermissionMode: String { case rules, acceptEdits, plan, bypass }           // unknown → .rules
public enum SessionDrive: String, Codable, Sendable { case structured, terminal }      // unknown → .structured
public enum SessionRestriction: String, Codable, Sendable { case untrustedFolder }
// SessionInfo gains: drive: SessionDrive?, restriction: SessionRestriction?  (+ with(drive:), with(restriction:))
public enum DecisionScope: String, Codable, Sendable { case once, session }
// DecisionRecord gains: plan: String?, form: FormPrompt?, offersSessionScope: Bool (default false)
// QuestionItem gains: secret: Bool (default false), id: String? (Codex question id)
// TimelineItem.Kind gains: case notice(text: String);  ToolCall gains: parentToolUseId: String?, userModified: Bool?

public struct FormPrompt: Codable, Sendable, Hashable { public let message: String; public let fields: [FormField]; public let url: String? }
public struct FormField: Codable, Sendable, Hashable { public enum Kind: Codable, Sendable, Hashable { case text, number, boolean, choice([String]) }
    public let key: String; public let label: String; public let kind: Kind; public let required: Bool }

// AgentCatalog.swift
public struct AgentCommandInfo: Codable, Sendable, Hashable, Identifiable {
    public enum Source: String, Codable, Sendable { case octopod, builtin, custom, skill, unknown }
    public enum Surface: String, Codable, Sendable { case model, effort, mode, resume, rename, help, plan, endSession, unknown }
    /// native: a `SessionCommand` the host runs. ui: a surface the client already has. passthrough: sent as typed.
    public enum Route: Codable, Sendable, Hashable { case native(SessionCommand.Name), ui(Surface), passthrough, terminal(reason: String) }
    public let name: String; public let summary: String; public let argumentHint: String?; public let aliases: [String]
    public let source: Source; public let route: Route; public let changesUserConfig: Bool
    public var id: String { name }
}
public struct McpServerInfo: Codable, Sendable, Hashable, Identifiable {
    public enum State: String, Codable, Sendable { case connected, pending, failed, needsAuth, disabled, unknown }
    public let name: String; public let state: State; public let toolCount: Int?; public var id: String { name }
}
public struct SessionCatalog: Codable, Sendable, Hashable {
    public let sessionId: String; public let commands: [AgentCommandInfo]; public let agents: [String]
    public let models: [AgentModelOption]; public let modes: [PermissionMode]; public let mcp: [McpServerInfo]
}
public struct Mention: Codable, Sendable, Hashable { public enum Kind: String, Codable, Sendable { case file, image, agent, skill, app }
    public let kind: Kind; public let name: String; public let path: String? }
public struct FileMatch: Codable, Sendable, Hashable { public let path: String; public let isDirectory: Bool }
public enum InputState: String, Codable, Sendable { case queued, delivered, dropped }      // unknown → .queued

// SessionCommands.swift
public enum SessionCommand: Codable, Sendable, Hashable {
    public enum Name: String, Codable, Sendable, CaseIterable {
        case compact, newConversation, review, rewindFiles, rewindConversation, fork, mcpList, mcpReconnect, mcpToggle, mcpLogin
        case context, usage, status, permissionRules, hooks, memoryFiles, stopTask, taskOutput, reloadPlugins, reloadSkills
        case addDirectory, export, goal, memoryMode, queueList, queueDelete, cleanBackground
    }
    case compact(instructions: String?), newConversation, review(ReviewTarget), rewindFiles(itemId: String, dryRun: Bool)
    case rewindConversation(itemId: String), fork(itemId: String?), mcpList, mcpReconnect(server: String)
    case mcpToggle(server: String, enabled: Bool), mcpLogin(server: String), context, usage, status, permissionRules, hooks
    case memoryFiles, stopTask(id: String), taskOutput(id: String), reloadPlugins, reloadSkills, addDirectory(path: String)
    case export, goal(String?), memoryMode(Bool), queueList, queueDelete(id: String), cleanBackground
    public var name: Name { get }
}
public enum ReviewTarget: Codable, Sendable, Hashable { case uncommitted, baseBranch(String), commit(String), custom(String) }
public enum CommandOutput: Codable, Sendable, Hashable {
    case done, text(String), table(title: String, rows: [[String]]), mcp([McpServerInfo])
    case rewindPreview(files: [String], added: Int, removed: Int), openURL(String), forked(conversationId: String), unknown
}

// Messages.swift
// ClientMessage adds:
case runCommand(sessionId: String, command: SessionCommand, proof: PresenceProof? = nil)
case setSessionMode(sessionId: String, mode: PermissionMode, proof: PresenceProof? = nil)
case searchFiles(sessionId: String, query: String, requestId: UUID)
case openInTerminal(sessionId: String, interrupt: Bool, proof: PresenceProof? = nil)
case returnFromTerminal(sessionId: String)
case cancelInput(sessionId: String, clientId: UUID)
// ClientMessage changes: sendText(sessionId:text:clientId: UUID? = nil, mentions: [Mention]? = nil, queue: Bool? = nil)
//                        decide(id:verdict:message:proof:scope: DecisionScope? = nil, form: [String: JSONValue]? = nil, switchMode: PermissionMode? = nil)
// ServerMessage adds:
case sessionCatalog(SessionCatalog)
case fileMatches(sessionId: String, requestId: UUID, items: [FileMatch])
case commandOutput(sessionId: String, command: SessionCommand.Name, output: CommandOutput)
case inputState(sessionId: String, clientId: UUID, state: InputState)
// ProtocolVersion.current = 3; HostFeature adds .structuredSessions
```

`InputState` is a wire type that `AgentEvent` reuses. Nothing is removed from the wire in this task (D2 and D3 remove).

- [ ] **Step 1: failing wire tests** (`StructuredWireTests`):

```swift
@Test func planModeRoundTripsAndUnknownModeAsks() throws {
    #expect(try decode(PermissionMode.self, "\"plan\"") == .plan)
    #expect(try decode(PermissionMode.self, "\"future\"") == .rules)
}
@Test func sessionInfoFromAnOlderHostHasNoDrive() throws {
    let old = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":0,"task":null}"#
    let info = try decode(SessionInfo.self, old)
    #expect(info.drive == nil); #expect(info.restriction == nil)
}
@Test func noticeItemsRoundTripAndOlderKindsStillDecode() throws {
    let item = TimelineItem(id: "n1", at: .init(timeIntervalSince1970: 1), kind: .notice(text: "Interrupted"))
    #expect(try roundTrip(item) == item)
    #expect(try decode(TimelineItem.Kind.self, #"{"kind":"hologram"}"#) == .unknown)
}
@Test func sendTextWithoutTheNewFieldsDecodes() throws {
    let message = try decode(ClientMessage.self, #"{"sendText":{"sessionId":"s","text":"hi"}}"#)
    #expect(message == .sendText(sessionId: "s", text: "hi", clientId: nil, mentions: nil, queue: nil))
}
@Test func everySessionCommandHasItsName() {
    #expect(SessionCommand.compact(instructions: nil).name == .compact)
    #expect(SessionCommand.rewindFiles(itemId: "u1", dryRun: true).name == .rewindFiles)
    #expect(Set(SessionCommand.allSamples.map(\.name)) == Set(SessionCommand.Name.allCases))
}
@Test func commandRoutesRoundTrip() throws {
    let info = AgentCommandInfo(name: "doctor", summary: "s", argumentHint: nil, aliases: [], source: .builtin,
                                route: .terminal(reason: "interactive"), changesUserConfig: false)
    #expect(try roundTrip(info) == info)
}
```

- [ ] **Step 2:** run `swift test --filter StructuredWireTests`; expect failures (missing types).
- [ ] **Step 3:** implement the wire types; each new optional field decodes with `decodeIfPresent` / `try?` in the existing hand-written `init(from:)`s, following the file's own comments.
- [ ] **Step 4: contract tests** (`DriveContractTests`): `AgentFailure.message` for every case contains no interpolated agent text (`#expect(AgentFailure.launchFailed("\u{1B}[31mX").message == "The agent could not be started.")`); `AgentExit`, `ApprovalRequest`, `AgentLaunchSpec` are `Equatable` value types (construct, compare).
- [ ] **Step 5:** `swift test --filter "StructuredWireTests|DriveContractTests"` passes; `scripts/check.sh` passes (existing switch statements over `ClientMessage`, `ServerMessage`, `PermissionMode` and `TimelineItem.Kind` get a case each: the engine answers the new client messages with `.error("not available")` until I-tasks; views draw `.notice` as nothing until U1).
- [ ] **Step 6:** Commit: `feat: structured-session contracts and wire types`.

---

### Task F2: Subprocess transport — parallel after F1

**Files:**
- Create: `Sources/MCHost/Drive/Transport/SubprocessTransport.swift`, `BoundedLineReader.swift`, `LineQueue.swift`, `AgentEnvironment.swift`, `Spawn.swift`
- Test: `Tests/MCHostTests/Drive/SubprocessTransportTests.swift`, `BoundedLineReaderTests.swift`, `AgentEnvironmentTests.swift`

**Interfaces — Consumes:** F1 `AgentTransport`, `TransportSpec`, `TransportEvent`, `AgentExit`, `ProcessIdentity`.
**Produces:**

```swift
public final class SubprocessTransport: AgentTransport {
    public struct Limits: Sendable, Equatable {
        public var maxLineBytes = 8 << 20; public var maxQueuedLines = 1_024; public var maxQueuedBytes = 32 << 20; public var stderrTailBytes = 16 << 10
    }
    public init(_ spec: TransportSpec, limits: Limits = .init(), clock: @escaping @Sendable () -> Date = Date.init)
}
struct BoundedLineReader { init(maxLineBytes: Int); mutating func feed(_ bytes: UnsafeRawBufferPointer, _ emit: (TransportEvent) -> Void) }
public enum AgentEnvironment {
    public static let strippedPrefixes = ["CLAUDE", "ANTHROPIC", "MC_"]
    public static let strippedNames: Set<String> = ["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_HOME"]
    public static func scrubbed(_ base: [String: String], path: String?) -> [String: String]
}
enum Spawn { static func process(_ spec: TransportSpec) throws(TransportFailure) -> (pid: Int32, stdin: Int32, stdout: Int32, stderr: Int32) }
```

`Spawn.process` uses `posix_spawn` with `POSIX_SPAWN_SETPGROUP` (pgroup 0) and `POSIX_SPAWN_CLOEXEC_DEFAULT`, `posix_spawn_file_actions_adddup2` for 0/1/2 and `addchdir`. Never a shell.

- [ ] **Step 1: failing tests.** Fakes are `/bin/sh` scripts written into a temp dir by the test (`#!/bin/sh` + body, 0700).

```swift
@Test func linesArriveInOrderAndTheExitIsLast() async throws {
    let events = try await run(script: "printf 'a\\nb\\n'; exit 3")
    #expect(events == [.line(Data("a".utf8)), .line(Data("b".utf8)),
                       .exited(AgentExit(status: 3, signal: nil, reason: .endOfStream, stderrTail: ""))])
}
@Test func anOverlongLineIsDroppedAndTheStreamGoesOn() async throws {
    let events = try await run(script: "head -c 5000 /dev/zero | tr '\\0' 'x'; printf '\\nok\\n'", limits: .init(maxLineBytes: 1_024))
    #expect(events.prefix(2) == [.oversizedLine(bytes: 5_000), .line(Data("ok".utf8))])
}
@Test func stopKillsTheWholeProcessGroup() async throws {
    // The script starts `sleep 300 &`, prints the child's pid, then waits on stdin.
    let (transport, childPid) = try await startPrintingChildPid()
    let exit = await transport.stop(grace: .milliseconds(200))
    #expect(exit.reason == .requested)
    #expect(kill(childPid, 0) == -1 && errno == ESRCH)
}
@Test func theChildLeadsItsOwnGroupAndInheritsNoDescriptors() async throws {
    let identity = try #require(await transport.identity())
    #expect(identity.pgid == identity.pid); #expect(identity.pgid != getpgrp())
    #expect(try await lines(of: "ls /dev/fd | wc -l").first == "4")   // 0,1,2 and ls's own directory fd
}
@Test func writesReachStdinAndClosingInputEndsACat() async throws { /* write "x\n" → .line("x"); closeInput → exited status 0 */ }
@Test func aSlowReaderPushesBackInsteadOfBuffering() async throws { /* maxQueuedLines 2; script prints 10 000 lines; after 200 ms, queued ≤ 2 */ }
@Test func scrubbingRemovesKeysAndKeepsTheRest() {
    let env = AgentEnvironment.scrubbed(["ANTHROPIC_API_KEY": "k", "CLAUDECODE": "1", "CODEX_HOME": "/x", "MC_SESSION_ID": "s",
                                         "OPENAI_API_KEY": "k", "HOME": "/h", "PATH": "/old"], path: "/new")
    #expect(env == ["HOME": "/h", "PATH": "/new"])
}
```

Also: a non-executable path throws `.notExecutable`; `write` after exit throws `.notRunning`; invalid UTF-8 bytes pass through as `Data` untouched; stderr over the tail limit keeps the last 16 KiB; `stop` on an already-exited process returns the recorded exit.

- [ ] **Step 2:** `swift test --filter "SubprocessTransport|BoundedLineReader|AgentEnvironment"`: fails. **Step 3:** implement. **Step 4:** passes, then `scripts/check.sh`.
- [ ] **Step 5:** Commit: `feat: subprocess transport with process groups and bounded lines`.

---

### Task F3: Fixtures and the scripted transport — parallel after F1

**Files:**
- Create: `Tests/MCHostTests/Support/Drive/ScriptedTransport.swift`, `AgentScript.swift`, `ScriptedRuntime.swift`, `HomeGuard.swift`
- Create: `Tests/MCHostTests/Fixtures/agentscript/README.md`, `claude/handshake.agentscript`, `codex/handshake.agentscript`
- Create: `scripts/fake-agent.py` (replays the same format as a real executable; used by `scripts/e2e.sh` in Z1)
- Test: `Tests/MCHostTests/Drive/AgentScriptTests.swift`

**The fixture format (`.agentscript`, JSON Lines, one step per line):**

```jsonl
{"comment":"Claude handshake, recorded 2.1.332, trimmed"}
{"expect":{"type":"control_request","request":{"subtype":"initialize"}},"capture":{"rid":"request_id"}}
{"send":{"type":"control_response","response":{"subtype":"success","request_id":"${rid}","response":{"commands":[],"models":[]}}}}
{"send":{"type":"system","subtype":"init","session_id":"${SESSION}","apiKeySource":"none"},"delayMs":0}
{"expectAny":true}
{"exit":0}
```

- `expect`: the next line the client writes must contain the pattern (every key in the pattern equal, recursively; `"*"` matches anything). A mismatch fails the test with both lines printed.
- `capture`: binds dotted paths of that client line to names; `${name}` is substituted in later `send`s. `${SESSION}`, `${CWD}` are predefined by the test.
- `send`: one line to the client. `sendRaw`: a string sent as is (for malformed input). `delayMs` is virtual time in `ScriptedTransport`.
- `expectAny`: consume one client line without checking. `exit` / `signal`: end the process.
- Lines are recorded from the spikes' logs and **trimmed and redacted** (no email, organisation, paths under the real home, tokens); the README states the rule and how to record.

**Produces:**

```swift
struct AgentScript { init(fixture name: String, variables: [String: String] = [:]) throws; init(steps: [Step]) }
final class ScriptedTransport: AgentTransport {
    init(_ script: AgentScript)
    var written: [JSONValue] { get }            // every client line, decoded
    var unmetExpectations: [String] { get }     // empty when the script ran to its end
    private(set) var stopCalls: Int
}
struct ScriptedRuntime { static func runtime(scripts: [String: AgentScript], clock: @escaping @Sendable () -> Date) -> (AgentRuntime, Recorder) }
enum HomeGuard { static func assertIsolated(_ spec: TransportSpec, file: StaticString = #filePath, line: UInt = #line) }
```

`HomeGuard.assertIsolated` fails when `executable`, `workingDirectory` or any environment value lies under the real `NSHomeDirectory()` + `/.claude`, `/.codex` or `/Library/Application Support/Octopod`; `ScriptedRuntime` calls it for every spec.

- [ ] **Step 1: failing tests:** a script with `expect` + `capture` + `send` substitutes `${rid}`; a mismatching client line produces `unmetExpectations == ["step 2: expected {…} got {…}"]`; `sendRaw` delivers bytes unchanged; `exit` yields `.exited` last; `HomeGuard` trips on `~/.codex` (asserted through `withKnownIssue`).
- [ ] **Step 2–4:** fail, implement, pass. `python3 scripts/fake-agent.py --self-test` replays `claude/handshake.agentscript` against itself and exits 0.
- [ ] **Step 5:** Commit: `test: agentscript fixtures and scripted transport`.

---

### Task F4: Live timeline and session reducer — parallel after F1

**Files:**
- Create: `Sources/MCHost/Drive/LiveTimeline.swift`, `SessionReducer.swift`
- Modify: `Sources/MCHost/Timeline/TimelineService.swift` (add the push API only; the tail loop stays until D1)
- Test: `Tests/MCHostTests/Drive/LiveTimelineTests.swift`, `SessionReducerTests.swift`, `Tests/MCHostTests/TimelineServicePushTests.swift`

**Produces:**

```swift
struct LiveTimeline {                                   // pure value; the service owns one per session
    static let flushInterval: TimeInterval = 0.05         // spec §8a: the first delta of an item is not held back
    static let maxTextBytes = 256 << 10                 // a streamed message is cut here with an ellipsis
    mutating func apply(_ event: AgentEvent, at now: Date) -> [TimelineItem]     // items ready to store now
    mutating func flush(at now: Date) -> [TimelineItem]                          // coalesced deltas that are due
    mutating func closeOpenItems(reason: String, at now: Date) -> [TimelineItem] // running → failed + one notice
}
struct SessionDelta: Equatable, Sendable {
    var status: SessionStatus?; var metrics: SessionMetrics?; var conversationId: String?; var mode: PermissionMode?
    var background: [BackgroundTaskInfo]??; var needsLogin: Bool?; var finishedTurn: Bool
}
enum SessionReducer { static func reduce(_ event: AgentEvent, session: SessionInfo, hasPendingDecision: Bool) -> SessionDelta }
extension TimelineService {
    public func ingest(sessionId: String, items: [TimelineItem], reset: Bool)
    public func seed(sessionId: String, history: [TimelineItem])
}
```

- [ ] **Step 1: failing tests:**

```swift
@Test func deltasCoalesceIntoOneGrowingItem() {
    var live = LiveTimeline()
    #expect(live.apply(.textDelta(itemId: "m1", text: "Hel"), at: t0) == [TimelineItem(id: "m1", at: t0, kind: .assistantText(text: "Hel"))])   // first token: at once
    #expect(live.apply(.textDelta(itemId: "m1", text: "l"), at: t0 + 0.01).isEmpty)
    #expect(live.apply(.textDelta(itemId: "m1", text: "o"), at: t0 + 0.02).isEmpty)
    #expect(live.flush(at: t0 + 0.04).isEmpty)
    #expect(live.flush(at: t0 + 0.05) == [TimelineItem(id: "m1", at: t0, kind: .assistantText(text: "Hello"))])
}
@Test func theFinalItemReplacesTheStreamedOne() { /* item(m1 "Hello.") after deltas → exactly that item; flush then returns [] */ }
@Test func aDyingTurnClosesRunningToolsAndSaysSo() {
    var live = LiveTimeline()
    _ = live.apply(.item(running("t1")), at: t0)
    let closed = live.closeOpenItems(reason: "Interrupted", at: t1)
    #expect(closed.map(\.id) == ["t1", "notice-1"])              // a per-session counter: a replay rebuilds the same ids
    #expect(closed[0].toolCall?.status == .failed)
}
@Test func textIsSanitizedAndBounded() { /* ESC[31m and U+202E are gone; 300 KiB of deltas → 256 KiB + "…" */ }
@Test func aPendingDecisionKeepsTheSessionWaiting() {
    let delta = SessionReducer.reduce(.turnStarted(id: nil), session: waiting, hasPendingDecision: true)
    #expect(delta.status == nil)
}
@Test func outcomesMapToStatuses() {
    #expect(reduce(.turnEnded(.init(outcome: .completed, startedByAgent: false))).status == .idle)
    #expect(reduce(.turnEnded(.init(outcome: .failed(.auth, "x"), startedByAgent: false))).needsLogin == true)
    #expect(reduce(.exited(crashed)).status == .errored)
    #expect(reduce(.exited(requested)).status == nil)
}
```

Also: an item whose id was seen with another kind replaces it (no crash); `ingest` reaches a watcher as `timeline(items, reset: false)`; `seed` then `ingest` keeps order; the existing `TimelineStore` eviction still bounds memory (10 000 items → store count ≤ its cap).

- [ ] **Step 2–4:** fail, implement, pass, `scripts/check.sh`. **Step 5:** Commit: `feat: live timeline and session reducer`.

---

### Task F5: Approval broker — parallel after F1

**Files:**
- Create: `Sources/MCHost/Drive/ApprovalBroker.swift`, `PendingApprovals.swift`, `FormSchema.swift`
- Test: `Tests/MCHostTests/Drive/ApprovalBrokerTests.swift`, `PendingApprovalsTests.swift`, `FormSchemaTests.swift`

**Consumes:** `RuleEngine.evaluate(toolName:toolInput:projectRoot:cwd:)`, `Headline`, `QuestionPrompt`, `PhoneScope`.
**Produces:**

```swift
enum ApprovalDisposition: Equatable, Sendable {
    case answer(ApprovalAnswer, rule: String)                 // decided now; recorded in "Decided for you"
    case ask(DecisionDraft)                                   // pending for the user
}
struct DecisionDraft: Equatable, Sendable {
    let toolName: String; let headline: String; let detail: String; let detailTruncated: Bool; let ruleReason: String
    let question: QuestionPrompt?; let plan: String?; let form: FormPrompt?; let offersSessionScope: Bool; let denyOnly: Bool
}
enum ApprovalBroker {
    static let bypassRule = "bypass-mode"
    static func dispose(_ request: ApprovalRequest, session: SessionInfo, checkout: URL, rules: RuleEngine) -> ApprovalDisposition
    static func answer(for record: DecisionRecord, request: ApprovalRequest, scope: DecisionScope?, form: [String: JSONValue]?, switchMode: PermissionMode?) -> ApprovalAnswer?
}
struct PendingApprovals {                                     // owned by HostEngine
    mutating func add(_ request: ApprovalRequest, decision: UUID, sessionId: String)
    mutating func take(decision: UUID) -> (sessionId: String, request: ApprovalRequest)?
    mutating func cancel(_ id: AgentRequestID, sessionId: String) -> UUID?
    mutating func cancelAll(sessionId: String) -> [UUID]
    func cwdInside(decision: UUID, checkout: URL) -> Bool
}
enum FormSchema { static func prompt(message: String, schema: JSONValue?, url: String?) -> FormPrompt? }   // nil: not a flat schema
```

- [ ] **Step 1: failing tests** (the exact safety properties):

```swift
@Test func anEscalatedCommandIsAskedEvenInAcceptEdits() {
    let d = dispose(.tool(name: "Bash", input: ["command": "git push --force"]), mode: .acceptEdits)
    guard case .ask(let draft) = d else { Issue.record("must ask"); return }
    #expect(draft.ruleReason == "git push"); #expect(draft.denyOnly == false)
}
@Test func aRuleAllowAnswersAtOnce() {
    #expect(dispose(.tool(name: "Read", input: ["file_path": "\(root)/a.swift"]), mode: .rules)
            == .answer(.allow(scope: .once, switchMode: nil), rule: "read inside project"))
}
@Test func codexBypassAllowsMcpToolsButNotPermissionEscalations() {
    #expect(dispose(.tool(name: "mcp__node_repl__js", input: [:]), agent: .codex, mode: .bypass)
            == .answer(.allow(scope: .once, switchMode: nil), rule: "bypass-mode"))
    guard case .ask = dispose(.tool(name: "permissions", input: [:]), agent: .codex, mode: .bypass, alwaysEscalate: true)
    else { Issue.record("must ask"); return }
}
@Test func claudeBypassStillAsksWhatClaudeAsks() { guard case .ask = dispose(.tool(name: "Write", input: protectedPath), agent: .claude, mode: .bypass) else { … } }
@Test func questionsAndPlansAreNeverTheRules() { /* .question → .ask with question set; .plan → .ask with plan == text, in every mode */ }
@Test func anUnreadableRequestIsDenyOnly() { guard case .ask(let draft) = dispose(unreadable) else { … }; #expect(draft.denyOnly) }
@Test func approvingAQuestionAnswersNothing() { #expect(ApprovalBroker.answer(for: allowedQuestionWithoutAnswers, request: q, scope: nil, form: nil, switchMode: nil) == nil) }
@Test func sessionScopeIsOnlyUsedWhenOffered() {
    #expect(answer(allowed, request: notOffering, scope: .session) == .allow(scope: .once, switchMode: nil))
    #expect(answer(allowed, request: offering, scope: .session) == .allow(scope: .session, switchMode: nil))
}
@Test func aCancelledRequestCannotBeTakenLater() { /* add; cancel(id) returns the decision; take(decision) == nil */ }
```

`FormSchema`: `{"type":"object","properties":{"name":{"type":"string"},"n":{"type":"integer"},"ok":{"type":"boolean"},"c":{"enum":["a","b"]}},"required":["name"]}` → four fields in key order with `required` set; a nested object, an array, more than 12 fields or a non-object → `nil`.

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: approval broker over the rules engine`.

---

## Broker track (files under `Sources/MCHost/Broker/` and `Sources/octopod-agentd/`; needs F1)

Spec §6a. The broker treats agent lines as opaque bytes: nothing in this track imports a driver.

### Task B1: Journal, broker wire and the replay contract — after F1 (parallel with F2–F5)

**Files:**
- Create: `Sources/MCHost/Broker/Journal.swift`, `JournalSegments.swift`, `JournalReader.swift`, `BrokerWire.swift`, `BrokerPaths.swift`, `BrokerMeta.swift`, `Sources/MCHost/Drive/ReplayingTransport.swift`
- Test: `Tests/MCHostTests/Broker/JournalTests.swift`, `JournalCompactionTests.swift`, `JournalReaderTests.swift`, `BrokerWireTests.swift`, `BrokerPathsTests.swift`

**Consumes:** F1 `AgentTransport`, `ProcessIdentity`, `AgentExit`; `LineCodec`.
**Produces:**

```swift
// Drive/ReplayingTransport.swift  (new file; nothing in F1's files changes)
public struct JournalRecord: Sendable, Equatable, Codable {
    public enum Direction: String, Sendable, Codable { case agentToHost = "in", hostToAgent = "out" }
    public let seq: Int64; public let direction: Direction; public let at: Date; public let id: UUID?; public let line: Data
}
public struct TransportReplay: Sendable, Equatable { public let records: [JournalRecord]; public let gaps: [ClosedRange<Int64>]; public let exit: AgentExit? }
public protocol ReplayingTransport: AgentTransport { func replay() async -> TransportReplay? }

// Broker/Journal.swift
public struct JournalLimits: Sendable, Equatable {
    public var segmentBytes = 4 << 20; public var essentialBytes = 64 << 20; public var ephemeralBytes = 8 << 20; public var maxLineBytes = 8 << 20
}
public enum JournalFailure: Error, Equatable, Sendable { case full, io(errno: Int32), insecureDirectory, corrupt(String) }
public struct Journal {                                       // owned by one AgentBroker
    public init(directory: URL, limits: JournalLimits, ephemeralPrefixes: [Data], files: any JournalFiles, clock: @escaping @Sendable () -> Date) throws(JournalFailure)
    public mutating func append(_ direction: JournalRecord.Direction, line: Data, id: UUID?) throws(JournalFailure) -> JournalRecord
    public mutating func pin(through seq: Int64); public mutating func checkpoint(through seq: Int64) -> [ClosedRange<Int64>]   // dropped ranges
    public func contains(writeId: UUID) -> Int64?             // the seq it was journaled at
    public func records(after seq: Int64?) throws(JournalFailure) -> (records: [JournalRecord], gaps: [ClosedRange<Int64>])
    public var lastSeq: Int64 { get }; public var essentialBytes: Int { get }
    public mutating func finish(_ exit: AgentExit) throws(JournalFailure)
}
public protocol JournalFiles: Sendable { /* create 0600, append, list, remove, read: injected so tests can make a full disk */ }
public enum JournalReader { public static func read(directory: URL, limits: JournalLimits) -> TransportReplay? }   // for a dead broker; tolerant
// Broker/BrokerWire.swift
public enum BrokerProtocol { public static let supported: ClosedRange<Int> = 1...1 }
public enum HostToBroker: Codable, Sendable, Equatable { case hello(protocols: [Int], build: String, afterSeq: Int64?), write(id: UUID, line: Data), checkpoint(seq: Int64), pin(seq: Int64), closeInput, stop(graceMs: Int), ping; case unknown }
public enum BrokerToHost: Codable, Sendable, Equatable {
    case welcome(BrokerWelcome), busy, unsupported(protocols: [Int]), record(JournalRecord), gap(from: Int64, to: Int64)
    case written(id: UUID, seq: Int64), refused(id: UUID, reason: String), degraded(reason: BrokerDegradation), recovered, exited(AgentExit, seq: Int64), pong; case unknown
}
public enum BrokerDegradation: String, Codable, Sendable { case diskFull, journalFull, unknown }
public struct BrokerWelcome: Codable, Sendable, Equatable { public let `protocol`: Int; public let build: String; public let sessionId: String; public let agent: ProcessIdentity?; public let firstSeq: Int64; public let lastSeq: Int64; public let agentRunning: Bool }
// Broker/BrokerPaths.swift, BrokerMeta.swift
public struct BrokerPaths: Sendable, Equatable {
    public init(dataRoot: URL); public static let maxSocketPath = 103
    public func folder(_ sessionId: String) throws(BrokerPathError) -> URL       // <root>/agents/<uuid>, uuid form enforced
    public func socket(_ sessionId: String) throws(BrokerPathError) -> URL       // <root>/agents/<first 12 hex>.sock, length checked
    public func installedBinary(build: String) -> URL                              // <root>/bin/octopod-agentd-<build>
}
public struct BrokerMeta: Codable, Sendable, Equatable { public let sessionId: String; public let build: String; public let `protocol`: Int; public let broker: ProcessIdentity; public let agent: ProcessIdentity?; public let agentExecutable: String; public let journalVersion: Int; public let final: Bool
    public static func read(_ url: URL, expecting sessionId: String) -> BrokerMeta? }   // ≤ 16 KiB, strict, id must match the folder
```

- [ ] **Step 1: failing tests:**

```swift
@Test func sequenceNumbersOnlyGrowAcrossSegmentsAndReopens() throws {
    var journal = try make(limits: .init(segmentBytes: 256))
    let seqs = try (0..<50).map { _ in try journal.append(.agentToHost, line: line(40), id: nil).seq }
    #expect(seqs == Array(1...50))
    var reopened = try make(sameDirectory: true)
    #expect(try reopened.append(.hostToAgent, line: line(1), id: nil).seq == 51)
}
@Test func filesAreOwnerOnly() throws { #expect(try modes(of: directory) == ["0700"] + Array(repeating: "0600", count: fileCount)) }
@Test func aGroupReadableFolderIsRefused() { #expect(throws: JournalFailure.insecureDirectory) { try make(directoryMode: 0o750) } }
@Test func replayAfterNReturnsExactlyTheRest() throws { #expect(try journal.records(after: 30).records.map(\.seq) == Array(31...50)) }
@Test func aRepeatedWriteIdIsRemembered() throws {
    let first = try journal.append(.hostToAgent, line: answer, id: writeId)
    #expect(journal.contains(writeId: writeId) == first.seq)
}
@Test func checkpointDropsWholeSegmentsButNeverThePinnedHandshake() throws {
    journal.pin(through: 4)                                    // seq 1...4: the handshake
    let dropped = journal.checkpoint(through: 40)
    let kept = try journal.records(after: nil)
    #expect(kept.records.prefix(4).map(\.seq) == [1, 2, 3, 4])
    #expect(kept.gaps == dropped); #expect(!kept.records.contains { (5...36).contains($0.seq) })   // whole segments only
    #expect(kept.records.last?.seq == 50)
}
@Test func ephemeralRecordsAreDroppedFirstAndLeaveAGap() throws {
    var journal = try make(limits: .init(ephemeralBytes: 1_024), ephemeralPrefixes: [Data(#"{"type":"stream_event""#.utf8)])
    for _ in 0..<100 { _ = try journal.append(.agentToHost, line: streamEvent(100), id: nil) }
    _ = try journal.append(.agentToHost, line: assistantMessage, id: nil)
    let all = try journal.records(after: nil)
    #expect(all.records.last?.line == assistantMessage); #expect(!all.gaps.isEmpty)
    #expect(journal.essentialBytes == assistantMessage.count + recordOverhead)
}
@Test func theEssentialCapRefusesInsteadOfDropping() throws {
    var journal = try make(limits: .init(essentialBytes: 1_000))
    #expect(throws: JournalFailure.full) { for _ in 0..<100 { _ = try journal.append(.agentToHost, line: line(100), id: nil) } }
    #expect(try journal.records(after: nil).gaps.isEmpty)       // nothing was thrown away to make room
}
@Test func aFullDiskFailsTheAppendAndLeavesTheJournalReadable() throws {
    files.failAppends(with: ENOSPC)
    #expect(throws: JournalFailure.io(errno: ENOSPC)) { try journal.append(.agentToHost, line: line(10), id: nil) }
    files.failAppends(with: nil)
    #expect(try journal.append(.agentToHost, line: line(10), id: nil).seq == journal.lastSeq)      // no seq was burned
}
@Test func aTornLastLineIsIgnoredByTheReader() throws { /* truncate the last segment mid-record → reader returns every earlier record, no throw */ }
@Test func aCorruptMiddleRecordEndsTheReplayThereAsAGap() throws { /* garbage line in segment 2 → records before it, gap to lastSeq */ }
@Test func theReaderReportsHowTheAgentEnded() throws { try journal.finish(crashed); #expect(JournalReader.read(directory: dir, limits: .init())?.exit == crashed) }
@Test func socketPathsAreShortAndIdsAreUuids() {
    #expect(throws: BrokerPathError.invalidSessionId) { try paths.folder("../x") }
    #expect(try paths.socket("0e8a2c1d-aaaa-bbbb-cccc-1234567890ab").lastPathComponent == "0e8a2c1daaaa.sock")
    #expect(throws: BrokerPathError.socketPathTooLong) { try BrokerPaths(dataRoot: URL(fileURLWithPath: "/" + String(repeating: "d", count: 90))).socket(id) }
}
@Test func metaMustMatchItsFolder() { #expect(BrokerMeta.read(url(for: "a…"), expecting: "b…") == nil); #expect(BrokerMeta.read(oversized, expecting: id) == nil) }
@Test func unknownWireMessagesDecodeAsUnknown() throws { #expect(try decode(BrokerToHost.self, #"{"hologram":{}}"#) == .unknown) }
```

- [ ] **Step 2–4:** fail, implement, pass, `scripts/check.sh`. **Step 5:** Commit: `feat: session journal, broker wire and the replay contract`.

### Task B2: The broker daemon — after B1, F2

**Files:**
- Create: `Sources/MCHost/Broker/AgentBroker.swift`, `AgentBroker+Host.swift`, `BrokerServer.swift`, `BrokerArguments.swift`, `BrokerMain.swift`, `BrokerDetach.swift`, `BrokerPower.swift`, `Sources/octopod-agentd/main.swift` (≤ 10 lines: `exit(BrokerMain.run(CommandLine.arguments))`)
- Modify: `Package.swift` (executable target and product `octopod-agentd`, depending on `MCHost`; this task owns `Package.swift` until D2), `scripts/coverage.sh` (ignore `/octopod-agentd/main\.swift$`, as it ignores the app's `@main` file), `scripts/build-app.sh`, `scripts/sign-app.sh` (bundle and sign the executable next to `mc-relay`)
- Test: `Tests/MCHostTests/Broker/AgentBrokerTests.swift`, `BrokerServerTests.swift`, `BrokerArgumentsTests.swift`, `BrokerMainTests.swift`, `BrokerIntegrationTests.swift` (real unix socket in a temp folder, `/bin/sh` fake agent)

**Consumes:** B1; `SubprocessTransport` (F2); `UnixSocketServer`, `PeerCredentials` (MCSocket); `PowerAssertions` (existing, `Resilience/KeepAwake.swift`).
**Produces:**

```swift
public struct BrokerArguments: Equatable, Sendable {           // argv only; no environment, no stdin
    public let sessionId: String; public let dataRoot: URL; public let agent: TransportSpec; public let ephemeralPrefixes: [Data]; public let keepAwake: Bool; public let detach: Bool
    public static func parse(_ argv: [String]) throws(BrokerArgumentError) -> BrokerArguments
    public func argv(detach: Bool) -> [String]
}
public actor AgentBroker {
    public init(arguments: BrokerArguments, transport: any AgentTransport, journal: Journal, power: any PowerAssertions, isAlive: @escaping @Sendable (Int32) -> Bool, clock: …, build: String)
    public func run() async -> Int32                            // returns when the agent has exited and the journal is final
    func attach(_ peer: BrokerPeer, hello: HostToBroker) async -> BrokerToHost       // welcome, busy or unsupported
    func handle(_ message: HostToBroker, from peer: BrokerPeer) async -> [BrokerToHost]
    func detach(_ peer: BrokerPeer)
    public func terminate() async                               // SIGTERM: stop the agent gracefully, then finish
}
public enum BrokerMain { public static func run(_ argv: [String], system: BrokerSystem = .live) -> Int32 }
enum BrokerDetach { static func relaunchDetached(_ arguments: BrokerArguments, executable: URL, spawn: …) throws(TransportFailure) -> Int32 }   // POSIX_SPAWN_SETSID, stdio /dev/null, CLOEXEC default
```

- [ ] **Step 1: failing tests:**

```swift
@Test func outputIsJournaledBeforeItIsDelivered() async throws {
    let b = try await broker(agent: scripted(lines: ["a", "b"]))
    let host = try await b.attachHost(afterSeq: nil)
    #expect(await host.next(2) == [.record(rec(1, .agentToHost, "a")), .record(rec(2, .agentToHost, "b"))])
    #expect(b.journalAppendsBeforeSends)                         // the probe saw append(seq) before send(seq), for every seq
}
@Test func withNoHostTheAgentKeepsRunningAndAnApprovalWaits() async throws {
    let b = try await broker(agent: scripted(lines: [canUseTool], thenWaitForStdin: true))
    try await clock.advance(by: .seconds(3_600))
    #expect(await b.agentIsRunning); #expect(b.agentStdin.isEmpty)       // nothing answered for the user
    let host = try await b.attachHost(afterSeq: nil)
    #expect(await host.next(1) == [.record(rec(1, .agentToHost, canUseTool))])
}
@Test func reattachingAfterNReplaysTheRestOnceAndThenGoesLive() async throws {
    let first = try await b.attachHost(afterSeq: nil); _ = await first.next(3); await first.close()
    agent.emit("d")
    let second = try await b.attachHost(afterSeq: 3)
    #expect(await second.welcome.lastSeq == 4)
    #expect(await second.next(1) == [.record(rec(4, .agentToHost, "d"))])
    agent.emit("e"); #expect(await second.next(1) == [.record(rec(5, .agentToHost, "e"))])
}
@Test func aRetriedWriteReachesTheAgentOnce() async throws {
    #expect(await host.send(.write(id: w, line: answer)) == [.written(id: w, seq: 2)])
    #expect(await host.send(.write(id: w, line: answer)) == [.written(id: w, seq: 2)])
    #expect(b.agentStdin == [answer])
}
@Test func onlyOneHostAttachesUnlessTheFirstIsGone() async throws {
    _ = try await b.attachHost(afterSeq: nil, pid: 100)
    #expect(await b.hello(pid: 200) == .busy)
    alive.remove(100); #expect(await b.hello(pid: 200).isWelcome)
}
@Test func aPeerOfAnotherUserIsClosedBeforeAnyLine() async throws { #expect(await server.connect(uid: getuid() + 1).closedWithoutReply) }
@Test func anOlderOrNewerHostIsToldWhatIsSupported() async { #expect(await b.hello(protocols: [2, 3]) == .unsupported(protocols: [1])) }
@Test func aFullDiskPausesTheAgentInsteadOfLosingOutput() async throws {
    files.failAppends(with: ENOSPC); agent.emit("x")
    #expect(await host.next(1) == [.degraded(reason: .diskFull)])
    #expect(await b.isReadingAgent == false)
    files.failAppends(with: nil); try await clock.advance(by: .seconds(1))
    #expect(await host.next(2) == [.recovered, .record(rec(1, .agentToHost, "x"))])
}
@Test func aWriteThatCannotBeJournaledIsRefusedNotSent() async throws { files.failAppends(with: ENOSPC); #expect(await host.send(.write(id: w, line: answer)) == [.refused(id: w, reason: "disk full")]); #expect(b.agentStdin.isEmpty) }
@Test func whenTheAgentExitsTheJournalIsFinalAndTheBrokerLeaves() async throws {
    agent.exit(0)
    #expect(await host.next(1) == [.exited(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: ""), seq: 3)])
    #expect(await b.runResult == 0); #expect(!FileManager.default.fileExists(atPath: socket.path))
    #expect(BrokerMeta.read(metaURL, expecting: id)?.final == true)
}
@Test func sigtermStopsTheAgentGroupGracefully() async throws { await b.terminate(); #expect(transport.stopCalls == 1); #expect(await b.runResult == 0) }
@Test func itHoldsThePowerAssertionOnlyWhileUnattendedAndActive() async throws { /* no host + output now → held; +121 s silence → released; host attached → released; keepAwake false → never held */ }
@Test func oversizedOrMalformedHostLinesCloseThatConnectionOnly() async throws { /* agent keeps running; a new host can attach */ }
@Test func argumentsRoundTripAndRefuseAnythingOdd() {
    #expect(try BrokerArguments.parse(args.argv(detach: false)) == args)
    #expect(throws: BrokerArgumentError.self) { try BrokerArguments.parse(["octopod-agentd", "--session", "../x"]) }
    #expect(throws: BrokerArgumentError.self) { try BrokerArguments.parse(["octopod-agentd", "--listen", "0.0.0.0:1"]) }    // there is no such option
}
@Test func launcherModeSpawnsADetachedCopyAndExits() { /* run(argv --detach) → one spawn with SETSID + argv without --detach; returns 0 at once */ }
@Test func theRealThingSurvivesItsParentsSocketClosing() async throws {
    // Integration: BrokerMain in-process on a temp data root, /bin/sh agent `while read l; do echo "got $l"; done`.
    // Host A attaches, writes "1", reads "got 1", disconnects. Host B attaches afterSeq 2, writes "2", reads "got 2" as seq 4.
}
```

- [ ] **Step 2–4:** fail, implement, pass, check. `swift build --product octopod-agentd` produces the executable.
- [ ] **Step 5:** Commit: `feat: octopod-agentd keeps a session's agent alive without the app`.

### Task B3: Host side — `BrokerTransport`, launcher, scanner — after B1 (integration step needs B2)

**Files:**
- Create: `Sources/MCHost/Broker/Client/BrokerTransport.swift`, `BrokerConnection.swift`, `BrokerLauncher.swift`, `BrokerScanner.swift`, `BrokerInstall.swift`
- Test: `Tests/MCHostTests/Broker/BrokerTransportTests.swift`, `BrokerLauncherTests.swift`, `BrokerScannerTests.swift`, `BrokerRoundTripTests.swift` (B2's broker in-process), `Tests/MCHostTests/Support/Drive/FakeBroker.swift`

**Produces:**

```swift
public final class BrokerTransport: ReplayingTransport {        // conforms to F1's AgentTransport unchanged
    public enum Mode: Sendable, Equatable { case launch(BrokerArguments), attach(sessionId: String) }
    public init(mode: Mode, paths: BrokerPaths, launcher: BrokerLauncher, connect: @escaping BrokerConnect, clock: …)
    // start(): launch or attach, hello, replay; then the live stream. write(): `write{id}` and await `written`. stop(): `stop{graceMs}`.
    public func checkpoint(through seq: Int64) async; public func pinHandshake() async
    public func detach() async                                   // closes the socket; the agent lives on
    public var degradation: AsyncStream<BrokerDegradation?> { get }
}
public struct BrokerLauncher: Sendable {
    public func install(bundled: URL, build: String) throws -> URL          // copy to <data>/bin, 0700, like installRelay
    public func launch(_ arguments: BrokerArguments, build: String) async throws(TransportFailure)   // runs the launcher, waits for the socket (≤ 5 s)
    public func removeUnusedBinaries(inUse builds: Set<String>)
}
public enum BrokerScan: Equatable, Sendable {
    case live(sessionId: String, meta: BrokerMeta), dead(sessionId: String, meta: BrokerMeta?, replay: TransportReplay?, agentAlive: ProcessIdentity?)
    case incompatible(sessionId: String, meta: BrokerMeta), invalid(folder: String)
}
public struct BrokerScanner: Sendable { public func scan() async -> [BrokerScan] }
```

- [ ] **Step 1: failing tests:**

```swift
@Test func aFreshLaunchHasNoReplay() async throws { #expect(await transport(.launch(args)).replay() == nil) }
@Test func attachingYieldsTheReplayThenOnlyNewLines() async throws {
    let t = transport(.attach(sessionId: id), broker: fake(records: [r1, r2, r3]))
    let events = try t.start()
    #expect(await t.replay() == TransportReplay(records: [r1, r2, r3], gaps: [], exit: nil))
    fake.emit(r4); #expect(await first(events) == .line(r4.line))        // r1...r3 are not repeated as live lines
}
@Test func aWriteWaitsForWrittenAndSurvivesOneReconnect() async throws {
    fake.dropConnectionAfterReceiving(1)
    try await t.write(answer)
    #expect(fake.receivedWrites.map(\.id).count == 2); #expect(Set(fake.receivedWrites.map(\.id)).count == 1)   // same id, twice
    #expect(fake.appliedWrites == [answer])
}
@Test func aRefusedWriteThrowsAndNothingIsAssumedSent() async { fake.refuseWrites("disk full"); await #expect(throws: TransportFailure.writeFailed(errno: ENOSPC)) { try await t.write(answer) } }
@Test func detachingLeavesTheBrokerAlone() async throws { await t.detach(); #expect(fake.receivedStops == 0); #expect(fake.isRunning) }
@Test func stoppingAsksTheBrokerAndReportsTheAgentsExit() async throws { #expect(await t.stop(grace: .seconds(5)).reason == .requested) }
@Test func theBrokerVanishingIsACrash() async throws { fake.vanish(); #expect(await last(events) == .exited(AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: ""))) }
@Test func identityIsTheAgentsNotTheBrokers() async throws { #expect(await t.identity() == fake.welcome.agent) }
@Test func theScannerSortsWhatItFinds() async throws {
    // temp data root: a live broker, a folder whose socket is dead with a final journal, one whose agent pid is alive, a broker answering `unsupported`, a folder named "junk", meta naming another id
    #expect(await scanner.scan().map(\.kind) == [.live, .dead, .dead, .incompatible, .invalid, .invalid])
    #expect(await scanner.scan().compactMap(\.agentAlive).count == 1)
}
@Test func scanningNeverFollowsLinksOutOfTheDataFolder() async throws { /* agents/<uuid> is a symlink to /tmp/x → .invalid, nothing read */ }
@Test func installCopiesTheBinaryOncePerBuild() throws { /* second install of the same build is a no-op; removeUnusedBinaries keeps builds in use */ }
@Test func aRealBrokerRoundTrips() async throws { /* BrokerTransport(.launch) against B2's BrokerMain in-process: write → line; detach; BrokerTransport(.attach) → replay has both records */ }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: broker transport, launcher and scanner`.

## Claude track (files under `Sources/MCHost/Agents/Claude/Stream/` only)

### Task C1: Claude launch and wire codec — after F1

**Files:**
- Create: `ClaudeLaunch.swift`, `ClaudeWire.swift`, `ClaudeWire+Control.swift`, `ClaudeOutbound.swift`
- Create fixtures: `Tests/MCHostTests/Fixtures/agentscript/claude/{lines-basic,lines-permissions,lines-tasks,lines-malformed}.jsonl` (inbound lines only, from the spike logs, redacted)
- Test: `Tests/MCHostTests/Claude/ClaudeLaunchTests.swift`, `ClaudeWireTests.swift`, `ClaudeOutboundTests.swift`

**Produces:**

```swift
enum ClaudeLaunch {
    static let minimumVersion = AgentVersion(2, 1, 332)
    static func modeValue(_ mode: PermissionMode) -> String              // rules → "default" (R2; P0 may change the constant)
    static func arguments(_ spec: AgentLaunchSpec) -> [String]
    static func transportSpec(_ spec: AgentLaunchSpec) -> TransportSpec
    static func terminalResume(executable: String, conversationId: String, mode: PermissionMode) -> [String]   // for I4
}
enum ClaudeInbound: Sendable, Equatable {
    case systemInit(ClaudeInit), assistant(ClaudeMessage), user(ClaudeMessage), streamEvent(ClaudeStreamEvent)
    case result(ClaudeResult), controlRequest(id: String, ClaudeControlRequest), controlResponse(id: String, Result<JSONValue, ClaudeControlError>)
    case controlCancel(id: String), commandLifecycle(uuid: UUID, state: String), rateLimit(ClaudeRateLimit)
    case system(subtype: String, JSONValue), authStatus(isAuthenticating: Bool, error: String?), unknown(type: String)
    static func decode(_ line: Data) -> ClaudeInbound?                    // nil: not JSON or no "type"
}
enum ClaudeControlRequest: Sendable, Equatable { case canUseTool(ClaudeToolRequest), elicitation(ClaudeElicitation), other(subtype: String) }
enum ClaudeOutbound: Sendable, Equatable {
    case initialize, interrupt, setModel(String), setPermissionMode(String), applyFlagSettings(effort: String), setMaxThinkingTokens(Int?)
    case user(uuid: UUID, text: String, images: [ClaudeImage]), cancelAsyncMessage(UUID)
    case allow(requestId: String, updatedInput: JSONValue?, sessionSuggestions: [JSONValue]), deny(requestId: String, message: String)
    case fileSuggestions(String), mcpStatus, mcpReconnect(String), mcpToggle(String, Bool), getContextUsage, getUsage, getSessionCost
    case rewindFiles(userMessageId: String, dryRun: Bool), renameSession(String), stopTask(String), getTaskOutput(String)
    case listPermissionRules, getHooksListing, getSettings, reloadPlugins, reloadSkills, elicitationResult(requestId: String, accepted: Bool, content: JSONValue?)
    func line(requestId: String) -> Data
}
```

- [ ] **Step 1: failing tests:**

```swift
@Test func aNewRulesSessionLaunchesExactly() {
    #expect(ClaudeLaunch.arguments(spec(conversation: .new(id: uuid), mode: .rules, model: "opus", effort: "high")) == [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio",
        "--permission-mode", "default", "--session-id", uuid, "--model", "opus", "--effort", "high"])
}
@Test func onlyBypassSessionsGetTheBypassFlag() {
    #expect(ClaudeLaunch.arguments(spec(mode: .bypass)).suffix(1) == ["--allow-dangerously-skip-permissions"])
    for mode in [PermissionMode.rules, .acceptEdits, .plan] {
        #expect(!ClaudeLaunch.arguments(spec(mode: mode)).contains { $0.contains("dangerously") })
    }
}
@Test func noLaunchEverSkipsPermissionsOrLoadsSettings() {
    for s in allSpecs { let a = ClaudeLaunch.arguments(s)
        #expect(!a.contains("--dangerously-skip-permissions")); #expect(!a.contains("--settings")); #expect(!a.contains("--bare")) }
}
@Test func resumeAndForkUseTheConversationId() { /* .resume(id) → ["--resume", id]; .fork(id, at: nil) → ["--resume", id, "--fork-session"] */ }
@Test func aLaunchIdThatIsNotAUuidIsRefused() { /* LaunchRecord.isSafeId rules: arguments(...) for id "x; rm" traps in debug → returns [] and transportSpec throws */ }
@Test func recordedLinesDecode() throws {
    let kinds = try fixtureLines("claude/lines-basic").map { ClaudeInbound.decode($0)?.kindName }
    #expect(kinds == ["systemInit", "streamEvent", "assistant", "user", "result"])
}
@Test func theAccountsEmailNeverSurvivesDecoding() throws {
    let reply = try #require(ClaudeInitializeReply.decode(fixture("claude/initialize-reply")))
    #expect(reply.subscription == "Claude Ultra")
    #expect(!String(describing: reply).contains("@"))
}
@Test func unknownAndMalformedLinesAreHarmless() {
    #expect(ClaudeInbound.decode(Data("{\"type\":\"hologram\",\"x\":1}".utf8)) == .unknown(type: "hologram"))
    #expect(ClaudeInbound.decode(Data("not json".utf8)) == nil)
    #expect(ClaudeInbound.decode(Data("{\"type\":\"assistant\"}".utf8)) == .unknown(type: "assistant"))   // missing message
}
@Test func outboundNeverNamesABannedSubtype() {
    let all = ClaudeOutbound.allSamples.map { String(decoding: $0.line(requestId: "r"), as: UTF8.self) }.joined()
    #expect(!all.contains("update_settings")); #expect(!all.contains("userSettings")); #expect(!all.contains("localSettings"))
}
@Test func anAllowEchoesOnlySessionSuggestions() { /* suggestions with destination "session" kept; "userSettings"/"projectSettings"/"localSettings" removed */ }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: Claude stream-json launch and wire codec`.

### Task C2: Claude event mapper — after C1

**Files:**
- Create: `ClaudeEventMapper.swift`, `ClaudeEventMapper+Tools.swift`, `ClaudeEventMapper+Approvals.swift`, `ClaudeUsage.swift`
- Test: `Tests/MCHostTests/Claude/ClaudeEventMapperTests.swift`, `ClaudeApprovalMappingTests.swift`, `ClaudeUsageTests.swift`

**Consumes:** `ClaudeInbound` (C1); existing `ClaudeToolSummary`, `ClaudeToolResult`, `ClaudePlan`, `ClaudeQuestion` (`QuestionPrompt.parse(toolInput:)`), `Headline`.
**Produces:**

```swift
struct ClaudeEventMapper: Sendable {                      // pure; one per session
    init(sessionId: String, ourMessageIds: @escaping @Sendable (UUID) -> Bool)
    mutating func map(_ inbound: ClaudeInbound, at now: Date) -> [AgentEvent]
    mutating func processEnded(_ exit: AgentExit, at now: Date) -> [AgentEvent]
    var turnIsRunning: Bool { get }
    var lastCwd: String? { get }
}
enum ClaudeUsage {
    static func limits(_ event: ClaudeRateLimit, previous: AgentLimits?, at now: Date) -> AgentLimits
    static func metrics(_ result: ClaudeResult, model: String?) -> SessionMetrics
}
```

- [ ] **Step 1: failing tests** (each feeds recorded lines and asserts the exact events):

```swift
@Test func aToolRunsThenSucceeds() throws {
    var mapper = mapper()
    let events = try fixtureLines("claude/lines-basic").flatMap { mapper.map(ClaudeInbound.decode($0)!, at: t0) }
    #expect(events.compactMap(\.toolCall).map(\.status) == [.running, .succeeded])
    #expect(events.compactMap(\.toolCall).last?.summary == "echo hi")
    #expect(events.last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
}
@Test func aTurnThatStartsWithoutAUserMessageIsTheAgents() { /* init after background task → turnStarted, then turnEnded(startedByAgent: true) */ }
@Test func askUserQuestionBecomesAQuestionNotATool() {
    #expect(map(canUseTool("AskUserQuestion", colourQuestion)) == [.approval(ApprovalRequest(
        id: AgentRequestID(raw: "f1"), kind: .question(colourPrompt, raw: colourQuestion), toolUseId: "toolu_1",
        cwd: "/ws", offersSessionScope: false, alwaysEscalate: false, readable: true))])
}
@Test func exitPlanModeCarriesThePlanText() { /* kind == .plan(text: "Create `z.txt` …", raw: …) */ }
@Test func aSessionSuggestionOffersSessionScopeAndASettingsOneDoesNot() { /* destination "session" → true; "userSettings" → false */ }
@Test func aCancelWithdrawsTheRequest() { #expect(map(.controlCancel(id: "f1")) == [.approvalCancelled(AgentRequestID(raw: "f1"))]) }
@Test func subagentItemsCarryTheirParent() { #expect(event.toolCall?.parentToolUseId == "toolu_016v") }
@Test func backgroundTasksAreALevel() { /* background_tasks_changed with two tasks → .background([shell, agent]); empty → .background([]) */ }
@Test func ourOwnMessagesComeBackOnceWithTheirState() { /* replayed user uuid U → item(.userMessage) id U; command_lifecycle queued/started → inputState(U, .queued/.delivered) */ }
@Test func anInterruptedTurnDropsWhatWasStillQueued() { /* result error_during_execution + still queued uuid → inputState(U, .dropped), turnEnded(.interrupted) */ }
@Test func authErrorsAskForSignIn() { #expect(map(assistant(error: "authentication_failed")).contains(.notice(.authRequired))) }
@Test func anApiKeySourceIsReportedNotIgnored() { /* systemInit apiKeySource "user" → .notice(.warning("api-key")); the session acts on it in C3 */ }
@Test func theProcessEndingClosesEverything() {
    var mapper = mapperWithRunningToolAndOpenApproval()
    #expect(mapper.processEnded(crashed, at: t1) == [.approvalCancelled(AgentRequestID(raw: "f1")),
        .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(crashed)])
}
@Test func limitsUseTheWindowTheEventNames() { /* five_hour utilization 0.44 → windows == [UsageWindow(kind: .fiveHour, usedPercent: 44, resetsAt: …)]; resets beyond 31 days are dropped */ }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: map the Claude stream to agent events`.

### Task C3: `ClaudeSession` — after C1, C2, F3

**Files:**
- Create: `ClaudeSession.swift`, `ClaudeSession+Control.swift`, `ControlCorrelator.swift`
- Create fixtures: `agentscript/claude/{turn,inject,permission-allow,permission-deny,question,plan,interrupt,cancelled-prompt,api-key,old-version,crash}.agentscript`
- Test: `Tests/MCHostTests/Claude/ClaudeSessionTests.swift`, `ClaudeSessionApprovalTests.swift`, `ControlCorrelatorTests.swift`

**Consumes:** `AgentTransport`, `ScriptedTransport` (tests), C1, C2.
**Produces:**

```swift
public actor ClaudeSession: AgentSession {
    public init(spec: AgentLaunchSpec, transport: any AgentTransport, clock: @escaping @Sendable () -> Date,
                requestTimeout: Duration = .seconds(30), log: @escaping @Sendable (String) -> Void)
}
struct ControlCorrelator { mutating func next() -> String; mutating func await(_ id: String, _ c: CheckedContinuation<…>); mutating func resolve(_ id: String, _ r: …) -> Bool; mutating func failAll(_ e: AgentFailure) }
```

Request timeouts take an injected clock (N3 gives them one that does not count system sleep). Behaviour to implement: `start()` spawns, sends `initialize`, awaits its reply (timeout → `handshakeFailed`, process stopped), checks the version (`< 2.1.332` → `versionUnsupported`), emits `ready` + `catalog`. The first `system/init` with `apiKeySource != "none"` → stop, `exited`, and every later call throws `.apiKeyInUse`. `stop()`: interrupt if a turn runs, wait ≤ 5 s for `result`, `transport.stop(grace: 5 s)`.

- [ ] **Step 1: failing tests:**

```swift
@Test func startHandshakesBeforeAnythingElse() async throws {
    let (session, transport) = make("claude/handshake")
    try await session.start()
    #expect(transport.written.first?["request"]?["subtype"] == "initialize")
    #expect(await firstEvent(session) == .ready(AgentReady(conversationId: sid, model: "claude-opus-5-5", mode: .rules, cliVersion: "2.1.332", subscription: "Claude Ultra")))
}
@Test func sendingWhileWorkingInjects() async throws {
    #expect(try await session.send(input("first")) == .startedTurn)
    #expect(try await session.send(input("also this")) == .injected)
    #expect(transport.unmetExpectations.isEmpty)
}
@Test func allowingWritesExactlyOneResponseForThatRequest() async throws {
    try await session.answer(AgentRequestID(raw: "f1"), with: .allow(scope: .once, switchMode: nil))
    #expect(transport.written.last == ["type": "control_response", "response": ["subtype": "success", "request_id": "f1", "response": ["behavior": "allow"]]])
    await #expect(throws: AgentFailure.refused("unknown request")) { try await session.answer(AgentRequestID(raw: "f1"), with: .deny(message: nil)) }
}
@Test func answersGoBackInsideClaudesOwnInput() async throws { /* .answers([blue]) → updatedInput == input + {"answers":{"Which color?":"blue"}} */ }
@Test func aCancelledPromptRefusesALateAnswer() async throws { /* script sends control_cancel_request; answer(...) throws .refused("unknown request"); nothing written */ }
@Test func interruptEndsTheTurnAndCancelsOpenPrompts() async throws { /* events contain approvalCancelled then turnEnded(.interrupted) */ }
@Test func anApiKeyStopsTheSessionBeforeATurn() async throws {
    let (session, transport) = make("claude/api-key")
    await #expect(throws: AgentFailure.apiKeyInUse) { try await session.start() }
    #expect(transport.stopCalls == 1)
    #expect(!transport.written.contains { $0["type"] == "user" })
}
@Test func anOldCliIsRefused() async { await #expect(throws: AgentFailure.versionUnsupported(found: "2.0.9", supported: "2.1.332 or newer")) { try await make("claude/old-version").0.start() } }
@Test func aRequestTimesOutWithoutEndingTheSession() async throws { /* set_model never answered, timeout 50 ms → .timedOut("set_model"); a later send still works */ }
@Test func aCrashFailsEveryWaiterAndEndsTheStream() async throws { /* pending set_model throws .notRunning; last event == .exited(crashed) */ }
@Test func modeModelAndEffortAreControlRequests() async throws { /* apply(.mode(.plan)) → set_permission_mode "plan"; apply(.mode(.bypass)) on a non-bypass launch throws .unsupported("restart required") */ }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: Claude session driver`.

### Task C4: Claude commands, catalog and history — after C3

**Files:**
- Create: `ClaudeCommands.swift`, `ClaudeCatalog.swift`, `ClaudeHistory.swift`, `ClaudeParity.swift`
- Create fixtures: `agentscript/claude/{catalog,file-suggestions,mcp,rewind,context,usage,compact,clear}.agentscript`
- Test: `Tests/MCHostTests/Claude/ClaudeCommandsTests.swift`, `ClaudeCatalogTests.swift`, `ClaudeHistoryTests.swift`

**Produces:** `extension ClaudeSession { perform, searchFiles, history }` bodies, and:

```swift
enum ClaudeParity {                                        // spec §9.1 as data
    static let native: [String: SessionCommand.Name]      // "context","usage","cost","stats","status","mcp","permissions","hooks","memory","rewind","add-dir","export","reload-plugins","reload-skills"
    static let ui: [String: AgentCommandInfo.Surface]      // "model","effort","plan","resume","rename","help","todos","exit"
    static let terminalOnly: [String: String]             // "login","logout","plugin","sandbox","privacy-settings","install-github-app","feedback" → reason
    static let hidden: Set<String>                         // "color","focus","vim","theme","terminal-setup","statusline","keybindings","ide","heapdump","extra-usage"
    static let changesUserConfig: Set<String>              // "config","output-style","autocompact","advisor","import"
}
enum ClaudeCatalog { static func make(sessionId: String, reply: ClaudeInitializeReply, mcp: [McpServerInfo]) -> SessionCatalog }
enum ClaudeHistory { static func read(conversationId: String, cwd: String, home: String, limitBytes: Int = 16 << 20) -> [TimelineItem] }
```

- [ ] **Step 1: failing tests:**

```swift
@Test func theCatalogRoutesEveryCommand() {
    let catalog = ClaudeCatalog.make(sessionId: "s", reply: recordedReply, mcp: [])
    #expect(catalog.commands.first { $0.name == "compact" }?.route == .passthrough)
    #expect(catalog.commands.first { $0.name == "model" }?.route == .ui(.model))
    #expect(catalog.commands.first { $0.name == "context" }?.route == .native(.context))
    #expect(catalog.commands.first { $0.name == "login" }?.route == .terminal(reason: "Signing in is an interactive browser flow in a terminal."))
    #expect(!catalog.commands.contains { $0.name == "color" })
    #expect(catalog.commands.first { $0.name == "config" }?.changesUserConfig == true)
    #expect(catalog.commands.first { $0.name == "superpowers:writing-plans" }?.source == .skill)
    #expect(catalog.modes == [.rules, .acceptEdits, .plan])            // bypass only for a bypass launch
}
@Test func everyParityRowIsSomewhere() {
    // No name is in two tables, and every builtin of the recorded reply is native, passthrough, terminal or hidden.
    #expect(ClaudeParity.overlaps.isEmpty)
    let known = Set(ClaudeParity.native.keys).union(ClaudeParity.ui.keys).union(ClaudeParity.terminalOnly.keys).union(ClaudeParity.hidden)
    #expect(recordedReply.commands.filter(\.builtin).allSatisfy { known.contains($0.name) || ClaudeCatalog.route(for: $0) == .passthrough })
}
@Test func fileSearchAsksTheCli() async throws { #expect(try await session.searchFiles("Host") == [FileMatch(path: "Sources/MCHost", isDirectory: true), FileMatch(path: "Sources/MCHost/Engine/HostEngine.swift", isDirectory: false)]) }
@Test func rewindPreviewsBeforeItRewinds() async throws {
    #expect(try await session.perform(.rewindFiles(itemId: "u1", dryRun: true)) == .rewindPreview(files: ["a.txt"], added: 0, removed: 3))
    #expect(transport.written.last?["request"]?["dry_run"] == true)
}
@Test func compactIsSentAsTheUsersText() async throws { /* perform(.compact(instructions: "keep the API")) writes a user line "/compact keep the API"; output == .done */ }
@Test func mcpListMapsStates() async throws { /* needs-auth → .needsAuth; connected with 61 tools → toolCount 61 */ }
@Test func aCommandClaudeCannotDoSaysSo() async { await #expect(throws: AgentFailure.unsupported("queueList")) { try await session.perform(.queueList) } }
@Test func historyReadsTheTranscriptOnce() { #expect(ClaudeHistory.read(conversationId: id, cwd: project, home: tempHome).map(\.id) == expectedIdsOf("claude-transcript-tools")) }
@Test func historyRefusesPathsOutsideTheProjectsFolder() { #expect(ClaudeHistory.read(conversationId: "../../x", cwd: project, home: tempHome).isEmpty) }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: Claude commands, catalog and history`.

### Task C5: Claude restore from a replay — after C3, B1

**Files:**
- Create: `Sources/MCHost/Agents/Claude/Stream/ClaudeSession+Restore.swift`, `ClaudeLaunch+Broker.swift`
- Modify: `ClaudeSession.swift` (`start()` asks the transport for a replay first)
- Create fixtures: `agentscript/claude/journal-{idle,mid-turn,open-approval,answered-approval,exited}.journal` (JSON Lines of `JournalRecord`)
- Test: `Tests/MCHostTests/Claude/ClaudeRestoreTests.swift`

**Produces:** `extension ClaudeSession { func restore(from replay: TransportReplay) async throws(AgentFailure) }`; `ClaudeLaunch.ephemeralPrefixes: [Data]` (`{"type":"stream_event"`); `ClaudeLaunch.isCheckpoint(_ event: AgentEvent, openApprovals: Int) -> Bool`.

- [ ] **Step 1: failing tests:**

```swift
@Test func restoringWritesNothingToTheAgent() async throws {
    let (session, transport) = make(replay: "claude/journal-mid-turn")
    try await session.start()
    #expect(transport.written.isEmpty)                           // no second initialize, nothing re-sent
}
@Test func theRestoredStateIsTheLiveOne() async throws {
    // The same lines fed live and fed as a replay produce the same events (ids, order, text), with the records' own times.
    #expect(await events(replay: "claude/journal-mid-turn") == (await events(live: "claude/journal-mid-turn")))
}
@Test func anOpenApprovalIsStillAnswerable() async throws {
    let (session, transport) = make(replay: "claude/journal-open-approval"); try await session.start()
    try await session.answer(AgentRequestID(raw: "f1"), with: .allow(scope: .once, switchMode: nil))
    #expect(transport.written.count == 1)
}
@Test func anApprovalAnsweredBeforeTheRestartIsClosed() async throws {
    let (session, _) = make(replay: "claude/journal-answered-approval"); try await session.start()
    await #expect(throws: AgentFailure.refused("unknown request")) { try await session.answer(AgentRequestID(raw: "f1"), with: .deny(message: nil)) }
}
@Test func newRequestIdsDoNotCollideWithJournaledOnes() async throws { /* after restore, set_model uses an id not in the replay's out records */ }
@Test func aGapInDeltasIsHarmless() async throws { /* gaps over stream_event records: the complete assistant item is still emitted once */ }
@Test func aReplayThatEndsInAnExitIsADeadSession() async throws { /* events end with turnEnded(.interrupted) (if a turn ran), .exited; send throws .notRunning */ }
@Test func aReplayWithoutItsHandshakeIsRefused() async { await #expect(throws: AgentFailure.handshakeFailed("journal has no handshake")) { try await make(replay: .init(records: [], gaps: [1...9], exit: nil)).0.start() } }
@Test func turnEndsWithNothingOpenAreCheckpoints() { #expect(ClaudeLaunch.isCheckpoint(.turnEnded(completed), openApprovals: 0)); #expect(!ClaudeLaunch.isCheckpoint(.turnEnded(completed), openApprovals: 1)) }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: Claude sessions restore from the journal`.

---

## Codex track (files under `Sources/MCHost/Agents/Codex/AppServer/` only)

### Task X1: JSON-RPC, wire subset, launch, version gate — after F1

**Files:**
- Create: `JSONRPC.swift`, `CodexWire.swift`, `CodexWire+Items.swift`, `CodexWire+Requests.swift`, `CodexMethod.swift`, `CodexLaunch.swift`, `CodexVersionGate.swift`
- Create: `scripts/codex-schema.sh` (runs `codex app-server generate-json-schema --experimental --out "$1"` into a caller-given scratch dir and prints the definitions named in `scripts/codex-subset.txt`); `scripts/codex-subset.txt`
- Create fixtures: `agentscript/codex/{lines-turn,lines-approvals,lines-malformed}.jsonl`
- Test: `Tests/MCHostTests/Codex/JSONRPCTests.swift`, `CodexWireTests.swift`, `CodexMethodTests.swift`, `CodexLaunchTests.swift`, `CodexVersionGateTests.swift`

**Produces:**

```swift
enum JSONRPCMessage: Sendable, Equatable {
    case request(id: JSONRPCID, method: String, params: JSONValue), notification(method: String, params: JSONValue)
    case result(id: JSONRPCID, JSONValue), error(id: JSONRPCID?, code: Int, message: String)
    static func decode(_ line: Data) -> JSONRPCMessage?
}
enum JSONRPCID: Hashable, Sendable { case number(Int64), string(String) }
enum CodexMethod: Sendable, Equatable {                    // the only requests Octopod can send
    case initialize, threadStart(CodexThreadParams), threadResume(id: String, CodexThreadParams), threadFork(id: String, lastTurnId: String?)
    case threadRevert(id: String, beforeTurnId: String), threadNameSet(id: String, name: String), threadCompactStart(id: String)
    case threadTurnsList(id: String, cursor: String?), threadRead(id: String), turnStart(CodexTurnParams), turnSteer(threadId: String, expectedTurnId: String, input: [CodexInput])
    case turnInterrupt(threadId: String, turnId: String), reviewStart(threadId: String, ReviewTarget), modelList, collaborationModeList
    case skillsList(cwd: String), appList, pluginList, hooksList(cwd: String), mcpServerStatusList, mcpServerOauthLogin(name: String, threadId: String)
    case mcpServerReload, accountRead, accountRateLimitsRead, accountLoginStart, accountLoginCancel(loginId: String), configRead(cwd: String)
    case fuzzyFileSearch(query: String, roots: [String]), queueAdd(threadId: String, input: [CodexInput]), queueList(threadId: String), queueDelete(threadId: String, id: String)
    case backgroundTerminalsList(threadId: String), backgroundTerminalsTerminate(threadId: String, id: String), backgroundTerminalsClean(threadId: String)
    case goalSet(threadId: String, String), goalGet(threadId: String), goalClear(threadId: String), memoryModeSet(threadId: String, Bool), memoryStatus
    var name: String { get }; func params() -> JSONValue
}
struct CodexThreadParams: Sendable, Equatable { let cwd: String; let sandbox: CodexSandboxMode; let approvalPolicy: CodexApprovalPolicy; let model: String?; let effort: String? }
struct CodexTurnParams: Sendable, Equatable { let threadId: String; let input: [CodexInput]; let mode: CodexCollaboration; let approvalPolicy: CodexApprovalPolicy; let sandbox: CodexSandboxPolicy; let model: String?; let effort: String? }
enum CodexItem: Sendable, Equatable { case userMessage(…), agentMessage(…), commandExecution(…), fileChange(…), mcpToolCall(…), webSearch(…), plan(…), collabAgentToolCall(…), subAgentActivity(…), contextCompaction(id: String), reviewMode(id: String, entered: Bool, text: String), imageView(id: String, path: String), unknown(type: String, id: String?) }
enum CodexServerRequest: Sendable, Equatable { case commandApproval(…), fileChangeApproval(…), elicitation(…), userInput(…), permissionsApproval(…), unsupported(method: String) }
enum CodexLaunch {
    static let arguments = ["app-server", "--disable", "hooks", "-c", "check_for_update_on_startup=false"]
    static func transportSpec(_ spec: AgentLaunchSpec) -> TransportSpec
    static func policy(mode: PermissionMode, folderTrusted: Bool) -> (approval: CodexApprovalPolicy, sandbox: CodexSandboxPolicy, threadSandbox: CodexSandboxMode, collaboration: CodexCollaboration)
    static func config(effort: String?) -> JSONValue        // {"features.hooks": false, "model_reasoning_effort": …}
    static func terminalResume(executable: String, threadId: String) -> [String]
}
enum CodexVersionGate {
    static let supported = "0.172"
    static func check(versionOutput: String) -> Result<AgentVersion, AgentFailure>
    static func check(userAgent: String) -> Bool
}
```

- [ ] **Step 1: failing tests:**

```swift
@Test func theLaunchLineDisablesHooksAndNeverSetsAHome() {
    let spec = CodexLaunch.transportSpec(launchSpec)
    #expect(spec.arguments == ["app-server", "--disable", "hooks", "-c", "check_for_update_on_startup=false"])
    #expect(spec.environment["CODEX_HOME"] == nil)
}
@Test func anUntrustedFolderIsReadOnlyInEveryMode() {
    for mode in PermissionMode.allCases {
        let p = CodexLaunch.policy(mode: mode, folderTrusted: false)
        #expect(p.threadSandbox == .readOnly); #expect(p.sandbox == .readOnly(network: false)); #expect(p.approval == .onRequest)
    }
}
@Test func trustedModesMapAsTheSpecSays() {
    #expect(CodexLaunch.policy(mode: .bypass, folderTrusted: true).approval == .never)
    #expect(CodexLaunch.policy(mode: .plan, folderTrusted: true).collaboration.mode == "plan")
    #expect(CodexLaunch.policy(mode: .rules, folderTrusted: true).sandbox == .workspaceWrite(network: false))
}
@Test func everyTurnCarriesModeApprovalAndSandbox() {
    let params = CodexMethod.turnStart(turn).params()
    #expect(params["collaborationMode"]?["mode"] == "default")
    #expect(params["approvalPolicy"] == "on-request"); #expect(params["sandboxPolicy"]?["type"] == "workspaceWrite")
}
@Test func startAndResumeBothCarryTheConfig() {
    for method in [CodexMethod.threadStart(thread), .threadResume(id: "t", thread)] {
        #expect(method.params()["config"]?["features.hooks"] == false)
    }
    #expect(CodexMethod.threadResume(id: "t", thread).params()["excludeTurns"] == true)
}
@Test func noSendableMethodIsBanned() {
    let banned = ["config/value/write", "config/batchWrite", "thread/shellCommand", "command/exec", "process/spawn", "fs/writeFile",
                  "fs/remove", "plugin/install", "plugin/uninstall", "skills/config/write", "account/logout", "memory/reset"]
    #expect(Set(CodexMethod.allSamples.map(\.name)).isDisjoint(with: banned))
    #expect(!CodexMethod.allSamples.contains { String(describing: $0.params()).contains("Amendment") })
}
@Test func recordedItemsDecodeAndUnknownOnesSurvive() {
    #expect(CodexItem.decode(["type": "commandExecution", "id": "e1", "command": "echo hi", "status": "inProgress", "cwd": "/ws"]) != nil)
    #expect(CodexItem.decode(["type": "hologram", "id": "h1"]) == .unknown(type: "hologram", id: "h1"))
    #expect(CodexItem.decode(["id": "x"]) == nil)
}
@Test func onlyThePinnedMinorPasses() {
    #expect((try? CodexVersionGate.check(versionOutput: "codex-cli 0.172.3").get()) == AgentVersion(0, 172, 3))
    #expect(CodexVersionGate.check(versionOutput: "codex-cli 0.180.0") == .failure(.versionUnsupported(found: "0.180.0", supported: "0.172")))
    #expect(CodexVersionGate.check(versionOutput: "garbage") == .failure(.versionUnsupported(found: "unknown", supported: "0.172")))
}
@Test func jsonRpcTellsRequestsFromNotifications() { /* {"id":0,"method":…} → .request(id: .number(0)…); no id → .notification; {"id":1,"result":{}} → .result; garbage → nil */ }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: Codex app-server wire subset, launch policy and version gate`.

### Task X2: Codex event mapper — after X1

**Files:**
- Create: `CodexEventMapper.swift`, `CodexEventMapper+Items.swift`, `CodexEventMapper+Requests.swift`, `CodexUsage.swift`
- Test: `Tests/MCHostTests/Codex/CodexEventMapperTests.swift`, `CodexRequestMappingTests.swift`, `CodexUsageTests.swift`

**Consumes:** X1 types; existing `CodexDiffStats`.
**Produces:**

```swift
struct CodexEventMapper: Sendable {
    init(sessionId: String)
    mutating func map(_ message: JSONRPCMessage, at now: Date) -> [AgentEvent]         // notifications and server requests
    mutating func history(_ turns: [JSONValue], at now: Date) -> [TimelineItem]         // thread/turns/list pages, oldest first
    mutating func processEnded(_ exit: AgentExit, at now: Date) -> [AgentEvent]
    var activeTurnId: String? { get }
    func automaticReply(to request: CodexServerRequest) -> JSONRPCMessage?              // the never-allowing replies (spec §4.3)
}
enum CodexUsage { static func limits(_ snapshot: JSONValue, at now: Date) -> AgentLimits?; static func metrics(tokenUsage: JSONValue, model: String?) -> SessionMetrics? }
```

- [ ] **Step 1: failing tests:**

```swift
@Test func aCommandStartsStreamsAndCompletes() {
    let calls = feed("codex/lines-turn").compactMap(\.toolCall)
    #expect(calls.map(\.status) == [.running, .running, .succeeded])
    #expect(calls.last?.detail?.hasSuffix("hi\n") == true)
}
@Test func turnCompletedClosesAnItemThatNeverCompleted() {
    var mapper = mapperWithRunningCommand("exec-1")
    let events = mapper.map(notification("turn/completed", ["turn": ["id": "t1", "status": "interrupted"]]), at: t1)
    #expect(events.first?.toolCall?.toolUseId == "exec-1"); #expect(events.first?.toolCall?.status == .failed)
    #expect(events.last == .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)))
}
@Test func anMcpToolApprovalIsAToolAndAFormIsAForm() {
    #expect(request(elicitation(meta: ["codex_approval_kind": "mcp_tool_call", "tool_name": "js"], server: "node_repl")).kind
            == .tool(name: "mcp__node_repl__js", input: ["code": "nodeRepl.write(6*7)"]))
    guard case .elicitation = request(elicitation(meta: nil, server: "zoo")).kind else { Issue.record("form expected"); return }
}
@Test func commandApprovalsCarryTheirCwdAndSessionScope() { /* cwd "/ws", offersSessionScope true, tool name "shell", input {"command": "touch b.txt"} */ }
@Test func permissionEscalationsAlwaysEscalate() { #expect(request(permissionsApproval).alwaysEscalate) }
@Test func resolvedRequestsWeDidNotAnswerAreCancelled() { /* serverRequest/resolved id 3 → .approvalCancelled("3") */ }
@Test func unsupportedServerRequestsGetAnErrorNeverAnAllow() {
    #expect(mapper.automaticReply(to: .unsupported(method: "item/tool/call")) == .error(id: .number(4), code: -32601, message: "not supported by Octopod"))
    #expect(mapper.automaticReply(to: .unsupported(method: "execCommandApproval")) == .result(id: .number(5), ["decision": "denied"]))
}
@Test func unauthorizedAsksForSignIn() { /* error notification codexErrorInfo "unauthorized" → .notice(.authRequired) */ }
@Test func historyUsesTheSameItemMapping() { #expect(mapper.history(recordedTurnsPage, at: t0).map(\.id) == ["u1", "exec-1", "msg-1"]) }
@Test func ourOwnMessageKeepsTheClientsId() { /* turn/start sent clientUserMessageId C → userMessage item id == C (the client's optimistic bubble is replaced in place, spec §8a.1) */ }
@Test func hooksAndRealtimeAreSkipped() { #expect(mapper.map(notification("hook/completed", [:]), at: t0).isEmpty) }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: map app-server notifications to agent events`.

### Task X3: `CodexSession` and trust policy — after X1, X2, F3

**Files:**
- Create: `CodexSession.swift`, `CodexSession+Turns.swift`, `CodexSession+Requests.swift`, `RPCCorrelator.swift`, `CodexTrust.swift`
- Create fixtures: `agentscript/codex/{handshake,turn,steer,steer-idle,approval-accept,approval-decline,user-input,elicitation,interrupt,api-key,wrong-version,crash,untrusted}.agentscript`
- Test: `Tests/MCHostTests/Codex/CodexSessionTests.swift`, `CodexSessionApprovalTests.swift`, `CodexTrustTests.swift`

**Produces:**

```swift
public actor CodexSession: AgentSession {
    public init(spec: AgentLaunchSpec, transport: any AgentTransport, clock: @escaping @Sendable () -> Date,
                requestTimeout: Duration = .seconds(30), log: @escaping @Sendable (String) -> Void)
}
public enum CodexTrust {
    public enum Level: Sendable, Equatable { case trusted, untrusted }
    /// Reads only. `configText` is the user's config.toml as read by the caller (bounded to 1 MiB); nil reads as untrusted.
    public static func level(cwd: String, configText: String?) -> Level
    public static func level(cwd: String, configRead: JSONValue) -> Level?
}
```

Behaviour: `start()` = `initialize` → `initialized` → `account/read` (not `chatgpt` → stop, `.apiKeyInUse`) → `thread/start` or `thread/resume` with `CodexLaunch.policy(mode:, folderTrusted: spec.folderTrusted)` → `account/rateLimits/read` → `model/list` + `collaborationMode/list` + `skills/list` → `ready`, `catalog`, `limits`. `apply(.mode(.bypass))` with `folderTrusted == false` throws `.refused`.

- [ ] **Step 1: failing tests:**

```swift
@Test func theHandshakeOrderIsFixed() async throws {
    try await session.start()
    #expect(transport.written.prefix(4).map { $0["method"]?.stringValue } == ["initialize", "initialized", "account/read", "thread/start"])
    #expect(transport.written[0]["params"]?["capabilities"]?["experimentalApi"] == true)
}
@Test func anUntrustedFolderNeverSendsAWritableSandbox() async throws {
    let (session, transport) = make("codex/untrusted", folderTrusted: false, mode: .acceptEdits)
    try await session.start(); _ = try await session.send(input("edit a file"))
    let all = transport.written.map { String(describing: $0) }.joined()
    #expect(!all.contains("workspace-write")); #expect(!all.contains("workspaceWrite")); #expect(!all.contains("danger"))
    await #expect(throws: AgentFailure.refused("Codex does not trust this folder")) { try await session.apply(.mode(.bypass)) }
}
@Test func aMessageDuringATurnSteersIt() async throws {
    #expect(try await session.send(input("go")) == .startedTurn)
    #expect(try await session.send(input("also")) == .injected)
    #expect(transport.written.last?["params"]?["expectedTurnId"] == "turn-1")
}
@Test func aSteerThatFindsNoTurnStartsOne() async throws { /* -32600 "no active turn to steer" → turn/start with the same input; receipt .startedTurn */ }
@Test func acceptForSessionOnlyWhenAsked() async throws {
    try await session.answer(id0, with: .allow(scope: .session, switchMode: nil))
    #expect(transport.written.last == ["id": 0, "result": ["decision": "acceptForSession"]])
}
@Test func denyDeclinesAndKeepsTheTurn() async throws { #expect(written.last == ["id": 1, "result": ["decision": "decline"]]) }
@Test func answersAreKeyedByTheQuestionsId() async throws { /* .answers([Tabs]) → {"answers":{"indentation":{"answers":["Tabs"]}}} */ }
@Test func aSecretAnswerIsSentButNeverLogged() async throws { #expect(!log.joined().contains("hunter2")) }
@Test func resumeResendsTheConfigAndReadsNoTurns() async throws { /* thread/resume params: excludeTurns true, config features.hooks false */ }
@Test func anApiKeyAccountStopsBeforeAThread() async { /* account/read type "apiKey" → throws .apiKeyInUse; no thread/start written */ }
@Test func theWrongVersionIsRefusedAtTheHandshake() async { /* userAgent "octopod/0.180.0 …" → .versionUnsupported(found: "0.180.0", supported: "0.172") */ }
@Test func endOfStreamClosesTheTurn() async throws { /* script exits mid-turn → events end with turnEnded(.interrupted), .exited(endOfStream) */ }
@Test func trustIsReadFromTheProjectsTable() {
    let toml = "[projects.\"/Users/x/code/app\"]\ntrust_level = \"trusted\"\n"
    #expect(CodexTrust.level(cwd: "/Users/x/code/app", configText: toml) == .trusted)
    #expect(CodexTrust.level(cwd: "/Users/x/code/app/sub", configText: toml) == .trusted)
    #expect(CodexTrust.level(cwd: "/Users/x/code/application", configText: toml) == .untrusted)
    #expect(CodexTrust.level(cwd: "/a", configText: nil) == .untrusted)
    #expect(CodexTrust.level(cwd: "/a", configText: "[projects.\"/a\"]\ntrust_level = \"untrusted\"\n") == .untrusted)
}
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: Codex session driver with the folder-trust policy`.

### Task X4: Codex commands, catalog and history — after X3

**Files:**
- Create: `CodexCommands.swift`, `CodexCatalog.swift`, `CodexHistory.swift`, `CodexParity.swift`
- Create fixtures: `agentscript/codex/{catalog,file-search,mcp,mcp-login,review,compact,fork,revert,queue,background,history,login}.agentscript`
- Test: `Tests/MCHostTests/Codex/CodexCommandsTests.swift`, `CodexCatalogTests.swift`, `CodexHistoryTests.swift`

**Produces:** `extension CodexSession { perform, searchFiles, history }`, and:

```swift
enum CodexParity {                                          // spec §9.2 as data; the TUI's built-ins are not published by app-server
    static let commands: [AgentCommandInfo]                 // model, approvals, permissions, review, diff, compact, new, clear, resume, fork, rename, title, status, usage, mcp, init, mention, skills, apps, plugins, ps, clean, stop, goal, memories, hooks, copy, fast, quit, exit + terminal rows with reasons
    static let initPrompt: String                            // Codex's own /init text, checked against the binary in Step 5
}
enum CodexCatalog { static func make(sessionId: String, models: JSONValue, modes: JSONValue, skills: JSONValue, mcp: [McpServerInfo], folderTrusted: Bool) -> SessionCatalog }
public enum CodexLogin { public static func start(transport: any AgentTransport, clock: …) async throws(AgentFailure) -> (url: String, completed: @Sendable () async -> Bool) }  // a short-lived app-server, no thread
```

- [ ] **Step 1: failing tests:**

```swift
@Test func reviewStartsWithTheChosenTarget() async throws { /* perform(.review(.baseBranch("main"))) → review/start {target:{type:"baseBranch",branch:"main"}} */ }
@Test func forkReturnsTheNewThread() async throws { #expect(try await session.perform(.fork(itemId: "turn-3")) == .forked(conversationId: "thr-2")) }
@Test func revertingSaysFilesStay() async throws { #expect(try await session.perform(.rewindConversation(itemId: "turn-3")) == .text("The conversation was rewound. Files were not changed.")) }
@Test func rewindingFilesIsNotACodexFunction() async { await #expect(throws: AgentFailure.unsupported("rewindFiles")) { try await session.perform(.rewindFiles(itemId: "t", dryRun: true)) } }
@Test func mcpLoginHandsBackAUrl() async throws { #expect(try await session.perform(.mcpLogin(server: "zoo")) == .openURL("https://auth.example/authorize?…")) }
@Test func fileSearchIsRootedAtTheWorkingDirectory() async throws { #expect(transport.written.last?["params"]?["roots"] == [.string("/ws")]) }
@Test func queueingAddsToTheThreadsQueue() async throws { #expect(try await session.send(input("later", queue: true)) == .queued) }
@Test func theCatalogOffersBypassOnlyWhenTrusted() {
    #expect(CodexCatalog.make(…, folderTrusted: false).modes == [.rules, .plan])
    #expect(CodexCatalog.make(…, folderTrusted: true).modes == [.rules, .acceptEdits, .plan, .bypass])
}
@Test func terminalRowsNameTheirReason() { for row in CodexParity.commands { if case .terminal(let reason) = row.route { #expect(reason.count > 20) } } }
@Test func historyPagesUntilTheCursorEnds() async throws { #expect(try await session.history().count == 7); #expect(transport.written.filter { $0["method"] == "thread/turns/list" }.count == 2) }
@Test func loginNeedsNoThread() async throws { /* written methods == ["initialize","initialized","account/login/start"] */ }
```

- [ ] **Step 2–4:** fail, implement, pass, check.
- [ ] **Step 5 (table check, no code):** compare `CodexParity.commands` with the pinned binary (`strings "$(command -v codex)" | grep -E '^/[a-z-]+$'` into the scratch dir, read by eye). Record any command missing from spec §9.2 by editing the table in the spec and adding its row here. Commit: `feat: Codex commands, catalog and history`.

### Task X5: Codex restore from a replay — after X3, B1

**Files:**
- Create: `Sources/MCHost/Agents/Codex/AppServer/CodexSession+Restore.swift`, `CodexLaunch+Broker.swift`
- Modify: `CodexSession.swift` (`start()` asks the transport for a replay first)
- Create fixtures: `agentscript/codex/journal-{idle,mid-turn,open-approval,answered-approval,exited}.journal`
- Test: `Tests/MCHostTests/Codex/CodexRestoreTests.swift`

**Produces:** `extension CodexSession { func restore(from replay: TransportReplay) async throws(AgentFailure) }`; `CodexLaunch.ephemeralPrefixes` (`{"method":"item/agentMessage/delta"`, `…/commandExecution/outputDelta"`, `…/plan/delta"`, `…/reasoning/`); `CodexLaunch.isCheckpoint(_:openApprovals:)`.

- [ ] **Step 1: failing tests:** the same nine properties as C5, on the Codex journals: nothing written during restore (no second `initialize`, `thread/start` or `turn/start`); replayed events equal live events; the thread id and the active turn id come from the journal, so `send` after a mid-turn restore is a `turn/steer` with that `expectedTurnId`; a server request with no journaled result is answerable once and one with a journaled result is closed; JSON-RPC ids continue above the highest journaled `out` id; a gap over delta notifications still yields the completed item; a replay ending in an exit closes the turn; a replay without `thread/start`'s result is refused; and

```swift
@Test func theUntrustedPolicySurvivesARestore() async throws {
    let (session, transport) = make(replay: "codex/journal-idle", folderTrusted: false); try await session.start()
    _ = try await session.send(input("edit"))
    #expect(transport.written.last?["params"]?["sandboxPolicy"]?["type"] == "readOnly")
}
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: Codex sessions restore from the journal`.

---

## UI track (files under `Sources/MCUI/` only; needs F1)

Load `swiftui-patterns` and the session-view spec §3 before any UI task. Flat look, no Liquid Glass. Every new view gets light and dark snapshots.

### Task U1: Client model for structured sessions — after F1

**Files:**
- Create: `Sources/MCUI/Model/Session/SentInputs.swift`, `SessionCatalogStore.swift`, `AppModel+Compose.swift`, `AppModel+Modes.swift`
- Modify: `AppModel.swift` (state only), `AppModel+Timeline.swift` (`sendComposer`), `Model/Timeline/TimelineRow.swift` (`.notice`, nesting by `parentToolUseId`), `Views/Session/Composer.swift`, `ComposerMenus.swift`, `ConversationList.swift`, `ToolCapsule.swift`
- Delete (replace in place): `Model/Timeline/QueuedMessages.swift`, `Model/AppModel+Queued.swift`, `Views/Session/QueuedBubble.swift` and `QueuedMessagesTests`, `QueuedBubbleSnapshotTests`, `SendNowUITests`
- Test: `Tests/MCUITests/SentInputsTests.swift`, `ComposeModelTests.swift`, `ModeCycleTests.swift`, `StreamingSnapshotTests.swift`

**Produces:**

```swift
public struct SentInput: Equatable, Identifiable, Sendable { public let id: UUID; public let text: String; public let sentAt: Date; public let state: InputState? }
public struct SentInputs: Equatable, Sendable {
    public func adding(_ input: SentInput, to sessionId: String) -> SentInputs
    public func applying(_ state: InputState, clientId: UUID, in sessionId: String) -> SentInputs   // .delivered removes it once the timeline shows it
    public func pending(for sessionId: String) -> [SentInput]
}
extension AppModel {
    public func sendComposer()                                   // always sends; never a local queue
    public func cancelSent(_ id: UUID, sessionId: String)        // ClientMessage.cancelInput
    public func cycleMode(sessionId: String)                     // ⇧⇥: next of catalog.modes, wrapping; bypass asks first
    public func setMode(_ mode: PermissionMode, sessionId: String)
    func applyCatalog(_ catalog: SessionCatalog); func applyInputState(sessionId: String, clientId: UUID, state: InputState)
}
```

- [ ] **Step 1: failing tests:** `sendComposer` while the session is `.working` sends `.sendText(sessionId:text:clientId:mentions:queue:)` with a fresh `clientId` and clears the draft; `applyInputState(.delivered)` removes the pending chip, `.dropped` keeps it with "Send again"; `cycleMode` from `.rules` with modes `[.rules, .acceptEdits, .plan]` sends `.setSessionMode(…, mode: .acceptEdits, …)` and wraps from `.plan` to `.rules`; cycling into `.bypass` sets `pendingBypassConfirmation` and sends nothing; a `.notice` item becomes a centred row; two tool calls with the same `parentToolUseId` nest under their parent capsule; model menu rows come from `catalog.models`.
- [ ] **Step 2–4:** fail, implement, pass; record snapshots (`streaming-light/dark`, `pending-input`, `nested-subagent`, `notice-row`); `scripts/check.sh`.
- [ ] **Budget assertions (spec §8a):** `sendComposer` puts exactly one message in the outbox and waits for nothing; a `.notice` or nested row arriving invalidates only its own row (`RowProbe.recomputedRows.count == 1`); ⇧⇥ changes the mode chip in the same model update that sends the message (optimistic, reverted on an error reply).
- [ ] **Step 5:** Commit: `feat: composer sends into running turns; modes and models from the catalog`.

### Task U2: Command palette and slash completion — after U1

**Files:**
- Create: `Sources/MCUI/Model/Session/CommandPalette.swift`, `Views/Session/CommandPaletteView.swift`, `Views/Session/CommandOutputView.swift`, `AppModel+Commands.swift`
- Modify: `Model/Timeline/SlashCommands.swift` (the ranking stays; the static lists become the offline fallback only), `Views/Session/ComposerEditor.swift`
- Test: `Tests/MCUITests/CommandPaletteTests.swift`, `CommandPaletteSnapshotTests.swift`, `SlashCommandsTests.swift` (updated)

**Produces:**

```swift
public struct PaletteRow: Equatable, Identifiable, Sendable {
    public enum Action: Equatable, Sendable { case run(SessionCommand), needsArgument(SessionCommand.Name), insert(String), openPanel(SessionPanel), show(AgentCommandInfo.Surface, argument: String?), openTerminal(reason: String) }
    public let id: String; public let title: String; public let summary: String; public let section: String; public let action: Action; public let caution: String?
}
public enum CommandPalette {
    public static func rows(catalog: SessionCatalog?, agent: AgentKind, query: String, limit: Int = 50) -> [PaletteRow]
    public static func resolve(typed text: String, catalog: SessionCatalog?) -> PaletteRow.Action?    // what Return does to "/name args"
}
```

- [ ] **Step 1: failing tests:**

```swift
@Test func nativeRowsRunCommandsAndPassthroughInsertsText() {
    #expect(row("context").action == .openPanel(.context))
    #expect(row("compact").action == .insert("/compact "))
    #expect(row("login").action == .openTerminal(reason: "Signing in is an interactive browser flow in a terminal."))
    #expect(row("config").caution == "Changes your Claude settings")
}
@Test func typedNativeCommandsNeverReachTheAgentAsText() {
    #expect(CommandPalette.resolve(typed: "/model opus", catalog: claude) == .show(.model, argument: "opus"))
    #expect(CommandPalette.resolve(typed: "/mcp", catalog: claude) == .openPanel(.mcp))
    #expect(CommandPalette.resolve(typed: "/superpowers:writing-plans x", catalog: claude) == nil)   // nil: send as typed
    #expect(CommandPalette.resolve(typed: "/nonsense", catalog: claude) == nil)
}
@Test func rankingKeepsExactThenPrefixThenContains() { /* existing SlashCommands.rank order, over catalog rows */ }
@Test func withoutACatalogTheFallbackListStillCompletes() { #expect(!CommandPalette.rows(catalog: nil, agent: .codex, query: "comp").isEmpty) }
```

Also: ⌘K opens the palette with focus in its field; Return on a row with `needsArgument` (review target, add directory, rename) opens the small argument sheet; `commandOutput` messages render in `CommandOutputView` (`.table`, `.text`, `.mcp`, `.rewindPreview` with a confirm button that sends the non-dry-run command, `.openURL` as plain text with Copy and Open, never auto-opened).

- [ ] **Budget assertions (spec §8a):** `CommandPalette.rows` is a pure function of its arguments (no host call while typing: the outbox stays empty over ten keystrokes); the inline `/` list opens in the same model update as the keystroke; Tab and → accept (U6 routes them, this task exposes `acceptHighlighted()`); a row's key hint comes from `ShortcutCatalog.hint(for:)` once U6 lands (until then `nil`).
- [ ] **Step 2–4:** fail, implement, pass, snapshots, check. **Step 5:** Commit: `feat: command palette fed by the session catalog`.

### Task U3: @-mention picker — after U2

**Files:**
- Create: `Sources/MCUI/Model/Session/MentionQuery.swift`, `MentionPicker.swift`, `Views/Session/MentionPickerView.swift`, `Views/Session/MentionChips.swift`
- Modify: `Views/Session/ComposerEditor.swift`, `Composer+Attachments.swift`
- Test: `Tests/MCUITests/MentionQueryTests.swift`, `MentionPickerTests.swift`, `MentionSnapshotTests.swift`

**Produces:**

```swift
public enum MentionQuery { public static func active(in text: String, caret: Int) -> (range: Range<String.Index>, query: String)? }   // "@" at a word start, no whitespace after
public struct MentionPicker: Equatable, Sendable {
    public private(set) var requestId: UUID?; public private(set) var rows: [Mention]; public private(set) var selection: Int
    public func typing(_ query: String, newId: UUID) -> (MentionPicker, ClientMessage?)        // debounced by the model; one searchFiles per query
    public func receiving(requestId: UUID, items: [FileMatch], catalog: SessionCatalog?) -> MentionPicker   // stale ids are ignored
    public func accepting() -> Mention?
}
```

- [ ] **Step 1: failing tests:** `active(in: "see @Sour", caret: 9)` → query `"Sour"`; `"a@b.c"` → nil (not a word start); `"@a b"` with the caret after `b` → nil; a reply with a stale `requestId` leaves `rows` unchanged; agents (Claude) and skills/apps (Codex) follow the files and are filtered by the query; accepting replaces the `@query` range with a chip and adds the `Mention` to the draft's `mentions`; an uploaded image attachment becomes `Mention(kind: .image, …)`; at most 20 rows; paths are drawn with `TextSanitizer` (a file named with RTL override renders inert).
- [ ] **Budget assertions (spec §8a):** typing `@Hos` quickly sends one `searchFiles` (60 ms debounce on the injected clock: three keystrokes 20 ms apart → `outbox.count == 1`); agents and skills, which need no host, are listed in the same update as the keystroke; a late reply never moves the highlighted row the user already moved to.
- [ ] **Step 2–4:** fail, implement, pass, snapshots, check. **Step 5:** Commit: `feat: @-mention picker for files, agents and skills`.

### Task U4: Approval cards — after F1 (parallel with U1)

**Files:**
- Create: `Sources/MCUI/Views/Session/PlanApprovalCard.swift`, `FormCard.swift`, `Model/Questions/FormCardModel.swift`
- Modify: `Views/Session/InlineApprovalCard.swift`, `Views/DecisionCard.swift`, `Views/Questions/*` (secure field), `Model/AppModel+Intents.swift` (`decide` gains `scope`, `form`, `switchMode`), `Model/Questions/QuestionCardModel.swift`
- Test: `Tests/MCUITests/PlanApprovalTests.swift`, `FormCardTests.swift`, `ApprovalScopeTests.swift`, `ApprovalCardSnapshotTests.swift`

- [ ] **Step 1: failing tests:** a record with `plan` draws `PlanApprovalCard` (Markdown through the existing renderer, links inert) with three actions that send `decide(verdict: .allow, switchMode: nil)`, `decide(.allow, switchMode: .acceptEdits)` and `decide(.deny, message: note)`; the scope control appears only when `offersSessionScope` and sends `scope: .session`; a `denyOnly`-style record (`detailTruncated`) has no Approve; `FormCardModel` refuses to submit while a required field is empty and sends `decide(.allow, form: ["name": "x", "ok": true])`; a `secret` question uses a secure field and its text never appears in `AppModel`'s logged description; `a` on the keyboard never approves a plan or a form (it focuses the card).
- [ ] **Step 2–4:** fail, implement, pass, snapshots (`plan-card`, `form-card`, `scope-control`, `secret-question`, light and dark), check.
- [ ] **Budget assertions (spec §8a):** deciding marks the card resolving in the same model update that sends `decide` (no wait for `decisionResolved`), and an error reply restores it; each action exposes its intent so U6 can draw `y` / `n` / `a` hints; the first field of a form and the note field of a deny take focus when the card does.
- [ ] **Step 5:** Commit: `feat: plan, form and scoped approval cards`.

### Task U5: Hand-off, banners and panels — after U1

**Files:**
- Create: `Sources/MCUI/Views/Session/TerminalHandoffBar.swift`, `SessionBanners.swift`, `Views/Session/Panels/{McpPanel,ContextPanel,UsagePanel,RulesPanel,HooksPanel,MemoryPanel,SessionInfoPanel}.swift`, `Model/Session/SessionPanel.swift`, `AppModel+Handoff.swift`
- Modify: `Views/Session/SessionView.swift`, `SessionHeader.swift`, `SessionMore.swift`, `BackgroundWorkView.swift` (Stop), `ConversationList.swift` (row menu: Rewind files, Fork from here, Rewind conversation), `Views/SettingsAgentsPage.swift`, `Views/SignInSheet.swift`, `Model/AppModel+SessionView.swift`
- Delete (replace in place): `NeedsTerminalBar` (in `SessionView.swift`), the trust card and `TrustCardTests`, `SessionPane.terminal` toggle
- Test: `Tests/MCUITests/HandoffModelTests.swift`, `SessionBannerTests.swift`, `SessionPanelTests.swift`, `HandoffSnapshotTests.swift`, `PanelSnapshotTests.swift`

**Produces:**

```swift
public enum SessionPanel: String, Sendable, CaseIterable { case mcp, context, usage, rules, hooks, memory, info }
extension AppModel {
    public func openInTerminal(sessionId: String)          // working → asks "Interrupt and open?" first
    public func confirmOpenInTerminal(); public func returnFromTerminal(sessionId: String)
    public func open(_ panel: SessionPanel, sessionId: String)   // sends the panel's runCommand; shows its commandOutput
}
enum SessionBanner: Equatable { case untrustedFolder, mcpNeedsAuth([String]), loginRequired(AgentKind), interrupted, unsupportedVersion(String), usageLimit(resetsAt: Date?)
    static func banners(for session: SessionInfo, lifecycle: SessionLifecycleState?, catalog: SessionCatalog?, usage: SubscriptionUsage?) -> [SessionBanner] }
```

- [ ] **Step 1: failing tests:** `session.drive == .terminal` shows `TerminalPane` and `TerminalHandoffBar`, hides the composer, and `returnFromTerminal` sends `.returnFromTerminal`; `openInTerminal` on an idle session sends `.openInTerminal(sessionId:, interrupt: false, proof:)` at once, on a working one only after `confirmOpenInTerminal()` with `interrupt: true`; from a laptop the message carries a presence proof (existing `PresenceSigner` path); `banners` returns `.untrustedFolder` for `restriction == .untrustedFolder`, `.mcpNeedsAuth(["cloudflare"])` for a `needsAuth` server, nothing for a healthy session; the MCP panel's "Sign in" sends `.runCommand(.mcpLogin(server:))` for Codex and shows "Sign in in terminal" for Claude; Background work's Stop sends `.runCommand(.stopTask(id:))`; "Rewind files to here" first sends `dryRun: true`.
- [ ] **Budget assertions (spec §8a):** ⌘T on an idle session sends `openInTerminal` with no confirmation step; the hand-off bar and the composer swap in one update when `drive` changes; a panel opens with its last known content at once and refreshes when `commandOutput` arrives (never an empty panel waiting on the host); a banner appearing does not change the conversation's scroll offset.
- [ ] **Step 2–4:** fail, implement, pass, snapshots, check. **Step 5:** Commit: `feat: terminal hand-off, banners and session panels`.

---

### Task U6: Keyboard and focus coordinator — after U2, U3, U4, U5

Spec §8a.3, §8a.4. One owner of focus and one table of shortcuts.

**Files:**
- Create: `Sources/MCUI/Model/Focus/FocusTarget.swift`, `FocusCoordinator.swift`, `KeyRouter.swift`, `ShortcutCatalog.swift`, `AppModel+Focus.swift`, `Sources/MCUI/Views/ShortcutOverlay.swift`, `Sources/MCUI/Views/Session/ApprovalHint.swift`, `Sources/MCUI/Views/FocusBinding.swift`
- Modify: `Model/KeyMap.swift`, `Model/AppModel+Intents.swift` (`handle`, `perform` delegate to `KeyRouter`; the old `a`/`d` list keys go), `Model/AppModel+SessionSwitch.swift`, `Views/Session/SessionView.swift`, `Views/Session/InlineApprovalCard.swift` (key hints, focus ring), `Views/RootView.swift`, `Views/Sidebar.swift`
- Test: `Tests/MCUITests/Feel/FocusCoordinatorTests.swift`, `KeyRouterTests.swift`, `ShortcutCatalogTests.swift`, `ApprovalFocusTests.swift`, `ShortcutOverlaySnapshotTests.swift`, `KeyboardTests.swift` (updated)

**Produces:**

```swift
public enum FocusTarget: Hashable, Sendable {
    case composer(sessionId: String), conversation(sessionId: String), approval(UUID), sidebar, terminal(sessionId: String)
    case transient(Transient)
    public enum Transient: Hashable, Sendable { case completion, palette, sheet(String), panel(SessionPanel), rewind, shortcuts }
}
public struct FocusCoordinator: Equatable, Sendable {              // a value; AppModel holds one
    public static let typingGrace: TimeInterval = 1.5
    public private(set) var current: FocusTarget
    public func opening(_ transient: FocusTarget.Transient) -> FocusCoordinator          // remembers `current`
    public func closing(_ transient: FocusTarget.Transient, exists: (FocusTarget) -> Bool) -> FocusCoordinator
    public func switching(to sessionId: String, drive: SessionDrive) -> FocusCoordinator
    public func approvalArrived(_ id: UUID, sessionId: String, lastTyped: Date?, draftIsEmpty: Bool, now: Date) -> (FocusCoordinator, hint: Bool)
    public func approvalResolved(_ id: UUID, exists: (FocusTarget) -> Bool) -> FocusCoordinator
    public func typed(printable: Bool) -> FocusCoordinator                                // list → composer, key kept
}
public struct Shortcut: Equatable, Identifiable, Sendable { public let id: String; public let keys: KeyInput; public let title: String; public let intent: KeyIntent; public let scope: Scope
    public enum Scope: Equatable, Sendable { case anywhere, session, composer, list, approvalCard, transient } }
public enum ShortcutCatalog { public static let all: [Shortcut]; public static func active(for focus: FocusTarget, session: SessionInfo?) -> [Shortcut]; public static func hint(for intent: KeyIntent) -> String? }
public enum KeyRouter {
    public static let doubleEscape: TimeInterval = 0.5
    public static func intent(for input: KeyInput, focus: FocusTarget, context: KeyContext, lastEscapeAt: Date?, now: Date) -> KeyIntent?
}
public struct KeyContext: Equatable, Sendable { public let turnRunning: Bool; public let draftIsEmpty: Bool; public let caretOnFirstLine: Bool; public let caretOnLastLine: Bool; public let caretAtEnd: Bool; public let completionOpen: Bool; public let pendingApproval: UUID?; public let offersSessionScope: Bool }
// KeyIntent adds: interrupt, openRewind, cycleMode, historyPrevious, historyNext, acceptCompletion, openPalette,
//   nextSession, previousSession, session(Int), approvalAllow, approvalDeny, approvalAllowForSession, jumpToApproval, toggleTerminal, showShortcuts
```

- [ ] **Step 1: failing tests:**

```swift
@Test func closingATransientReturnsFocusWhereItWas() {
    let f = FocusCoordinator(current: .conversation(sessionId: "a")).opening(.palette)
    #expect(f.current == .transient(.palette))
    #expect(f.closing(.palette, exists: { _ in true }).current == .conversation(sessionId: "a"))
}
@Test func aVanishedTargetFallsBackToTheComposer() {
    let f = FocusCoordinator(current: .approval(id)).opening(.sheet("rename"))
    #expect(f.closing(.sheet("rename"), exists: { $0 != .approval(id) }).current == .composer(sessionId: "a"))
}
@Test func anApprovalNeverStealsFocusFromTyping() {
    let typing = FocusCoordinator(current: .composer(sessionId: "a"))
    #expect(typing.approvalArrived(id, sessionId: "a", lastTyped: now - 0.4, draftIsEmpty: true, now: now) == (typing, hint: true))
    #expect(typing.approvalArrived(id, sessionId: "a", lastTyped: now - 10, draftIsEmpty: false, now: now) == (typing, hint: true))
    #expect(typing.approvalArrived(id, sessionId: "a", lastTyped: now - 10, draftIsEmpty: true, now: now).0.current == .approval(id))
}
@Test func anApprovalInAnotherSessionOnlyHints() { #expect(typing.approvalArrived(id, sessionId: "b", lastTyped: nil, draftIsEmpty: true, now: now).hint) }
@Test func resolvingAFocusedCardReturnsToTheComposer() { #expect(onCard.approvalResolved(id, exists: { _ in true }).current == .composer(sessionId: "a")) }
@Test func switchingFocusesTheComposerOrTheTerminal() {
    #expect(f.switching(to: "b", drive: .structured).current == .composer(sessionId: "b"))
    #expect(f.switching(to: "b", drive: .terminal).current == .terminal(sessionId: "b"))
}
@Test func escapeClosesFirstInterruptsSecondAndOtherwiseDoesNothing() {
    #expect(intent(.escape, focus: .transient(.palette), turnRunning: true) == .cancel)
    #expect(intent(.escape, focus: .composer(sessionId: "a"), turnRunning: true, completionOpen: true) == .cancel)
    #expect(intent(.escape, focus: .composer(sessionId: "a"), turnRunning: true) == .interrupt)
    #expect(intent(.escape, focus: .composer(sessionId: "a"), turnRunning: false) == nil)
}
@Test func doubleEscapeOpensRewindOnlyWhenIdleAndEmpty() {
    #expect(intent(.escape, focus: composer, turnRunning: false, draftIsEmpty: true, lastEscapeAt: now - 0.3) == .openRewind)
    #expect(intent(.escape, focus: composer, turnRunning: false, draftIsEmpty: true, lastEscapeAt: now - 0.6) == nil)
    #expect(intent(.escape, focus: composer, turnRunning: false, draftIsEmpty: false, lastEscapeAt: now - 0.3) == nil)
}
@Test func approvalKeysWorkOnlyOnAFocusedCard() {
    #expect(intent(.character("y"), focus: .approval(id)) == .approvalAllow)
    #expect(intent(.character("n"), focus: .approval(id)) == .approvalDeny)
    #expect(intent(.character("a"), focus: .approval(id), offersSessionScope: true) == .approvalAllowForSession)
    #expect(intent(.character("a"), focus: .approval(id), offersSessionScope: false) == nil)      // never a plain allow
    #expect(intent(.character("y"), focus: .composer(sessionId: "a")) == nil)                      // it is text
    #expect(intent(.character("a"), focus: .conversation(sessionId: "a")) == nil)                  // the old approve key is gone
}
@Test func planAndFormCardsAreNeverAllowedByY() { /* y on a plan or form card focuses its primary control; AppModel sends no decide */ }
@Test func historyKeysNeedTheCaretAtAnEdge() {
    #expect(intent(.up, focus: composer, caretOnFirstLine: true) == .historyPrevious)
    #expect(intent(.up, focus: composer, caretOnFirstLine: false) == nil)
    #expect(intent(.up, focus: composer, caretOnFirstLine: true, completionOpen: true) == nil)      // the list takes it
}
@Test func tabAndRightAcceptACompletion() { /* .tab → .acceptCompletion; .right with caretAtEnd → .acceptCompletion; .right mid-text → nil */ }
@Test func sessionKeysDoNotCollideWithAreas() {
    #expect(intent(.init(key: "1", modifiers: [.command]), focus: composer) == .showArea(.inbox))
    #expect(intent(.init(key: "1", modifiers: [.command, .option]), focus: composer) == .session(0))
    #expect(intent(.init(key: .tab, modifiers: [.control]), focus: composer) == .nextSession)
}
@Test func noTwoShortcutsShareKeysInOneScope() { #expect(ShortcutCatalog.collisions.isEmpty) }
@Test func everyHintNamesARoutableKey() {
    for shortcut in ShortcutCatalog.all { #expect(KeyRouter.intent(for: shortcut.keys, focus: sampleFocus(shortcut.scope), context: enabling(shortcut), lastEscapeAt: nil, now: now) == shortcut.intent) }
}
@Test func everyActionHasAKey() { #expect(Set(KeyIntent.userActions).subtracting(ShortcutCatalog.all.map(\.intent)).isEmpty) }
@Test func aPrintableKeyInTheListGoesToTheComposer() { #expect(onList.typed(printable: true).current == .composer(sessionId: "a")) }
```

Also: the overlay (`?` with the list focused, ⌘/ anywhere) lists exactly `ShortcutCatalog.active(for:session:)`, grouped by scope; a VoiceOver order test asserts the accessibility children of `SessionView` are header, banners, conversation, approval, composer; an approval arriving while typing posts a polite announcement (asserted through the injected announcer).

- [ ] **Step 2–4:** fail, implement, pass, snapshots (`shortcut-overlay`, `approval-hint`, `approval-card-key-hints`, light and dark), `scripts/check.sh`.
- [ ] **Step 5:** Commit: `feat: keyboard router and focus coordinator`.

### Task U7: Composer speed — optimistic echo, prompt history, drafts and carets — after U3

Spec §8a.1 (rows 1–2), §8a.3 (↑/↓), §8a.4 rule 3.

**Files:**
- Create: `Sources/MCUI/Model/Session/PromptHistory.swift`, `DraftStore.swift`, `OptimisticEcho.swift`, `AppModel+Drafts.swift`
- Modify: `Views/Session/ComposerEditor.swift` (caret and selection in and out; edge detection for history), `Model/Session/SentInputs.swift`, `Model/AppModel+Compose.swift`, `Model/Timeline/TimelineStore.swift` (accept a local row; replace it by id)
- Test: `Tests/MCUITests/Feel/PromptHistoryTests.swift`, `DraftStoreTests.swift`, `OptimisticEchoTests.swift`, `ComposerIsolationTests.swift`

**Consumes:** `ClientMessage.sendText(clientId:)` (F1); the drivers' user item id is the `clientId` (C2, X2).
**Produces:**

```swift
public struct PromptHistory: Equatable, Sendable {
    public static let limit = 200
    public func recording(_ text: String) -> PromptHistory                        // consecutive duplicates collapse
    public func seeded(from items: [TimelineItem]) -> PromptHistory               // user messages of the conversation, once
    public func previous(draft: String) -> (PromptHistory, text: String)?         // keeps the unsent draft at the bottom
    public func next() -> (PromptHistory, text: String)?
}
public struct Draft: Equatable, Sendable { public let text: String; public let selection: Range<Int>; public let mentions: [Mention] }
public struct DraftStore: Equatable, Sendable { public func setting(_ draft: Draft, for sessionId: String) -> DraftStore; public func draft(for sessionId: String) -> Draft; public func keeping(_ live: (String) -> Bool) -> DraftStore }
public enum OptimisticEcho {
    public static func item(clientId: UUID, text: String, at now: Date) -> TimelineItem      // id == clientId.uuidString.lowercased()
    public static let unconfirmedAfter: TimeInterval = 2
}
```

- [ ] **Step 1: failing tests:**

```swift
@Test func theBubbleAppearsBeforeTheHostAnswers() {
    let model = AppModel.connected(session: working)
    model.setComposerDraft("also do this", for: "a"); model.sendComposer()
    #expect(model.timeline(for: "a").visibleRows.last?.id == sent.clientId.uuidString.lowercased())
    #expect(model.outbox.count == 1)                               // one message; nothing waited for
}
@Test func theHostsItemReplacesTheEchoInPlace() {
    model.applyTimeline(sessionId: "a", items: [TimelineItem(id: echoId, at: hostTime, kind: .userMessage(text: "also do this"))], reset: false)
    #expect(model.timeline(for: "a").visibleRows.filter { $0.id == echoId }.count == 1)
    #expect(model.timeline(for: "a").rowIdentityChanges == 0)       // same row, no remove-and-insert
}
@Test func anEchoUnconfirmedForTwoSecondsSaysSo() { /* clock + 2.1 s → row.state == .sending; a `dropped` inputState → .dropped with "Send again" */ }
@Test func typingTouchesOnlyTheComposer() {
    let probe = InvalidationProbe(model)
    for character in "hello world" { model.type(character, in: "a") }
    #expect(probe.changed == [.draft("a")]); #expect(model.outbox.isEmpty)
}
@Test func upRecallsAndDownReturnsToTheDraft() {
    var h = PromptHistory().recording("one").recording("two")
    let (h1, t1) = try #require(h.previous(draft: "unsent")); #expect(t1 == "two")
    let (h2, t2) = try #require(h1.previous(draft: "two")); #expect(t2 == "one")
    #expect(h2.previous(draft: "one") == nil)
    let (h3, t3) = try #require(h2.next()); #expect(t3 == "two")
    #expect(try #require(h3.next()).text == "unsent")
}
@Test func historyIsPerSessionAndBounded() { /* 201 recordings → count 200, oldest gone; session b's history is empty */ }
@Test func switchingRestoresDraftCaretAndSelection() {
    model.setDraft(Draft(text: "half a thought", selection: 5..<9, mentions: []), for: "a")
    model.select(session: "b"); model.select(session: "a")
    #expect(model.draft(for: "a") == Draft(text: "half a thought", selection: 5..<9, mentions: []))
    #expect(model.focus.current == .composer(sessionId: "a"))
}
@Test func draftsOfRemovedSessionsAreDropped() { #expect(store.keeping { $0 == "a" }.draft(for: "b") == Draft(text: "", selection: 0..<0, mentions: [])) }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: instant composer with prompt history and per-session drafts`.

### Task U8: Streaming render performance — after U5 (parallel with U6, U7)

Spec §8a.2. The gate checks deterministic work counts; wall-clock limits carry 5× headroom (R19).

**Files:**
- Create: `Sources/MCUI/Model/Timeline/StreamingMarkdown.swift`, `RowHeightCache.swift`, `FrameCoalescer.swift`, `TimelineMemory.swift`, `Sources/MCUI/Model/Feel/FeelBudget.swift`, `FeelSignpost.swift`
- Modify: `Model/Timeline/MarkdownCache.swift`, `Model/Timeline/TimelineRow.swift`, `Model/AppModel+Timeline.swift` (`applyTimeline` through the coalescer; idle sessions trimmed to one window), `Views/Session/ConversationList.swift`, `Views/Session/MarkdownBlocksView.swift`, `Views/Session/Bubbles.swift`
- Create: `Tests/MCUITests/Feel/Support/PerfHarness.swift`, `LongConversation.swift`
- Test: `Tests/MCUITests/Feel/StreamingWorkTests.swift`, `StreamingTimingTests.swift`, `TimelineMemoryTests.swift`, `FrameCoalescerTests.swift`

**Produces:**

```swift
public enum FeelBudget {                                            // spec §8a.1–8a.2, in one place
    public static let frame: Duration = .microseconds(16_667)
    public static let applyUpdateMedian: Duration = .milliseconds(4), applyUpdateWorst: Duration = .milliseconds(8)
    public static let warmSwitch: Duration = .milliseconds(100), coldSwitch: Duration = .milliseconds(300)
    public static let paletteOpen: Duration = .milliseconds(50), filterKeystroke: Duration = .milliseconds(8)
    public static let approvalCard: Duration = .milliseconds(100), hostAnswer: Duration = .milliseconds(20), firstToken: Duration = .milliseconds(50)
    public static let clientBytesPerSession = 40 << 20
    public static var headroom: Int { get }                         // 5, or 1 when OCTOPOD_PERF_STRICT=1
}
public enum FeelSignpost { public static func interval<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T; public static func event(_ name: StaticString) }
struct StreamingMarkdown { mutating func update(_ text: String) -> (blocks: [MarkdownBlock], reparsed: Int) }   // only the open tail block is parsed again
struct RowHeightCache { mutating func height(for id: String, width: CGFloat, revision: Int, measure: () -> CGFloat) -> CGFloat; var measurements: Int { get } }
struct FrameCoalescer<Update> { mutating func push(_ update: Update, at now: Date); mutating func drain(at now: Date) -> [Update] }   // at most one drain per frame; later updates to one id replace earlier ones
// tests
struct PerfHarness { static func median(of runs: Int = 20, _ body: () -> Void) -> Duration; static func worst(of runs: Int = 20, _ body: () -> Void) -> Duration }
```

- [ ] **Step 1: failing tests:**

```swift
@Test func oneDeltaInvalidatesExactlyOneRow() {
    let model = LongConversation.model(items: 5_000, streaming: "m-last")
    let probe = RowProbe(model.timeline(for: "a"))
    model.applyTimeline(sessionId: "a", items: [LongConversation.grow("m-last", by: "more text ")], reset: false)
    #expect(probe.recomputedRows == ["m-last"])
    #expect(probe.visibleRowCount == 200)                           // windowed, whatever the total
}
@Test func onlyTheTailBlockIsParsedAgain() {
    var streaming = StreamingMarkdown()
    _ = streaming.update("# Title\n\nFirst paragraph.\n\nSecond par")
    #expect(streaming.update("# Title\n\nFirst paragraph.\n\nSecond paragraph grows").reparsed == 1)
    #expect(streaming.update("# Title\n\nFirst paragraph.\n\nSecond paragraph grows\n\n```swift\nlet a").reparsed == 2)   // the closed paragraph once, the new block
}
@Test func anOpenCodeFenceDoesNotRestyleEarlierBlocks() { /* blocks[0...1] are identical instances (cache hits == 2) */ }
@Test func finishedRowsAreMeasuredOnce() {
    var cache = RowHeightCache()
    for _ in 0..<50 { _ = cache.height(for: "r1", width: 600, revision: 1) { 44 } }
    #expect(cache.measurements == 1)
    _ = cache.height(for: "r1", width: 700, revision: 1) { 40 }; #expect(cache.measurements == 2)          // a new width measures again
}
@Test func updatesFasterThanTheDisplayCollapseToOnePerFrame() {
    var c = FrameCoalescer<TimelineItem>()
    for i in 0..<10 { c.push(grow("m1", i), at: t0 + Double(i) * 0.001) }
    #expect(c.drain(at: t0 + 0.012).isEmpty)                         // inside the frame
    #expect(c.drain(at: t0 + 0.017).map(\.id) == ["m1"])             // one update, the latest text
}
@Test func applyingAnUpdateAtTheCapFitsTheBudget() {
    let model = LongConversation.model(items: 5_000, streaming: "m-last")
    let median = PerfHarness.median { model.applyTimeline(sessionId: "a", items: [LongConversation.grow("m-last", by: "x")], reset: false) }
    #expect(median <= FeelBudget.applyUpdateMedian * FeelBudget.headroom)
}
@Test func costDoesNotGrowWithConversationLength() {
    let small = PerfHarness.median { apply(to: LongConversation.model(items: 200, streaming: "m")) }
    let large = PerfHarness.median { apply(to: LongConversation.model(items: 5_000, streaming: "m")) }
    #expect(large <= small * 3)                                      // a ratio: stable on any machine
}
@Test func twoThousandCharactersPerSecondStayUnderAFrame() {
    // 60 simulated frames; each receives the deltas of 16.7 ms (33 characters) and is applied once.
    let frames = PerfHarness.frames(60) { frame in model.applyFrame(LongConversation.deltas(frame)) }
    #expect(frames.max()! <= FeelBudget.frame * FeelBudget.headroom)
    #expect(frames.filter { $0 > FeelBudget.frame * 2 * FeelBudget.headroom }.isEmpty)
}
@Test func aSessionAtTheCapStaysUnderItsMemoryBudget() { #expect(TimelineMemory.bytes(of: LongConversation.model(items: 5_000, textBytes: 4_096).timeline(for: "a")) <= FeelBudget.clientBytesPerSession) }
@Test func anIdleSessionKeepsOnlyItsLastWindow() { /* clock + 10 min, other session selected → store.count == 200; reopening re-requests with `after` */ }
```

`ConversationList` uses stable row ids, `LazyVStack` in the existing window, no `GeometryReader` per row, and `.animation(nil)` on streamed text; a view test asserts the text view of a streaming row has no implicit animation transaction.

- [ ] **Step 2–4:** fail, implement, pass. Run the timing suite ten times in a loop (`for i in $(seq 10); do swift test --filter StreamingTimingTests || break; done`) to prove the thresholds are stable; `scripts/check.sh`.
- [ ] **Step 5:** Commit: `perf: streaming renders one row per delta at the cap`.

### Task U9: Motion and follow-tail — after U6, U8

Spec §8a.5.

**Files:**
- Create: `Sources/MCUI/Theme/Motion+Session.swift`, `Sources/MCUI/Views/Session/JumpToLatestPill.swift`, `Sources/MCUI/Views/Session/ArrivalTransition.swift`
- Modify: `Model/Timeline/TailFollower.swift`, `Views/Session/TailFollow.swift`, `Views/Session/CommandPaletteView.swift`, `MentionPickerView.swift`, `PlanApprovalCard.swift`, `FormCard.swift`, `InlineApprovalCard.swift`, `SessionBanners.swift`, `TerminalHandoffBar.swift`, `SessionView.swift` (transitions only)
- Test: `Tests/MCUITests/Feel/MotionTokenTests.swift`, `TailFollowerTests.swift` (extended), `MotionPolicyTests.swift`, `MotionSnapshotTests.swift`

**Produces:**

```swift
extension Motion {
    public enum Token: CaseIterable, Sendable { case bubbleArrive, cardArrive, cardResolve, paletteOpen, completionOpen, sessionSwitch, banner, jumpPill }
    public static func animation(_ token: Token, reduceMotion: Bool) -> Animation?
    public static func duration(_ token: Token, reduceMotion: Bool) -> TimeInterval
    public static func transition(_ token: Token, reduceMotion: Bool) -> AnyTransition
}
// TailFollower gains:
public static let followDistance: CGFloat = 40
public func scrolled(distanceFromBottom: CGFloat, byUser: Bool) -> TailFollower
public func contentGrew(by delta: CGFloat, aboveViewport: Bool) -> (TailFollower, scroll: ScrollAdjustment)   // .followToBottom, .offsetWithoutAnimation(delta), .none
public var showsJumpToLatest: Bool { get }
```

- [ ] **Step 1: failing tests:**

```swift
@Test func everyTokenIsShortAndInterruptible() {
    for token in Motion.Token.allCases {
        #expect((0.1...0.3).contains(Motion.duration(token, reduceMotion: false)))
        #expect(Motion.duration(token, reduceMotion: true) <= 0.1)
    }
    #expect(Motion.duration(.sessionSwitch, reduceMotion: false) <= 0.16)
}
@Test func reduceMotionRemovesScaleAndOffset() { for token in Motion.Token.allCases { #expect(Motion.transitionKind(token, reduceMotion: true) ⊆ [.opacity, .identity]) } }
@Test func aReaderIsNeverPulledDown() {
    let reading = TailFollower().scrolled(distanceFromBottom: 600, byUser: true)
    let (after, scroll) = reading.contentGrew(by: 120, aboveViewport: false)
    #expect(scroll == .none); #expect(after.showsJumpToLatest)
}
@Test func followingResumesOnlyNearTheBottom() {
    #expect(TailFollower().scrolled(distanceFromBottom: 41, byUser: true).isFollowing == false)
    #expect(TailFollower().scrolled(distanceFromBottom: 39, byUser: true).isFollowing)
    #expect(TailFollower().contentGrew(by: 30, aboveViewport: false).scroll == .followToBottom)
}
@Test func olderRowsLoadingAboveKeepTheReadLineStill() { #expect(reading.contentGrew(by: 900, aboveViewport: true).scroll == .offsetWithoutAnimation(900)) }
@Test func streamedTextCarriesNoAnimation() { #expect(MotionPolicy.animation(for: .streamedText, reduceMotion: false) == nil) }
@Test func keysTypedWhileThePaletteOpensAreKept() {
    model.perform(.openPalette); model.type("c"); model.type("o")          // before the 0.2 s spring ends
    #expect(model.palette.query == "co")
}
@Test func aSecondSwitchRedirectsTheFirst() { /* select b then c within 50 ms → focus .composer("c"); exactly one transition in flight */ }
```

- [ ] **Step 2–4:** fail, implement, pass, snapshots (`jump-to-latest`, reduced-motion variants of palette and card), check.
- [ ] **Step 5:** Commit: `feat: interruptible motion and a follow-tail that never yanks`.

### Task U10: Efficiency loops and latency budgets — after U6, U7, U9, I3

Spec §8a.1, §8a.6. Proves the chord counts and the interaction latencies end to end in the model, against a scripted host.

**Files:**
- Create: `Tests/MCUITests/Feel/Support/KeyScript.swift`, `LoopHarness.swift`
- Test: `Tests/MCUITests/Feel/KeystrokeLoopTests.swift`, `InteractionLatencyTests.swift`, `Tests/MCHostTests/Engine/HostLatencyTests.swift`
- Modify: `Sources/MCUI/Model/AppModel+SessionSwitch.swift`, `AppModel+NewSession.swift`, `Sources/MCHost/Engine/HostEngine+DriveEvents.swift` (signposts and fixes only, where a test fails)

**Produces (tests):** `struct KeyScript { static func run(_ chords: [KeyInput], typing: [String], on model: AppModel) -> (chords: Int, outbox: [ClientMessage]) }`; `LoopHarness` builds an `AppModel` on a scripted host with a virtual clock.

- [ ] **Step 1: failing tests** (one per row of spec §8a.6; the count is the assertion):

```swift
@Test func replyIsOneChord() { let r = loop(typing: ["fix the test"], chords: [.return]); #expect(r.chords == 1); #expect(r.outbox.last?.isSendText == true) }
@Test func replyWhileWorkingIsStillOneChord() { /* session .working; same; no interrupt and no local queue */ }
@Test func approveIsOneChord() { let r = loop(focus: .approval(id), chords: [.character("y")]); #expect(r.chords == 1); #expect(r.outbox == [.decide(id: id, verdict: .allow, message: nil)]) }
@Test func approveForSessionIsOneChord() { #expect(loop(focus: .approval(id), chords: [.character("a")]).outbox == [.decide(id: id, verdict: .allow, message: nil, scope: .session)]) }
@Test func denyWithANoteIsTwoChords() { #expect(loop(focus: .approval(id), chords: [.character("n"), .return], typing: ["not this file"]).chords == 2) }
@Test func jumpToTheWaitingSessionAndApproveIsTwoChords() { #expect(loop(chords: [.init(key: .return, modifiers: [.command]), .character("y")]).outbox.last == .decide(id: id, verdict: .allow, message: nil)) }
@Test func switchSessionIsOneChord() { #expect(loop(chords: [.init(key: .tab, modifiers: [.control])]).model.selectedSessionId == "b") }
@Test func startASessionIsTwoChords() { let r = loop(chords: [.init(key: "n", modifiers: [.command]), .return], typing: ["add a README"]); #expect(r.chords == 2); #expect(r.outbox.last?.isStartSession == true) }
@Test func slashCommandByPrefixIsThreeChords() { /* "/", "co", Tab, Return → sendText "/compact" */ }
@Test func mentionByPrefixIsTwoChords() { /* "@", "Host", Tab → draft has one Mention */ }
@Test func recallAndResendIsTwoChords() { /* ↑, Return → sendText with the previous prompt */ }
@Test func openInTerminalAndBackAreOneChordEach() { /* ⌘T idle → .openInTerminal(interrupt: false); ⌘T again → .returnFromTerminal */ }
@Test func rewindIsThreeChords() { /* Esc, Esc, Return → runCommand(.rewindFiles(itemId: lastUser, dryRun: true)) */ }
@Test func everyLoopOfTheSpecHasATest() { #expect(Set(EfficiencyLoops.specRows) == Set(KeystrokeLoopTests.covered)) }
```

Latency, on the virtual clock and with `PerfHarness`:

```swift
@Test func aWarmSwitchDrawsAndFocusesWithinBudget() {
    let elapsed = PerfHarness.median { model.select(session: "b") }          // b's timeline is cached
    #expect(elapsed <= FeelBudget.warmSwitch * FeelBudget.headroom)
    #expect(model.focus.current == .composer(sessionId: "b")); #expect(model.conversationPhase("b") == .rows)
    #expect(model.outboxSinceSwitch.allSatisfy { $0.isWatchTimeline })       // nothing waited for
}
@Test func aColdSwitchShowsASkeletonAndTakesTyping() { model.select(session: "never-opened"); #expect(model.conversationPhase("never-opened") == .loading); model.type("h"); #expect(model.draft(for: "never-opened").text == "h") }
@Test func thePaletteFiltersFiveHundredCommandsWithinBudget() { #expect(PerfHarness.median { _ = CommandPalette.rows(catalog: big, agent: .claude, query: "rev") } <= FeelBudget.filterKeystroke * FeelBudget.headroom) }
@Test func approvingResolvesTheCardBeforeTheHostAnswers() { model.perform(.approvalAllow); #expect(model.card(id)?.isResolving == true); #expect(model.focus.current == .composer(sessionId: "a")) }
// HostLatencyTests (scripted transport, virtual clock: the engine may not sleep or poll on these paths)
@Test func theFirstDeltaLeavesTheHostAtOnce() async throws { #expect(await h.virtualDelay(from: .agentLine("text_delta"), to: .clientMessage(\.isTimeline)) == .zero) }
@Test func laterDeltasLeaveAtMostEveryFiftyMilliseconds() async throws { #expect(await h.timelineMessages(during: .seconds(1), deltasPerSecond: 200) <= 21) }
@Test func anApprovalReachesClientsWithoutWaiting() async throws { #expect(await h.virtualDelay(from: .agentLine("can_use_tool"), to: .clientMessage(\.isDecisionCreated)) == .zero) }
@Test func aDecisionReachesTheAgentWithoutWaiting() async throws { #expect(await h.virtualDelay(from: .clientDecide, to: .written("control_response")) == .zero) }
```

- [ ] **Step 2–4:** fail; fix what fails in the listed files (a wait, a poll, an extra confirmation step); pass; `scripts/check.sh`.
- [ ] **Step 5:** Commit: `test: keystroke counts and latency budgets for the common loops`.

---

## Integration (after the tracks; `Sources/MCHost/Engine/**` and wiring)

### Task I1: Store, registry, engine pump, runtime — after F2, F4, F5, C3, X3

**Files:**
- Create: `Sources/MCHost/Engine/SessionRegistry.swift`, `HostEngine+Drive.swift`, `HostEngine+DriveEvents.swift`, `HostEngine+Shutdown.swift`, `OrphanReaper.swift`, `Sources/MCHost/Drive/AgentRuntime+Live.swift`, `Sources/MCHost/Store/Store+Drive.swift`
- Modify: `HostEngine.swift` (properties and `init`: add `registry`, `runtime`, `pending: PendingApprovals`, `handoff`, `limits`; `start(after:)`), `HostEngine+Sessions.swift` (`startSession`, `retire`, `remove`, `withSession` errors), `HostEngine+Events.swift`, `Resilience/HostEngine+Recovery.swift`, `Resilience/LaunchRecord.swift`, `Lifecycle/Store+Launch.swift`, `Store/Migrations.swift`, `Store/Store.swift`, `Sources/MCUI/App/HostRuntime.swift`, `HeadlessHost.swift`
- Delete (replace in place): `Engine/HostEngine+Lifecycle.swift`, `Resilience/HostEngine+TurnReconcile.swift`, `Timeline/BackgroundTaskWatch.swift`, `Engine/HostEngine+Background.swift` (rewritten inside `+DriveEvents`), their tests, and the `HookIntake` wiring in `HostRuntime` (the type itself goes in D1)
- Test: `Tests/MCHostTests/Engine/DriveEngineTests.swift`, `DriveRecoveryTests.swift`, `OrphanReaperTests.swift`, `SessionRegistryTests.swift`, `MigrationSequenceTests.swift` (extended), `Tests/MCHostTests/Support/EngineHarness.swift` (now builds the engine with `ScriptedRuntime`), `Tests/MCUITests/HostRuntimeTests.swift`

**Produces:**

```swift
struct SessionRegistry {                                       // owned by HostEngine
    mutating func insert(_ session: any AgentSession, pump: Task<Void, Never>, for sessionId: String) throws(RegistryError)   // .alreadyRunning
    func session(_ id: String) -> (any AgentSession)?; mutating func remove(_ id: String) -> (any AgentSession, Task<Void, Never>)?
    var liveIds: Set<String> { get }
}
extension HostEngine {
    func ensureRunning(_ session: SessionInfo) async throws(AgentFailure) -> any AgentSession    // spawn or resume on demand (R6)
    func handle(_ event: AgentEvent, from sessionId: String) async
    public func shutdownSessions(within limit: Duration = .seconds(10)) async
    func launchSpec(for session: SessionInfo, conversation: AgentLaunchSpec.Conversation) async throws(AgentFailure) -> AgentLaunchSpec
}
enum OrphanReaper {
    struct Probe: Sendable { var startTime: @Sendable (Int32) -> Date?; var executable: @Sendable (Int32) -> String?; var pgid: @Sendable (Int32) -> Int32?; var killGroup: @Sendable (Int32, Int32) -> Void }
    static func reap(_ recorded: [(sessionId: String, identity: ProcessIdentity, executable: String)], probe: Probe, log: @Sendable (String) -> Void) -> [String]
}
extension Store {
    func saveProcess(_ identity: ProcessIdentity?, executable: String?, sessionId: String) throws
    func recordedProcesses() throws -> [(sessionId: String, identity: ProcessIdentity, executable: String)]
    func setDrive(_ drive: SessionDrive, sessionId: String) throws; func setConversation(_ id: String, sessionId: String) throws
}
```

Migration (R12): one new step drops and recreates `sessions` (adds `drive`, `conversation_id`, `working_directory`, `effort`, `pid`, `pgid`, `process_started_at`, `process_executable`; drops `transcript_path`, `hooks_seen`), drops `session_launch`, and expires pending decisions.

- [ ] **Step 1: failing tests:**

```swift
@Test func startingASessionSpawnsHandshakesAndSendsThePrompt() async throws {
    let h = try await EngineHarness(scripts: ["claude": .fixture("claude/turn")])
    _ = await h.engine.handle(.startSession(projectPath: h.project, prompt: "Run echo hi", permissionMode: .rules, agent: .claude))
    let session = try #require(await h.sessions().first)
    #expect(session.status == .idle); #expect(session.drive == .structured)
    #expect(h.recorder.specs.first?.conversation == .new(id: session.id))
    #expect(await h.timelineIds(session.id) == ["u-1", "toolu_01", "m-1:0"])
}
@Test func aFailedHandshakeRollsTheSessionBack() async throws { /* script exits before the initialize reply → [.error("could not start session")]; no session; transport stopped */ }
@Test func secondStartForTheSameSessionIsRefused() async throws { /* two concurrent ensureRunning → one spawn (recorder.specs.count == 1) */ }
@Test func eventsBecomeSessionUpdates() async throws { /* metrics → SessionInfo.model/contextUsedPercent; turnEnded(completed) → .idle + AttentionPush .finished unless background work */ }
@Test func aCrashMarksTheSessionErroredAndExpiresItsDecisions() async throws
@Test func quittingStopsEveryProcessInParallelWithinTheLimit() async throws { /* 3 sessions; shutdownSessions → recorder.stops == 3; elapsed virtual time < 10 s */ }
@Test func relaunchInterruptsWorkingSessionsAndSpawnsNothing() async throws {
    let h = try await EngineHarness(restoring: [working("a"), idle("b")], cause: .hostCrash)
    #expect(await h.status("a") == .interrupted); #expect(await h.status("b") == .idle)
    #expect(h.recorder.specs.isEmpty)
    #expect(await h.timelineIds("a").last?.hasPrefix("notice-") == true)
}
@Test func resumingAnInterruptedSessionUsesResume() async throws { /* resumeSession("a") → spec.conversation == .resume(id: storedConversation) and history seeded first */ }
@Test func orphansAreKilledOnlyWhenEverythingMatches() {
    let killed = OrphanReaper.reap([("a", id(pid: 10, pgid: 10, started: t0), "/bin/claude"), ("b", id(pid: 11, pgid: 11, started: t0), "/bin/claude")],
        probe: probe(startTimes: [10: t0, 11: t0 + 60], executables: [10: "/bin/claude", 11: "/bin/claude"], pgids: [10: 10, 11: 11]), log: { _ in })
    #expect(killed == ["a"])                    // b's start time differs: a reused pid
}
@Test func theMigrationResetsSessionTablesAndKeepsResolvedDecisions() throws
@Test func hostRuntimeStartsWithoutAHookBinary() async throws { /* HostRuntime(paths:, …) no hookBinary parameter; start() succeeds; stop() calls shutdownSessions */ }
```

- [ ] **Step 2–4:** fail, implement, pass. Old engine tests that drove sessions through tmux fakes are rewritten on the scripted runtime or deleted with the extension they covered. `scripts/check.sh`.
- [ ] **Note:** in this task the runtime may still hand drivers a `SubprocessTransport`, quitting stops the processes, and a relaunch finds none. Task I6 swaps in `BrokerTransport`, makes quitting detach and replaces the relaunch tests above (`relaunchInterruptsWorkingSessionsAndSpawnsNothing`, `quittingStopsEveryProcess…`) with the re-attach ones. `OrphanReaper` is written here and re-pointed there.
- [ ] **Step 5:** Commit: `feat: the host drives sessions through AgentSession`.

### Task I2: Approvals wiring — after I1

**Files:**
- Create: `Sources/MCHost/Engine/HostEngine+Approvals.swift`, `HostEngine+Notify.swift` (the push helpers moved out of `+Hooks`)
- Modify: `HostEngine+Messages.swift` (`decide`, `decideChecked`, `answerQuestion` cases), `HostEngine+Phone.swift`, `HostEngine+Cleanup.swift`, `Store/Store+Questions.swift`
- Delete (replace in place): `Engine/HostEngine+Hooks.swift`, `HostEngine+Questions.swift`, `DecisionWaiters.swift` and their tests (`HostEngineHookPathTests`, `HostEngineQuestionTests`, `PhoneHookCwdTests`, …), rewritten below
- Test: `Tests/MCHostTests/Engine/ApprovalEngineTests.swift`, `QuestionEngineTests.swift`, `PlanApprovalEngineTests.swift`, `PhoneApprovalDriveTests.swift`

- [ ] **Step 1: failing tests:**

```swift
@Test func anEscalatedToolWaitsForTheUserThenAllowsExactlyOnce() async throws {
    let h = try await harness("claude/permission-allow")          // script expects one allow for request f1
    let pending = try #require(await h.pendingDecisions().first)
    #expect(await h.status(pending.sessionId) == .waitingOnMe)
    _ = await h.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil))
    _ = await h.engine.handle(.decide(id: pending.id, verdict: .deny, message: nil))      // the second decision changes nothing
    #expect(h.transport.unmetExpectations.isEmpty)
    #expect(h.transport.written.filter { $0["type"] == "control_response" }.count == 1)
}
@Test func aRuleAllowIsAnsweredWithoutAPendingRecord() async throws { /* Read inside project → resolved by .rule("read inside project"); pending empty */ }
@Test func aStoreFailureNeverAllows() async throws { /* store.insert throws → no control_response written; session not waiting */ }
@Test func interruptExpiresWhatWasPending() async throws {
    _ = await h.engine.handle(.interrupt(sessionId: id))
    #expect(await h.decision(pending.id).status == .expired)
    #expect(await h.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil)) == [.event(seq: h.lastSeq, .decisionResolved(expired))])
}
@Test func approveNeverAnswersAQuestion() async throws { #expect(await h.engine.handle(.decide(id: q.id, verdict: .allow, message: nil)) == [.error(HostEngine.answerInAppError)]) }
@Test func answersReachTheAgentAndSecretsStayOutOfTheStore() async throws
@Test func approvingAPlanCanSwitchTheMode() async throws { /* decide(.allow, switchMode: .acceptEdits) → allow + set_permission_mode acceptEdits */ }
@Test func thePhoneApprovesOnlyInsideTheCheckout() async throws { /* cwd inside → .decided; cwd outside or unknown → .notApprovable; deny always allowed */ }
@Test func codexBypassRecordsItsMcpAllows() async throws { /* resolved record decidedBy == .rule("bypass-mode") */ }
@Test func theSupervisorHasNoWayToAnswer() { /* SupervisorTools.all names contain no "decide"/"answer"; compile-time: AppReadTools has no engine.decide access */ }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: approvals over the protocol`.

### Task I3: Compose, commands, usage, lifecycle — after I1, I2, C4, X4

**Files:**
- Create: `Sources/MCHost/Engine/HostEngine+Compose.swift`, `HostEngine+Commands.swift`, `HostEngine+Usage.swift`, `HostEngine+Catalog.swift`, `SessionExport.swift`
- Modify: `HostEngine+Messages.swift` (dispatch of `sendText`, `cancelInput`, `interrupt`, `runCommand`, `setSessionMode`, `searchFiles`), `Lifecycle/HostEngine+AgentLifecycle.swift`, `Lifecycle/HostEngine+Relaunch.swift` (restart = stop + resume; model/effort = `apply`), `Lifecycle/HostEngine+Update.swift`, `Lifecycle/ModelCatalog.swift` (models from the catalog when known), `Lifecycle/AgentInventory.swift` (Codex version gate → `AgentStatus.usable`), `Engine/HostEngine+Presence.swift` (new messages that need proof)
- Delete (replace in place): `Engine/HostEngine+Send.swift`, `HostEngine+Interrupt.swift`, `HostEngine+StatusLine.swift`, `Lifecycle/ClaudeEffortSlider.swift`, `Lifecycle/LaunchFlags.swift`, `Health/CodexLimitsReader.swift`, their tests
- Test: `Tests/MCHostTests/Engine/ComposeEngineTests.swift`, `CommandEngineTests.swift`, `UsageEngineTests.swift`, `ModeSwitchEngineTests.swift`, `LifecycleDriveTests.swift`, `SessionExportTests.swift`

- [ ] **Step 1: failing tests:**

```swift
@Test func sendingToAColdSessionResumesItFirst() async throws { /* idle session without a process: sendText → spawn with .resume, then the user line */ }
@Test func aMessageDuringATurnIsInjectedAndReported() async throws { #expect(h.clientMessages.contains(.inputState(sessionId: id, clientId: c2, state: .delivered))) }
@Test func textIsValidatedBeforeItReachesTheAgent() async { /* > maxTextBytes → [.error("text too long")]; control characters → [.error("invalid characters")]; nothing written */ }
@Test func aTerminalSessionRefusesStructuredInput() async { #expect(await h.engine.handle(.sendText(sessionId: id, text: "x")) == [.error("this conversation is open in a terminal")]) }
@Test func switchingToBypassNeedsPresenceAndRestartsClaude() async throws {
    #expect(await remote.handle(.setSessionMode(sessionId: id, mode: .bypass, proof: nil)) == [.error(PresenceGate.required)])
    _ = await local.handle(.setSessionMode(sessionId: id, mode: .bypass))
    #expect(h.recorder.specs.last?.mode == .bypass); #expect(h.recorder.specs.last?.conversation == .resume(id: conversation))
}
@Test func commandsAnswerOnlyTheAskingClient() async throws { /* runCommand(.context) → that client gets .commandOutput(sessionId:, command: .context, output: .table(…)); others get nothing */ }
@Test func forkStartsANewSessionOnTheNewConversation() async throws
@Test func exportWritesAnArtifactInsideTheProject() async throws { #expect(output == .text("Exported to .octopod/exports/<name>.md")); /* file exists, under the checkout, text sanitized */ }
@Test func claudeLimitsBecomeSubscriptionUsage() async throws { #expect(h.events.contains(.usage(SubscriptionUsage(fiveHourPercent: 44, …)))) }
@Test func codexLimitsReachHealth() async throws { #expect(await h.engine.codexLimits()?.primary?.usedPercent == 12) }
@Test func anUnsupportedCodexIsUnusableWithAReason() async throws { /* inventory version 0.180.0 → AgentStatus.usable == false; startSession(codex) → [.error("Octopod supports Codex 0.172; this Mac has 0.180.0")] */ }
@Test func authRequiredFlagsEverySessionOfThatAgent() async throws
@Test func searchFilesIsRateLimitedPerClient() async throws { /* 30 queries in a second → the last answers [.error("slow down")] */ }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: composer, commands, usage and lifecycle over the drivers`.

### Task I4: Terminal hand-off — after I1 (parallel with I2, I5)

**Files:**
- Create: `Sources/MCHost/Engine/TerminalHandoff.swift`, `HostEngine+Handoff.swift`
- Modify: `Sessions/TmuxController.swift` (nothing removed yet; `start` is reused), `HostEngine+Messages.swift` (`openInTerminal`, `returnFromTerminal` cases), `HostEngine+Cleanup.swift` (the reconcile tick notices a terminal that ended)
- Test: `Tests/MCHostTests/Engine/TerminalHandoffTests.swift`, `HandoffEngineTests.swift`

**Produces:**

```swift
struct TerminalHandoff: Sendable {
    init(tmux: TmuxController, claude: @escaping @Sendable () async -> String?, codex: @escaping @Sendable () async -> String?)
    func command(for session: SessionInfo, conversationId: String) async throws(HandoffFailure) -> [String]
    func open(_ session: SessionInfo, conversationId: String, cwd: URL, env: [String: String], isDriven: Bool) async throws(HandoffFailure)
    func close(_ session: SessionInfo) async throws(HandoffFailure)
    func isOpen(_ session: SessionInfo) async -> Bool
}
enum HandoffFailure: Error, Equatable { case stillDriven, alreadyOpen, noConversation, agentMissing, tmux(String) }
```

- [ ] **Step 1: failing tests:**

```swift
@Test func openingStopsTheDriverBeforeTmuxStarts() async throws {
    _ = await h.engine.handle(.openInTerminal(sessionId: id, interrupt: false))
    #expect(h.order == ["driver.stop", "driver.exited", "tmux.new-session"])
    #expect(h.tmuxCommands.last?.suffix(3) == ["claude", "--resume", conversation])
    #expect(await h.session(id).drive == .terminal)
}
@Test func aWorkingSessionIsNotOpenedWithoutTheUsersInterrupt() async { #expect(await h.engine.handle(.openInTerminal(sessionId: id, interrupt: false)) == [.error("the session is working")]) }
@Test func theHandoffRefusesWhileADriverLives() async { await #expect(throws: HandoffFailure.stillDriven) { try await handoff.open(session, conversationId: c, cwd: cwd, env: [:], isDriven: true) } }
@Test func returningKillsTheWindowBeforeAnyResume() async throws { #expect(h.order.suffix(2) == ["tmux.kill-session", "tmux.list"]); #expect(await h.session(id).drive == .structured); #expect(h.recorder.specs.count == 1) }
@Test func aTerminalThatEndedByItselfReturnsOnTheNextTick() async throws
@Test func codexResumesByThreadId() async throws { #expect(command == [codexPath, "resume", threadId]) }
@Test func aRemoteClientNeedsPresenceToOpen() async
@Test func retireInTerminalStateKillsTheWindow() async throws
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: open a session in a terminal and return`.

### Task I5: Process sources for health, ports and sign-in — after I1 (parallel with I2, I4)

**Files:**
- Modify: `Health/HostEngine+Health.swift`, `Health/HealthSampler.swift`, `Ports/HostEngine+Ports.swift`, `Ports/PortScanner.swift` (root pids from a closure, not tmux), `Ports/HostEngine+SignIn.swift` (links from the session's recent output), `Lifecycle/LoginCoordinator.swift`, `Lifecycle/HostEngine+Login.swift` (Claude: `claude auth login` window; Codex: `CodexLogin.start`), `Sources/MCProtocol/Health.swift` (`tmuxSessionCount` → `agentProcessCount`, old key still decoded)
- Create: `Sources/MCHost/Engine/HostEngine+Processes.swift`, `Sources/MCHost/Drive/RecentOutput.swift`
- Delete (replace in place): `Lifecycle/LoginScreen.swift` and its tests
- Test: `Tests/MCHostTests/Engine/ProcessSourceTests.swift`, `SignInDriveTests.swift`, `LoginDriveTests.swift`, `HealthMonitorTests.swift` (updated), `PortScannerTests.swift` (updated)

**Produces:** `extension HostEngine { func rootPIDs(of sessionId: String) async -> [Int32] }` (the transport's pid, or the tmux pane's in terminal state); `struct RecentOutput { mutating func append(_ text: String); func text(maxBytes: Int = 16 << 10) -> String }`.

- [ ] **Step 1: failing tests:** `rootPIDs` returns `[4242]` for a driven session, the pane pids for a terminal one and `[]` for a cold one; the port scanner finds a listener under pid 4242's tree; a command output delta containing `http://localhost:8976/callback?…` yields a `SignInLink` for that port and one without a listening port yields none; `beginLogin(.codex)` answers `loginPrompt(agent: .codex, url:, userCode: nil, …)` from `account/login/start` and `loginCompleted` on the notification; `beginLogin(.claude)` starts the window `login-claude` running `[claudePath, "auth", "login"]` and completes when the inventory's auth probe turns true; nothing in this task types into or reads a pane.
- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: health, ports and sign-in without tmux panes`.

### Task I6: Durable sessions — scan, re-attach, restore, detach on quit — after I1, I2, B2, B3, C5, X5

Spec §6a.2. This replaces I1's "recover" and "quit" behaviour.

**Files:**
- Create: `Sources/MCHost/Engine/HostEngine+Durability.swift`, `HostEngine+Reattach.swift`, `Sources/MCHost/Drive/AgentRuntime+Broker.swift`, `Sources/MCHost/Engine/ReplayGate.swift`
- Modify: `Engine/HostEngine+Drive.swift` (transports are `BrokerTransport`s; checkpoints after `isCheckpoint` events; `pinHandshake` after `ready`), `Engine/HostEngine+DriveEvents.swift` (replay marks), `Engine/HostEngine+Approvals.swift` (re-bind by request id; send a resolved-but-unsent answer once), `Engine/HostEngine+Shutdown.swift` (`detachSessions`), `Resilience/HostEngine+Recovery.swift`, `Engine/OrphanReaper.swift` (input from `BrokerScan.dead.agentAlive`), `Engine/HostEngine+Handoff.swift` (stop the broker, wait for `final`), `Sources/MCUI/App/HostRuntime.swift` (install the broker binary; `stop()` detaches), `Engine/HostEngine+Housekeeping` scope (journals are not "leftovers")
- Test: `Tests/MCHostTests/Engine/DurabilityEngineTests.swift`, `ReattachApprovalTests.swift`, `ReplayGateTests.swift`, `DrainTests.swift`, `Tests/MCUITests/HostRuntimeTests.swift` (updated)

**Produces:**

```swift
extension HostEngine {
    func reattachSessions() async                               // start-up steps 1–6 of spec §6a.2
    public func detachSessions() async                          // quit: close sockets, stop nothing
    func drain(_ scan: BrokerScan) async                        // incompatible broker: SIGTERM by identity, collect, mark interrupted
}
struct ReplayGate { mutating func begin(_ sessionId: String); mutating func end(_ sessionId: String); func suppressesSideEffects(_ sessionId: String) -> Bool }
```

- [ ] **Step 1: failing tests** (the harness runs real `AgentBroker`s in-process on a temp data root with scripted agents, and "restarts the host" by building a second `HostEngine` on the same store and root):

```swift
@Test func aTurnSurvivesAHostRestartWithNothingLostOrDoubled() async throws {
    let h = try await DurableHarness(agent: .fixture("claude/long-turn"))       // emits 200 items over virtual time
    try await h.startSession(prompt: "go"); await h.agentEmits(upTo: 80)
    await h.killHost()                                                           // no detach, no cleanup: a crash
    await h.agentEmits(upTo: 200)                                                // the agent ran on meanwhile
    let second = try await h.startHost()
    #expect(await second.timelineIds(h.sessionId) == h.expectedIds(1...200))     // every row, in order, once
    #expect(await second.status(h.sessionId) == .idle)
    #expect(h.agentStdinLines(matching: "initialize").count == 1)
}
@Test func anOpenApprovalSurvivesAndIsAnsweredExactlyOnce() async throws {
    let pending = try #require(await h.first.pendingDecisions().first); await h.killHost()
    let second = try await h.startHost()
    #expect(await second.pendingDecisions().map(\.id) == [pending.id])           // the same record, not a new one
    #expect(await second.status(h.sessionId) == .waitingOnMe)
    _ = await second.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil))
    #expect(h.agentStdinLines(matching: "control_response").count == 1)
}
@Test func aDecisionMadeButNotDeliveredIsDeliveredAfterTheRestart() async throws {
    h.failNextBrokerWrite()                                                      // decided in the store; the host dies before `written`
    _ = await h.first.engine.handle(.decide(id: pending.id, verdict: .deny, message: "no")); await h.killHost()
    _ = try await h.startHost()
    #expect(h.agentStdinLines(matching: "control_response") == [denyLine("no")])
}
@Test func replayedEventsSendNoPushesAndNoNotifications() async throws { #expect(h.ntfy.sent.count == countBeforeRestart); #expect(h.secondHostEvents.filter(\.isDecisionCreated).isEmpty) }
@Test func eventsAfterTheReplayBehaveNormally() async throws { await h.agentEmits(turnEnd); #expect(h.ntfy.sent.last?.contains("finished") == true) }
@Test func quittingDetachesAndStopsNothing() async throws { await h.first.engine.detachSessions(); #expect(await h.brokerIsRunning); #expect(await h.agentIsRunning) }
@Test func endingASessionStopsItsBrokerAndRemovesItsJournal() async throws { _ = await h.first.engine.handle(.retire(sessionId: id)); #expect(!h.folderExists(id)); #expect(!(await h.brokerIsRunning)) }
@Test func aDeadBrokersJournalIsCollectedAndTheSessionIsInterrupted() async throws {
    await h.killBroker(leavingAgent: true); let second = try await h.startHost()
    #expect(await second.status(id) == .interrupted); #expect(await second.timelineIds(id).last?.hasPrefix("notice-") == true)
    #expect(h.reaped == [h.agentIdentity]); #expect(!h.folderExists(id))
}
@Test func aLiveBrokerIsNeverReaped() async throws { _ = try await h.startHost(); #expect(h.reaped.isEmpty) }
@Test func aBrokerWithoutASessionIsStoppedAndRemoved() async throws
@Test func anIncompatibleBrokerIsDrainedAndTheSessionResumesUnderANewOne() async throws {
    h.brokerAnswers(.unsupported(protocols: [0])); let second = try await h.startHost()
    #expect(h.signals == [.term(h.brokerIdentity)]); #expect(await second.status(id) == .interrupted)
    _ = await second.engine.handle(.resumeSession(sessionId: id)); #expect(h.launches.last?.agent.arguments.contains("--resume") == true)
}
@Test func afterARebootSessionsAreColdAndResumeLazily() async throws { /* no agents folder: working → .interrupted, idle stays idle, no launch until the first send */ }
@Test func checkpointsFollowFinishedTurns() async throws { /* turnEnded with nothing open → broker received checkpoint(seq of that record); with an approval open → none */ }
@Test func aSecondHostCannotStealALiveSession() async throws { /* the HostLock already forbids it; if it happens the broker says busy and the session shows "in use by another Octopod" */ }
@Test func openInTerminalWaitsForTheBrokersFinalJournal() async throws { #expect(h.order == ["broker.stop", "broker.final", "tmux.new-session"]) }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `feat: sessions survive the app — re-attach and restore at start`.

---

## Reliability track (spec §7a)

### Task N1: The MacBook's link — resync without loss or duplicates — after I3, U7, U8

**Files:**
- Create: `Sources/MCUI/Model/Session/HeldSends.swift`, `Sources/MCUI/Views/ReconnectChip.swift`, `Sources/MCHost/Engine/RecentInputs.swift`, `Tests/MCUITests/Support/FlakyHost.swift`
- Modify: `Sources/MCClient/HostConnection.swift`, `Sources/MCUI/Model/AppModel+Offline.swift`, `AppModel+Timeline.swift` (`syncWatch` resumes with `after`; a `reset` keeps scroll position and optimistic rows), `Model/AppModel+Compose.swift`, `Views/ConnectionView.swift`, `Views/Session/SessionView.swift` (composer stays enabled, R26), `Sources/MCHost/Engine/HostEngine+Compose.swift` (a repeated `clientId` is acknowledged, not sent again)
- Test: `Tests/MCUITests/Reliability/LinkResyncTests.swift`, `HeldSendsTests.swift`, `ReconnectChipTests.swift`, `Tests/MCHostTests/Engine/RecentInputsTests.swift`, `Tests/MCClientTests/ReconnectReplayTests.swift`

- [ ] **Step 1: failing tests:**

```swift
@Test func rowsAfterADropAreIdenticalToAnUninterruptedRun() async throws {
    let control = try await run(script: "claude/long-turn", link: .steady)
    let dropped = try await run(script: "claude/long-turn", link: .drops(at: [0.3, 0.6, 0.9], for: 2.0))   // three drops mid-stream
    #expect(dropped.rows.map(\.id) == control.rows.map(\.id)); #expect(dropped.rows.map(\.text) == control.rows.map(\.text))
}
@Test func reconnectingAsksOnlyForWhatIsMissing() { #expect(model.outbox.last == .watchTimeline(sessionId: "a", after: lastSeenId)) }
@Test func aResetKeepsTheScrollPositionAndTheUnconfirmedBubble() { /* reset with 300 items while reading row 120 and one echo pending → anchor row unchanged; echo still last */ }
@Test func typingAndSendingWorkWhileDisconnected() {
    link.drop(); model.setComposerDraft("one", for: "a"); model.sendComposer(); model.setComposerDraft("two", for: "a"); model.sendComposer()
    #expect(model.held(for: "a").map(\.text) == ["one", "two"]); #expect(model.composerState("a") == .live)
    link.restore()
    #expect(model.outbox.suffix(2).map(\.sendTextBody) == ["one", "two"])                                   // in order, with their clientIds
}
@Test func aMessageSentJustBeforeTheDropIsNotSentTwice() async throws {
    // The client never saw the confirmation, so it resends the same clientId; the host has it already.
    #expect(await h.engine.handle(.sendText(sessionId: id, text: "x", clientId: c)) == [])
    #expect(await h.engine.handle(.sendText(sessionId: id, text: "x", clientId: c)) == [.inputState(sessionId: id, clientId: c, state: .delivered)])
    #expect(h.agentUserLines.count == 1)
}
@Test func aDecisionSentTwiceAcrossAReconnectAnswersOnce() async throws { #expect(h.agentStdinLines(matching: "control_response").count == 1) }
@Test func heldSendsAreBoundedAndCancellable() { /* 51st held message is refused with "Too many messages are waiting for the Studio"; cancel removes one */ }
@Test func theChipIsQuietAndLate() {
    link.drop(); #expect(model.reconnectChip == nil); clock.advance(0.9); #expect(model.reconnectChip == nil)
    clock.advance(0.2); #expect(model.reconnectChip == .reconnecting)
    link.restore(); #expect(model.reconnectChip == nil); #expect(model.toasts.isEmpty); #expect(model.focus.current == focusBefore)
}
@Test func wakeAndNetworkChangeReconnectAtOnce() { /* existing ReconnectTriggers: didWake / pathChanged → attempt without waiting out the backoff */ }
@Test func pendingApprovalsAreTheSameCardsAfterAReconnect() { /* snapshot pending == before; the focused card stays focused; no arrival animation */ }
```

- [ ] **Step 2–4:** fail, implement, pass, snapshots (`reconnect-chip`, `held-send`), check. **Step 5:** Commit: `feat: the client resyncs after any link drop without losing or doubling rows`.

### Task N2: Remote efficiency — appended deltas, squashing, adaptive coalescing, compression — after I1, U7, U8, N1 (before D1)

Spec §8a.1 (MacBook columns), §8a.7, R25. Takes over `Messages.swift` from F1 (which has merged) for one additive case.

**Files:**
- Create: `Sources/MCHost/Engine/OutboxSquash.swift`, `Sources/MCHost/Timeline/DeltaPacer.swift`, `Tests/MCHostTests/Support/DegradedLink.swift` (a `ByteChannel`/outbox wrapper with latency, a bandwidth cap and stalls that stand for loss, on the virtual clock)
- Modify: `Sources/MCProtocol/Messages.swift` (add `ServerMessage.timelineAppend(sessionId: String, itemId: String, offset: Int, text: String)`; older clients skip it and get the complete item at the end), `Sources/MCHost/Engine/ClientOutbox.swift`, `Sources/MCHost/Timeline/TimelineService.swift` (per-watcher pacing, append vs replace), `Sources/MCUI/Model/Timeline/TimelineStore.swift` + `AppModel+Timeline.swift` (apply an append; ask again on an offset mismatch), `Sources/MCClient/Network/SSHOptions.swift` (`Compression=yes` on the control channel only)
- Test: `Tests/MCHostTests/Engine/OutboxSquashTests.swift`, `DeltaPacerTests.swift`, `DegradedLinkTests.swift`, `Tests/MCUITests/Reliability/TimelineAppendTests.swift`, `Tests/MCClientTests/SSHOptionsTests.swift` (updated), `Tests/MCProtocolTests/StructuredWireTests.swift` (one test added)

**Produces:**

```swift
struct DeltaPacer { static let fastest: TimeInterval = 0.05, slowest: TimeInterval = 0.25
    mutating func interval(backlog: Int) -> TimeInterval        // 0 queued → 0.05; grows with the client's backlog; shrinks when it drains
}
enum OutboxSquash { static func enqueue(_ message: ServerMessage, into queue: inout [ServerMessage]) }   // a newer update to an item replaces an unsent older one; appends to one item merge; decisions and input states are never squashed and go first
```

- [ ] **Step 1: failing tests:**

```swift
@Test func aLongAnswerCostsItsLengthNotItsSquare() async throws {
    let bytes = try await bytesSent(streaming: 20_000 /* characters */, deltasPerSecond: 20, link: .steady)
    #expect(bytes <= 20_000 * 3)                                  // was ~20_000² / 2 with whole-item resends
}
@Test func appendsMergeAndReplaceStaleOnesInTheQueue() {
    var q: [ServerMessage] = []
    OutboxSquash.enqueue(.timelineAppend(sessionId: "a", itemId: "m", offset: 0, text: "He"), into: &q)
    OutboxSquash.enqueue(.timelineAppend(sessionId: "a", itemId: "m", offset: 2, text: "llo"), into: &q)
    #expect(q == [.timelineAppend(sessionId: "a", itemId: "m", offset: 0, text: "Hello")])
}
@Test func decisionsOvertakeQueuedText() { /* queue: 5 appends, then decisionCreated → first out is decisionCreated */ }
@Test func aSlowClientGetsFewerLargerUpdatesAndNoBacklog() async throws {
    let link = DegradedLink(rtt: .milliseconds(150), loss: 0.01, kbps: 256)
    let r = try await stream(seconds: 30, charactersPerSecond: 2_000, over: link)
    #expect(r.maxQueuedMessages <= 8); #expect(r.updatesPerSecond >= 4); #expect(r.finalText == r.expectedText)
    #expect(r.p95(.firstTokenOnScreen) <= .milliseconds(450)); #expect(r.p95(.approvalCardOnScreen) <= .milliseconds(500))
}
@Test func theSameStreamOnAGoodLinkStaysFast() async throws { /* rtt 20 ms: updatesPerSecond >= 20; median firstToken <= 65 ms */ }
@Test func thePacerWidensAndNarrows() { var p = DeltaPacer(); #expect(p.interval(backlog: 0) == 0.05); #expect(p.interval(backlog: 50) == 0.25); #expect(p.interval(backlog: 0) == 0.05) }
@Test func aClientThatMissesAnAppendRepairsItself() {
    model.apply(.timelineAppend(sessionId: "a", itemId: "m", offset: 7, text: "x"))          // it holds 5 characters
    #expect(model.outbox.last == .watchTimeline(sessionId: "a", after: idBefore("m"))); #expect(model.text(of: "m") == "Hello")
}
@Test func anOlderClientStillGetsTheWholeItemAtTheEnd() async throws { /* a watcher without the feature: no timelineAppend, the complete item once it finishes, and a replace at most every 250 ms meanwhile */ }
@Test func localInteractionsDoNotDependOnTheLink() { /* with DegradedLink: keypress, echo, warm switch, palette open all complete with the link fully stalled */ }
@Test func onlyTheControlChannelIsCompressed() { #expect(SSHOptions.control(…).arguments.contains("Compression=yes")); #expect(!SSHOptions.forward(…).arguments.contains("Compression=yes")) }
```

- [ ] **Step 2–4:** fail, implement, pass, check. **Step 5:** Commit: `perf: streaming over a slow link — appended deltas, squashing and pacing`.

### Task N3: Failures the user can see through — after I6 (parallel with N1, N2)

Spec §7a rows 5–9.

**Files:**
- Create: `Sources/MCHost/Engine/HostEngine+Failures.swift`, `Sources/MCHost/Engine/CrashLoop.swift`, `Sources/MCHost/Drive/SleepSafeClock.swift`
- Modify: `Agents/Claude/Stream/ClaudeSession+Control.swift`, `Agents/Codex/AppServer/RPCCorrelator.swift` (timeouts on `SleepSafeClock`), `Resilience/KeepAwake.swift` (busy while any attached session has a running turn), `Attention/AttentionPush.swift` (kinds: paused for disk, agent crashed), `Sources/MCUI/Views/Session/SessionBanners.swift` (`.paused(reason)`, `.crashed`)
- Test: `Tests/MCHostTests/Engine/AgentCrashTests.swift`, `LogoutTests.swift`, `RateLimitTests.swift`, `DiskFullEngineTests.swift`, `SleepWakeTests.swift`, `CrashLoopTests.swift`, `Tests/MCUITests/Reliability/FailureBannerTests.swift`

- [ ] **Step 1: failing tests:**

```swift
@Test func aCrashKeepsTheConversationAndOffersResume() async throws {
    await h.agentCrashes(signal: SIGSEGV)
    #expect(await h.status(id) == .errored); #expect(await h.timelineIds(id) == idsBeforeCrash + ["notice-1"])
    #expect(await h.pendingDecisions().isEmpty); #expect(!h.folderExists(id))
    _ = await h.engine.handle(.resumeSession(sessionId: id)); #expect(h.launches.last?.agent.arguments.contains("--resume") == true)
}
@Test func threeCrashesInAMinuteStopAutomaticResuming() { var loop = CrashLoop(); #expect(loop.note(at: t0)); #expect(loop.note(at: t0 + 10)); #expect(!loop.note(at: t0 + 20)); #expect(loop.note(at: t0 + 100)) }
@Test func aLogoutFlagsEverySessionOfThatAgentAndClearsAfterSignIn() async throws {
    await h.agentEmits(authenticationFailed)
    #expect(await h.lifecycle(id).needsLogin); #expect(await h.lifecycle(otherClaudeSession).needsLogin); #expect(!(await h.lifecycle(codexSession).needsLogin))
    await h.inventoryReports(.claude, loggedIn: true); #expect(!(await h.lifecycle(id).needsLogin))
    _ = await h.engine.handle(.sendText(sessionId: id, text: "continue")); #expect(h.launches.count == launchesBefore)   // same process, no restart
}
@Test func aRateLimitFailsTheTurnWithItsResetTimeAndRetriesNothing() async throws {
    await h.agentEmits(rateLimitRejected(resetsAt: reset), thenResult: .error)
    #expect(await h.status(id) == .idle); #expect(h.events.contains(.usage(SubscriptionUsage(fiveHourPercent: 100, fiveHourResetsAt: reset, …))))
    try await clock.advance(by: .seconds(3_600)); #expect(h.agentUserLines.count == userLinesBefore)
}
@Test func aFullDiskPausesSessionsSaysWhyAndRecovers() async throws {
    h.brokerReports(.degraded(reason: .diskFull))
    #expect(await h.timelineIds(id).last == "notice-1"); #expect(h.ntfy.sent.last?.contains("disk is full") == true)
    #expect(await h.engine.handle(.sendText(sessionId: id, text: "x")) == [.error("The Studio's disk is full. Sessions are paused.")])
    h.brokerReports(.recovered); #expect(await h.engine.handle(.sendText(sessionId: id, text: "x")) == [])
}
@Test func theHostKeepsRunningWhenItsOwnStoreCannotWrite() async throws { /* store.append throws SQLITE_FULL → no allow sent, sessions keep streaming to clients, one error event, no crash */ }
@Test func sleepDoesNotFireRequestTimeouts() async throws {
    let pending = Task { try await session.apply(.model("opus")) }
    clock.sleepSystem(for: .seconds(3_600)); clock.advanceAwake(by: .seconds(1)); h.agentAnswers(setModel)
    #expect(try await pending.value == ())
}
@Test func theStudioStaysAwakeWhileATurnRuns() async throws { #expect(await h.keepAwake.isHeld); await h.agentEmits(turnEnd); #expect(!(await h.keepAwake.isHeld)) }
@Test func bannersNameTheFailure() { #expect(SessionBanner.banners(for: pausedSession, …) == [.paused(.diskFull)]); #expect(SessionBanner.banners(for: crashed, …) == [.crashed]) }
```

- [ ] **Step 2–4:** fail, implement, pass, snapshots (`banner-paused`, `banner-crashed`), check. **Step 5:** Commit: `feat: crashes, logouts, limits, a full disk and sleep are survivable and visible`.

### Task N4: Soak and the terminal-parity acceptance script — after I6, N1, N2, N3, D2, D3 (parallel with Z1)

Spec §7a rows 10 and the acceptance script.

**Files:**
- Create: `Tests/MCHostTests/Soak/SoakTests.swift`, `Tests/MCHostTests/Soak/LoadAgent.swift`, `Tests/MCUITests/Reliability/ClientSoakTests.swift`, `scripts/soak.sh` (opt-in `OCTOPOD_SOAK=1`: two hours at real speed with `fake-agent.py`, the built app headless, a client through `mc-relay`; samples RSS, journal size and row counts every minute and fails on a threshold), `scripts/terminal-parity.sh`, `docs/notes/terminal-parity-workflows.md`

- [ ] **Step 1: failing soak tests** (compressed virtual time; in the gate):

```swift
@Test func eightHoursOfTurnsStayWithinEveryCap() async throws {
    let r = try await Soak.run(turns: 2_000, itemsPerTurn: 12, deltasPerItem: 150, approvalsEvery: 25, hostRestartsEvery: 400, linkDropsEvery: 150)
    #expect(r.lostRows == 0); #expect(r.duplicatedRows == 0); #expect(r.answersWritten == r.decisionsMade)
    #expect(r.maxJournalBytes <= 64 << 20 + 8 << 20); #expect(r.maxHostTimelineBytes <= 32 << 20); #expect(r.maxClientBytes <= FeelBudget.clientBytesPerSession)
    #expect(r.openCorrelatorEntriesAtEnd == 0); #expect(r.pendingApprovalsAtEnd == 0); #expect(r.heldSendsAtEnd == 0)
    #expect(r.lastTurnApplyMedian <= r.firstTurnApplyMedian * 2)             // no slowdown with age
}
@Test func twentySessionsAtOnceDoNotStarveEachOther() async throws { /* 20 scripted sessions streaming: every session's p95 host delay from agent line to client message == .zero on the virtual clock; no session's outbox exceeds its bound */ }
```

- [ ] **Step 2: `scripts/terminal-parity.sh`.** With fakes by default (`fake-agent.py` as `claude` and `codex`), the built bundle headless on a temp root and private tmux server, and **every client line sent through `mc-relay`** (the MacBook's path). It runs each workflow of `terminal-parity-workflows.md` and compares the final timeline dump with a control run, byte for byte:
  1. start with a prompt; reply; reply while working (inject / steer); interrupt; resend from history
  2. approve; deny with a note; approve for the session; answer a question; approve a plan; an approval that waits ten minutes
  3. cycle the mode; switch model and effort; a passthrough slash command; an `@` mention; compact; a background task finishing by itself
  4. **quit the host mid-turn** and start it again; **`kill -9` the host with an approval open**, start it, approve
  5. **replace the app bundle** (a second build) while a turn runs, start the new host: the old broker is re-attached
  6. drop the relay connection three times mid-stream; send while disconnected
  7. the agent crashes; resume. The agent reports logged out; sign in (fake); continue. A rate limit; continue after
  8. fill the journal's volume (a tiny disk image), free it: paused, then continued, nothing lost
  9. open in terminal, type in the TUI (fake), return; resume a saved conversation; rewind; fork; end the session
  Pass = every workflow completes and `lost == 0 && duplicated == 0` for rows, sent messages and decisions. `OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live --host <studio>` runs workflows 1–4, 6 and 9 from the MacBook against the real CLIs with Haiku and a read-only Codex turn, in a scratch project, and checks the global configs' md5 before and after.
- [ ] **Step 3:** soak tests pass in the gate; `scripts/terminal-parity.sh` passes locally; `scripts/check.sh`.
- [ ] **Step 4:** Commit: `test: soak and the terminal-parity acceptance script`.

---

## Deletion

Each deletion task ends with `swift build`, `swift test` and `scripts/check.sh`. A file listed here that an earlier task already removed is simply absent; a listed file that is still referenced is a bug in an earlier task, not a reason to keep it.

### Task D1: Delete the dead host engine — after I2–I6 and N2 (parallel with D3)

- [ ] **Step 1:** `git rm` in `Sources/MCHost/`:
  - `Sessions/`: `KeystrokeQueue.swift`, `ClaudeInputBox.swift`, `IdlePrompt.swift`, `DialogWatcher.swift`, `DialogTable.swift`, `CodexDialog.swift`, `WorkerSettings.swift`, `ClaudeCommand.swift`, `CodexCommand.swift`
  - `Engine/`: `HookIntake.swift`, `HostEngine+CodexHook.swift`, `HostEngine+Dialogs.swift`, `HostEngine+Trust.swift`, `HostPaths+Orphans.swift` (orphan settings files)
  - `Lifecycle/`: `TmuxController+Respawn.swift`
  - `Resilience/`: `ResumeCommand.swift`
  - `Agents/Claude/`: `ClaudeBackgroundTasks.swift`, `ClaudeTurnEnd.swift`
  - `Agents/Codex/`: `CodexRolloutParser.swift`, `CodexRecord.swift`, `CodexItemMapper.swift`, `CodexFileChangeMapper.swift`, `CodexText.swift`, `CodexJSON.swift` (keep `CodexDiffStats.swift`, used by X2)
  - `Timeline/`: `CodexRolloutPath.swift` only if `ConversationIndex` does not use it
- [ ] **Step 2:** edit down:
  - `Sessions/TmuxController.swift`: remove `sendText`, `sendNow`, `sendCommand`, `interrupt`, `withKeyboard`, `PaneKeyboard`, `typeText`, `pressKey(s)`, `screen`, `capture`, `paneWidth`, `TmuxKey`, `keystrokes`, `enterDelay`, `bufferName`. Keep `start`, `kill`, `list`, `panePIDs`, `relock`, the lockdown and the environment scrub.
  - `Sessions/TmuxLockdown.swift`: keep (R1); drop the wheel-scroll bindings only if nothing else needs copy-mode.
  - `Timeline/TimelineService.swift`: remove the tail loop (`startLoop`, `run`, `tick`, `ingest(timeline:)`, `makeTailer`, `ParserFactory`, `move`); keep watch, unwatch, push, seed, excerpts.
  - `Engine/HostPaths.swift`: remove `settingsURL`, `writeSettings`, `removeSettings`, `rewriteSettings`, `hookSocket`, `installHook`, `installedHook`.
  - `Engine/HostEngine.swift`: remove `dialogs`, `dialogTiming`, `needsTerminal`, `dialogState`, `codexHooksSeen`, `hookBinary`, `waiters`, `hooksInProject`, `background`, `endedSessions`, `attentionTypes`, `rewriteSettings()`.
  - `Engine/HostConfig.swift`: `tmuxPath` stays (hand-off).
  - `Resilience/LaunchRecord.swift`: remove `extraArguments`.
- [ ] **Step 3:** `git rm` the tests of everything above: `DialogWatcherTests`, `HostEngineDialogTests`, `HostEngineTrustTests`, `InterruptInputTests`, `SendNowHostTests`, `StatusLineHostTests`, `TmuxInputTests`, `WorkerSettingsTests`, `CodexCommandTests`, `CodexRolloutParserTests`, `CodexLimitsReaderTests`, `CodexSessionTests` (the tmux one), `ClaudeBackgroundTasksTests`, `BackgroundTaskWatchTests`, `HostEngineBackgroundTests`, `TurnReconcileTests`, `HookInstallTests`, `HostEngineHookPathTests`, the keystroke parts of `TmuxControllerTests` and `TmuxIntegrationTests`, the tail parts of `TimelineServiceTests`, and the fixtures `codex-rollout-*.jsonl`.
- [ ] **Step 3a:** confirm nothing in the host constructs a `SubprocessTransport` any more except `AgentBroker` (`grep -rn 'SubprocessTransport(' Sources/` shows only `Sources/MCHost/Broker/`), and that I1's `shutdownSessions` is gone or used only by "End session".
- [ ] **Step 4:** `grep -rnE 'send-keys|capture-pane|paste-buffer|statusLine|MC_HOOK_SOCKET|MC_SESSION_ID|transcript_path' Sources/` prints nothing. `swift test`, `scripts/check.sh`.
- [ ] **Step 5:** Commit: `refactor: remove keystrokes, dialogs and transcript tailing`.

### Task D2: Delete the hook relay and its packaging — after D1

- [ ] **Step 1:** `git rm -r Sources/MCHookKit Sources/mc-hook Tests/MCHookKitTests`.
- [ ] **Step 2:** `Package.swift`: remove the `mc-hook` product, the `MCHookKit` target, the `mc-hook` executable target and `MCHookKitTests` (the `octopod-agentd` target from B2 stays).
- [ ] **Step 3:** `Sources/MCProtocol/`: remove `HookKind`, `HookEnvelope`, `HookReply` from `Messages.swift`; `git rm HookFields.swift HookReports.swift` (move `HookFields.transcriptPath`'s validation into `ClaudeHistory` if it is still used); remove `ClientMessage.sendNow`, `.answerTrustPrompt`, `.submitLoginCode`; remove `TrustPrompt` and `SessionInfo.trustPrompt` / `needsTerminal` (decoders ignore the old keys); their tests in `MCProtocolTests`.
- [ ] **Step 4:** `Sources/MCUI/App/HostRuntime.swift`: remove `hookBinary`, `locateHook`, `installHook`, `HostRuntimeError.hookMissing`; `mc-relay` and `octopod-agentd` are located next to the executable instead. `HeadlessHost.swift`, `LaunchOptions.swift`: the same. `git rm Tests/MCUITests/HostRuntimeHookPathTests.swift`.
- [ ] **Step 5:** `scripts/build-app.sh`, `scripts/sign-app.sh`, `scripts/release.sh`, `scripts/release-selftest.sh`: no `mc-hook` is built, copied, signed or checked. `README.md`, `SECURITY.md`: describe structured sessions; remove the hook relay.
- [ ] **Step 6:** `grep -rn 'mc-hook\|MCHookKit\|hook\.sock\|HookEnvelope' Sources Tests scripts Package.swift README.md SECURITY.md` prints nothing. `scripts/check.sh`; `scripts/build-app.sh` produces a bundle without `mc-hook`.
- [ ] **Step 7:** Commit: `refactor: remove mc-hook and the hook relay`.

### Task D3: Delete the dead UI — after U1–U10, N1 and I3 (parallel with D1)

- [ ] **Step 1:** `git rm` whatever U1 and U5 left of: `Views/QueuedActionsView.swift` **only if** it serves queued messages and not the offline queue (read it first), `Views/Attention/` trust rows, `Model/Attention` trust derivation, the "timeline unavailable → Open terminal" empty state in `SessionView.swift`.
- [ ] **Step 2:** `AppModel`: remove `sendNow`, `canSendNow`, `sendQueuedNow`, `answerTrustPrompt`, `submitLoginCode`, `toggleSessionPane`, `needsTerminal` handling in `AttentionDerivation`, `RowModels`, `DashboardModel`. `SlashCommands.claude` / `.codex` keep only the short offline fallback U2 uses.
- [ ] **Step 3:** remove orphaned snapshots under `Tests/MCUITests/__Snapshots__/` (queued bubble, send now, trust card, needs terminal, pane toggle) and re-record the session view, composer and attention snapshots that changed (`SNAPSHOT_RECORD=1 swift test --filter "ConversationSnapshot|ComposerSnapshot|AttentionView"`), reviewing each diff image.
- [ ] **Step 4:** `grep -rnE 'sendNow|QueuedMessage|needsTerminal|trustPrompt|toggleSessionPane' Sources/MCUI` prints nothing. `scripts/check.sh`.
- [ ] **Step 5:** Commit: `refactor: remove queued messages, trust cards and the terminal toggle`.

---

### Task Z1: End-to-end script, live smoke, upgrade checklist — after D2, D3

**Files:**
- Modify: `scripts/e2e.sh` (the fake agent is `scripts/fake-agent.py` replaying `claude/permission-allow.agentscript` and `codex/approval-decline.agentscript` as the configured `claude` and `codex` executables; cases: a user allow, a rule auto-allow, a user deny with a message, the relay cases as before, open-in-terminal and return on a private tmux server `mc-e2e-$$`, and one host restart mid-turn with the broker re-attached; the script kills every `octopod-agentd` it started on exit)
- Create: `scripts/live-smoke.sh` (refuses without `OCTOPOD_LIVE=1`; one Haiku turn in a temp folder for Claude; for Codex one `read-only` turn in a temp folder; asserts `~/.codex/config.toml` and `~/.claude/settings.json` md5 unchanged; never part of `check.sh`)
- Create: `docs/notes/agent-upgrade-checklist.md` (Codex: run `scripts/codex-schema.sh`, read the subset diff, re-run P0's trust probe, bump `CodexVersionGate.supported`, re-record fixtures; Claude: diff `initialize`, check `ClaudeParity` tables)

- [ ] **Step 1:** `scripts/build-app.sh && scripts/e2e.sh` passes with no `mc-hook` in the bundle and never touches `-L mission-control`.
- [ ] **Step 2:** with the user's go-ahead, `OCTOPOD_LIVE=1 scripts/live-smoke.sh`; record the result in the PR description.
- [ ] **Step 3:** Commit: `test: end-to-end over fake structured agents; opt-in live smoke`.

### Task Z2: Final check, acceptance and the walks — last (after Z1, N4)

- [ ] **Step 1:** `scripts/check.sh` on the merged branch: `check: OK`, 0 missed regions, lines, branches and functions.
- [ ] **Step 2:** `scripts/build-app.sh && scripts/e2e.sh`.
- [ ] **Step 2a: terminal parity (acceptance).** `scripts/terminal-parity.sh` with fakes: every workflow passes with `lost == 0` and `duplicated == 0`. Then, with the user's go-ahead, from the MacBook: `OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live --host <studio>`. Record both results in `docs/notes/2026-11-29-reliability-walk.md`. A lost or doubled row, message or decision blocks.
- [ ] **Step 2b: reliability walk, from the MacBook, real agents.** Start a long turn; quit Octopod on the Studio; reopen: the turn went on and the conversation is complete. With an approval open: `kill -9` the Studio app; reopen; approve; it takes effect once. Install a second build over the first while a turn runs (the update path): the session continues. Close the MacBook's lid mid-stream for a minute; open: a quiet chip, then a complete conversation. Switch Wi-Fi to a phone hotspot mid-stream. Let the Studio's display sleep during a turn. Sign the agent out in a terminal and back in. Each is a row in the same note: expected, observed, pass/fail. A failure blocks.
- [ ] **Step 2c:** with the user's go-ahead, `OCTOPOD_SOAK=1 scripts/soak.sh` for its two hours; attach its report.
- [ ] **Step 3: walk the parity matrix.** For every row of spec §9.1 and §9.2, in the dev app against fake agents (and, where the row needs a real CLI and the user agreed, the live smoke folder): confirm the Octopod surface exists and does what the row says, or that the terminal row opens the terminal with the stated reason. Record the walk as a table in `docs/notes/2026-11-29-parity-walk.md`: row, status in the spec, observed, pass/fail. A failing native or passthrough row blocks; a row that turned out impossible is moved to "terminal" **in the spec, with its reason**, and flagged to the user.
- [ ] **Step 3a: budget verification.** `OCTOPOD_PERF_STRICT=1 swift test -c release --filter "Feel|HostLatency"` on the Studio: every wall-clock budget holds with no headroom, including the `DegradedLinkTests` percentiles. Then, in the dev app with Instruments (the `FeelSignpost` intervals), record each row of spec §8a.1 three times: at the Studio's window; on the MacBook over SSH on the normal link (note the heartbeat's RTT); and on the MacBook with the link degraded to 150 ms RTT and 1% loss (Network Link Conditioner on the MacBook). Record a 60-second stream into a conversation at the 5 000-item cap (fake agent, 2 000 characters per second): no hitch over 33 ms, memory under the §8a.2 limits. Write the numbers into `docs/notes/2026-11-29-feel-walk.md`: interaction, budget, Studio, MacBook, MacBook degraded, pass/fail. A miss blocks.
- [ ] **Step 3b: the feel walk, hands on the keyboard, mouse unplugged.** On the MacBook first (it is the main seat), then at the Studio: run every loop of spec §8a.6 and count the chords against the table; work two sessions at once for ten minutes (reply, approve while typing in the other, switch, interrupt, rewind, hand off and return); check each focus rule of §8a.4 (after every sheet, palette, panel, approval and switch, focus is where the rule says, and never nowhere); scroll up during a stream and confirm nothing pulls the view down; turn on Reduce Motion and repeat the switches and the palette; run the session view with VoiceOver once. Every stumble is written down in the same note; anything that breaks a rule of §8a blocks, the rest is filed.
- [ ] **Step 4:** confirm each test in `ClaudeParity` / `CodexParity` (`everyParityRowIsSomewhere`, `terminalRowsNameTheirReason`) still matches the spec tables after any Step 3 edit.
- [ ] **Step 5:** security review of the whole diff against "Review Focus" 1–6; code review; fix CRITICAL and HIGH. The broker (B1–B3) gets its own security review: socket and file modes, peer check, argument parsing, journal and `meta.json` reading, signal handling.
- [ ] **Step 6:** relaunch the dev app once (`scripts/dev.sh`); remove every task worktree (`git worktree list` shows only the main checkout); `pgrep octopod-agentd` shows only brokers of sessions that are open in the app.
- [ ] **Step 7:** Commit any notes: `docs: parity walk for structured sessions`. Nothing is pushed without the user's go-ahead.

## After this plan

A user-editable key map; parking long-idle agents to free memory; a native Codex agent command center; a "first session in this project" confirmation for Claude headless trust; editing tool input before approving.


---

### Task U11: Agents view — every subagent and background task of a session, keyboard-first — after U5, U6, I3

Parity with the Claude Code CLI's agent list (owner request, 2026-11-29): one view per session that lists the
main agent, every running or finished subagent (Claude `Task`/`local_agent`, `parent_tool_use_id`; Codex
`collabAgentToolCall`, `subAgentActivity`) and every background task (`background_tasks_changed`, `task_*`).

Behaviour (match the CLI's feel):
- Opens with a key from the session view (⌘⇧A, also in the ⌘K palette as "Agents"), and as a compact strip
  above the composer while any subagent or background task runs ("2 agents running · ⌘⇧A").
- Each row: kind (main / subagent / background task), its description or prompt title (sanitized, bounded),
  state (running, waiting on N shells, done, failed, stopped), started-at, elapsed, and token use when the
  agent reports it.
- Keys: ↑/↓ (and j/k) move; Return opens the item — scrolls the conversation to its nested capsule and
  expands it, or opens the task's output panel (U5's panel); `x` stops the selected subagent or background
  task (`stop_task` for Claude, the Codex equivalent where one exists; otherwise interrupt with a clear
  label); ⌃X ⌃K stops all of them after one confirmation; Escape closes and returns focus where it was.
- Stop is a protocol request, needs presence like other destructive commands (I3 decides), and shows the
  outcome. A stop the agent refuses is shown, never hidden.
- Works on the MacBook over the link with the same latency budgets (§8a).

Files: Model/Session/AgentsView model + view, wiring in SessionView and the palette, host support in I3 for
listing tasks and stopping one (C4/X4 command plumbing). Docs: manual (sessions, keyboard shortcuts) and
technical (client, wire protocol).

Tests: model (rows from events, nesting, state changes, bounded and sanitized text), keyboard (move, open,
stop, stop all with confirm, Escape returns focus), snapshot light/dark, a hostile-title case.
