# Structured Sessions Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace Octopod's tmux/TUI session engine with structured drivers (Claude Code stream-json, Codex app-server), keep every function of both CLIs reachable, and delete the old engine.

**Architecture:** One `AgentSession` protocol with two actor drivers (`ClaudeSession`, `CodexSession`) over one `AgentTransport` (`SubprocessTransport`: `posix_spawn`, own process group, bounded lines). Drivers emit a single `AgentEvent` vocabulary. `HostEngine` pumps events through `SessionReducer`, `LiveTimeline` and `ApprovalBroker` into the existing `SessionInfo`, `TimelineItem` and `DecisionRecord` types. tmux survives only as the "Open in terminal" hand-off.

**Tech Stack:** Swift 6 (strict concurrency), SwiftPM, Swift Testing, SwiftUI (macOS 26), system SQLite, SwiftTerm, swift-snapshot-testing. `claude` ≥ 2.1.332, `codex-cli` 0.172.x. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-11-29-structured-sessions-design.md` (read §3–§7 and §9 before any task). Research: `docs/research/2026-11-28-structured-sessions/`.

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
- **Replace in place:** a task that replaces a `HostEngine` extension or a view deletes the old file and its tests in the same change. Tasks D1–D3 remove what nothing references any more.
- **File ownership:** a task edits only the files it lists. Shared files have one owner: `HostEngine.swift`, `HostRuntime.swift`, `Migrations.swift`, `Store*.swift` → I1; `Messages.swift`, `Models.swift`, `Timeline.swift` → F1; `Package.swift` → D2.

## Review Focus

1. **An allow that nobody gave.** Decode failure, store failure, unknown request id, a cancelled prompt answered late, a `permission_suggestions` entry with a settings-file destination, a Codex amendment decision. None may produce an allow or a persistent rule. Owners: F5, C3, X3, I2.
2. **Two drivers on one conversation.** Open in terminal while a turn runs; Return while the TUI still runs; a crashed host's orphan still alive at relaunch; double-click on Resume. Owners: I1, I4.
3. **Hostile CLI output.** A 100 MB line, a line that never ends, invalid UTF-8, 10 000 lines per second, deeply nested JSON, an item id reused with another type, ANSI and RTL text in every string. Owners: F2, F4, C2, X2.
4. **Global config writes.** Any Codex request with `workspace-write` in an untrusted folder; any banned method (spec §7.2); any test or probe that could reach the real home. Owners: X1, X3, P0, F3.
5. **API-key billing.** `apiKeySource != "none"`, a Codex account that is not `chatgpt`, an inherited `ANTHROPIC_API_KEY`. The session must stop before a turn. Owners: F2, C3, X3.
6. **Orphan kill by mistake.** Pid reuse after a reboot; a pgid that now belongs to another program. Owner: I1.
7. **Parity.** Every row of spec §9 has an owner task below and is walked in Z2.

## Execution order and parallelism

```
P0 probes ──────────────────────────────────────────────────────────────┐ (informs R2, R3, R5; blocks nothing)
F1 contracts + wire
 ├─► F2 transport ─┐
 ├─► F3 fixtures ──┤
 ├─► F4 timeline ──┤
 ├─► F5 approvals ─┤
 │                 │
 ├─► CLAUDE TRACK  C1 ─► C2 ─► C3 ─► C4          (C3 needs F3)
 ├─► CODEX TRACK   X1 ─► X2 ─► X3 ─► X4          (X3 needs F3)
 └─► UI TRACK      U1 ─► U2, U3, U5 ;  U4        (needs only F1)
                   │
F2,F4,F5,C3,X3 ───►I1 ─► I2, I4, I5 (parallel) ; I3 (also needs C4, X4, I2)
I*, U* ───────────► D1 ∥ D3 ─► D2 ─► Z1 ─► Z2
```

- After F1 merges, **nine tasks can run at once** in separate worktrees: P0, F2, F3, F4, F5, C1, X1, U1 and U4. C2 and X2 start as soon as C1 and X1 land.
- The Claude track owns `Sources/MCHost/Agents/Claude/Stream/**`; the Codex track owns `Sources/MCHost/Agents/Codex/AppServer/**`; the UI track owns `Sources/MCUI/**`; foundation owns `Sources/MCHost/Drive/**`. No two parallel tasks share a file.
- Merge order within a wave is numeric. Each worktree is removed right after its merge.
- The dev app is relaunched once, after Z2.

| Task | Depends on | Parallel with |
|---|---|---|
| P0 | — | everything |
| F1 | — | P0 |
| F2, F3, F4, F5 | F1 | each other, C1, X1, U1, U4 |
| C1 → C2 → C3 → C4 | F1 (C3: F3) | Codex track, UI track, F2–F5 |
| X1 → X2 → X3 → X4 | F1 (X3: F3) | Claude track, UI track, F2–F5 |
| U1 → U2, U3, U5; U4 | F1 | both agent tracks |
| I1 | F2, F4, F5, C3, X3 | U*, C4, X4 |
| I2, I4, I5 | I1 | each other |
| I3 | I1, I2, C4, X4 | I4, I5 |
| D1, D3 | I2–I5, U1–U5 | each other |
| D2 | D1 | — |
| Z1 → Z2 | D2, D3 | — |

---

### Task P0: Probes (no product code) — parallel with everything

Proves the spec's **[V]** facts. **Needs the user's go-ahead before it runs**, because it starts real CLI processes. It runs no model turn and never uses the real `~/.codex` for a thread.

**Files:**
- Create: `docs/research/2026-11-29-structured-sessions/probes.md`
- Create: `scripts/probe-codex-trust.sh`, `scripts/probe-claude-init.sh` (both refuse to run without `OCTOPOD_PROBE=1`)

- [ ] **Step 1 (Codex trust, spec §7.3).** `probe-codex-trust.sh` makes a temp dir, sets `CODEX_HOME=<temp>/home` (empty, 0700, no `auth.json`) **for the probe process only**, creates `<temp>/ws` with `git init`, and drives `codex app-server --disable hooks` with four scripted cases, each in a fresh home: (a) `thread/start {sandbox:"read-only"}`; (b) `thread/start {sandbox:"workspace-write"}`; (c) (a) then `thread/settings/update {sandboxPolicy:{type:"workspaceWrite"}}`; (d) (b) with `config:{"projects.\"<ws>\".trust_level":"untrusted"}`. After each it prints whether `<home>/config.toml` exists and contains `trust_level`. It asserts before and after that the md5 of the real `~/.codex/config.toml` is unchanged and aborts loudly otherwise. If `thread/start` needs a login, record "inconclusive without credentials" and stop: do not copy credentials.
- [ ] **Step 2 (Codex history and trust read).** In the same isolated home: does `thread/read` / `thread/turns/list` answer for a thread that is not loaded? Does `config/read {cwd}` return a `projects` table?
- [ ] **Step 3 (Claude, no turn).** `probe-claude-init.sh` runs the spec §4.2 launch line in a temp folder with `CLAUDE*`/`ANTHROPIC*` stripped, sends only `initialize` (and, where noted, one control request), then closes stdin. Cases: `--permission-mode default` vs `manual` (which starts; what `current_permission_mode` says); `--permission-mode bypassPermissions` with and without `--allow-dangerously-skip-permissions`; `set_permission_mode bypassPermissions` on a session launched without the flag; `apply_flag_settings {"effortLevel":"low"}` (success or error); whether `--resume-session-at` is accepted with `--fork-session` (`claude --help` does not list it); `claude auth login --help`.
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
    static let flushInterval: TimeInterval = 0.1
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
    #expect(live.apply(.textDelta(itemId: "m1", text: "Hel"), at: t0).isEmpty)
    #expect(live.apply(.textDelta(itemId: "m1", text: "lo"), at: t0 + 0.05).isEmpty)
    #expect(live.flush(at: t0 + 0.1) == [TimelineItem(id: "m1", at: t0, kind: .assistantText(text: "Hello"))])
}
@Test func theFinalItemReplacesTheStreamedOne() { /* item(m1 "Hello.") after deltas → exactly that item; flush then returns [] */ }
@Test func aDyingTurnClosesRunningToolsAndSaysSo() {
    var live = LiveTimeline()
    _ = live.apply(.item(running("t1")), at: t0)
    let closed = live.closeOpenItems(reason: "Interrupted", at: t1)
    #expect(closed.map(\.id) == ["t1", "notice-\(Int(t1.timeIntervalSince1970 * 1000))"])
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

Behaviour to implement: `start()` spawns, sends `initialize`, awaits its reply (timeout → `handshakeFailed`, process stopped), checks the version (`< 2.1.332` → `versionUnsupported`), emits `ready` + `catalog`. The first `system/init` with `apiKeySource != "none"` → stop, `exited`, and every later call throws `.apiKeyInUse`. `stop()`: interrupt if a turn runs, wait ≤ 5 s for `result`, `transport.stop(grace: 5 s)`.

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

- [ ] **Step 2–4:** fail, implement, pass, snapshots, check. **Step 5:** Commit: `feat: command palette fed by the session catalog`.

### Task U3: @-mention picker — after U1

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
- [ ] **Step 2–4:** fail, implement, pass, snapshots, check. **Step 5:** Commit: `feat: @-mention picker for files, agents and skills`.

### Task U4: Approval cards — after F1 (parallel with U1)

**Files:**
- Create: `Sources/MCUI/Views/Session/PlanApprovalCard.swift`, `FormCard.swift`, `Model/Questions/FormCardModel.swift`
- Modify: `Views/Session/InlineApprovalCard.swift`, `Views/DecisionCard.swift`, `Views/Questions/*` (secure field), `Model/AppModel+Intents.swift` (`decide` gains `scope`, `form`, `switchMode`), `Model/Questions/QuestionCardModel.swift`
- Test: `Tests/MCUITests/PlanApprovalTests.swift`, `FormCardTests.swift`, `ApprovalScopeTests.swift`, `ApprovalCardSnapshotTests.swift`

- [ ] **Step 1: failing tests:** a record with `plan` draws `PlanApprovalCard` (Markdown through the existing renderer, links inert) with three actions that send `decide(verdict: .allow, switchMode: nil)`, `decide(.allow, switchMode: .acceptEdits)` and `decide(.deny, message: note)`; the scope control appears only when `offersSessionScope` and sends `scope: .session`; a `denyOnly`-style record (`detailTruncated`) has no Approve; `FormCardModel` refuses to submit while a required field is empty and sends `decide(.allow, form: ["name": "x", "ok": true])`; a `secret` question uses a secure field and its text never appears in `AppModel`'s logged description; `a` on the keyboard never approves a plan or a form (it focuses the card).
- [ ] **Step 2–4:** fail, implement, pass, snapshots (`plan-card`, `form-card`, `scope-control`, `secret-question`, light and dark), check.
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
- [ ] **Step 2–4:** fail, implement, pass, snapshots, check. **Step 5:** Commit: `feat: terminal hand-off, banners and session panels`.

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

---

## Deletion

Each deletion task ends with `swift build`, `swift test` and `scripts/check.sh`. A file listed here that an earlier task already removed is simply absent; a listed file that is still referenced is a bug in an earlier task, not a reason to keep it.

### Task D1: Delete the dead host engine — after I2–I5 (parallel with D3)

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
- [ ] **Step 4:** `grep -rnE 'send-keys|capture-pane|paste-buffer|statusLine|MC_HOOK_SOCKET|MC_SESSION_ID|transcript_path' Sources/` prints nothing. `swift test`, `scripts/check.sh`.
- [ ] **Step 5:** Commit: `refactor: remove keystrokes, dialogs and transcript tailing`.

### Task D2: Delete the hook relay and its packaging — after D1

- [ ] **Step 1:** `git rm -r Sources/MCHookKit Sources/mc-hook Tests/MCHookKitTests`.
- [ ] **Step 2:** `Package.swift`: remove the `mc-hook` product, the `MCHookKit` target, the `mc-hook` executable target and `MCHookKitTests`.
- [ ] **Step 3:** `Sources/MCProtocol/`: remove `HookKind`, `HookEnvelope`, `HookReply` from `Messages.swift`; `git rm HookFields.swift HookReports.swift` (move `HookFields.transcriptPath`'s validation into `ClaudeHistory` if it is still used); remove `ClientMessage.sendNow`, `.answerTrustPrompt`, `.submitLoginCode`; remove `TrustPrompt` and `SessionInfo.trustPrompt` / `needsTerminal` (decoders ignore the old keys); their tests in `MCProtocolTests`.
- [ ] **Step 4:** `Sources/MCUI/App/HostRuntime.swift`: remove `hookBinary`, `locateHook`, `installHook`, `HostRuntimeError.hookMissing`; `mc-relay` is located next to the executable instead. `HeadlessHost.swift`, `LaunchOptions.swift`: the same. `git rm Tests/MCUITests/HostRuntimeHookPathTests.swift`.
- [ ] **Step 5:** `scripts/build-app.sh`, `scripts/sign-app.sh`, `scripts/release.sh`, `scripts/release-selftest.sh`: no `mc-hook` is built, copied, signed or checked. `README.md`, `SECURITY.md`: describe structured sessions; remove the hook relay.
- [ ] **Step 6:** `grep -rn 'mc-hook\|MCHookKit\|hook\.sock\|HookEnvelope' Sources Tests scripts Package.swift README.md SECURITY.md` prints nothing. `scripts/check.sh`; `scripts/build-app.sh` produces a bundle without `mc-hook`.
- [ ] **Step 7:** Commit: `refactor: remove mc-hook and the hook relay`.

### Task D3: Delete the dead UI — after U1–U5 and I3 (parallel with D1)

- [ ] **Step 1:** `git rm` whatever U1 and U5 left of: `Views/QueuedActionsView.swift` **only if** it serves queued messages and not the offline queue (read it first), `Views/Attention/` trust rows, `Model/Attention` trust derivation, the "timeline unavailable → Open terminal" empty state in `SessionView.swift`.
- [ ] **Step 2:** `AppModel`: remove `sendNow`, `canSendNow`, `sendQueuedNow`, `answerTrustPrompt`, `submitLoginCode`, `toggleSessionPane`, `needsTerminal` handling in `AttentionDerivation`, `RowModels`, `DashboardModel`. `SlashCommands.claude` / `.codex` keep only the short offline fallback U2 uses.
- [ ] **Step 3:** remove orphaned snapshots under `Tests/MCUITests/__Snapshots__/` (queued bubble, send now, trust card, needs terminal, pane toggle) and re-record the session view, composer and attention snapshots that changed (`SNAPSHOT_RECORD=1 swift test --filter "ConversationSnapshot|ComposerSnapshot|AttentionView"`), reviewing each diff image.
- [ ] **Step 4:** `grep -rnE 'sendNow|QueuedMessage|needsTerminal|trustPrompt|toggleSessionPane' Sources/MCUI` prints nothing. `scripts/check.sh`.
- [ ] **Step 5:** Commit: `refactor: remove queued messages, trust cards and the terminal toggle`.

---

### Task Z1: End-to-end script, live smoke, upgrade checklist — after D2, D3

**Files:**
- Modify: `scripts/e2e.sh` (the fake agent is `scripts/fake-agent.py` replaying `claude/permission-allow.agentscript` and `codex/approval-decline.agentscript` as the configured `claude` and `codex` executables; cases: a user allow, a rule auto-allow, a user deny with a message, the relay cases as before, open-in-terminal and return on a private tmux server `mc-e2e-$$`)
- Create: `scripts/live-smoke.sh` (refuses without `OCTOPOD_LIVE=1`; one Haiku turn in a temp folder for Claude; for Codex one `read-only` turn in a temp folder; asserts `~/.codex/config.toml` and `~/.claude/settings.json` md5 unchanged; never part of `check.sh`)
- Create: `docs/notes/agent-upgrade-checklist.md` (Codex: run `scripts/codex-schema.sh`, read the subset diff, re-run P0's trust probe, bump `CodexVersionGate.supported`, re-record fixtures; Claude: diff `initialize`, check `ClaudeParity` tables)

- [ ] **Step 1:** `scripts/build-app.sh && scripts/e2e.sh` passes with no `mc-hook` in the bundle and never touches `-L mission-control`.
- [ ] **Step 2:** with the user's go-ahead, `OCTOPOD_LIVE=1 scripts/live-smoke.sh`; record the result in the PR description.
- [ ] **Step 3:** Commit: `test: end-to-end over fake structured agents; opt-in live smoke`.

### Task Z2: Final check and the parity walk — last

- [ ] **Step 1:** `scripts/check.sh` on the merged branch: `check: OK`, 0 missed regions, lines, branches and functions.
- [ ] **Step 2:** `scripts/build-app.sh && scripts/e2e.sh`.
- [ ] **Step 3: walk the parity matrix.** For every row of spec §9.1 and §9.2, in the dev app against fake agents (and, where the row needs a real CLI and the user agreed, the live smoke folder): confirm the Octopod surface exists and does what the row says, or that the terminal row opens the terminal with the stated reason. Record the walk as a table in `docs/notes/2026-11-29-parity-walk.md`: row, status in the spec, observed, pass/fail. A failing native or passthrough row blocks; a row that turned out impossible is moved to "terminal" **in the spec, with its reason**, and flagged to the user.
- [ ] **Step 4:** confirm each test in `ClaudeParity` / `CodexParity` (`everyParityRowIsSomewhere`, `terminalRowsNameTheirReason`) still matches the spec tables after any Step 3 edit.
- [ ] **Step 5:** security review of the whole diff against "Review Focus" 1–6; code review; fix CRITICAL and HIGH.
- [ ] **Step 6:** relaunch the dev app once (`scripts/dev.sh`); remove every task worktree (`git worktree list` shows only the main checkout).
- [ ] **Step 7:** Commit any notes: `docs: parity walk for structured sessions`. Nothing is pushed without the user's go-ahead.

## After this plan

A broker daemon so turns survive an app restart; a native Codex agent command center; a "first session in this project" confirmation for Claude headless trust; editing tool input before approving.
