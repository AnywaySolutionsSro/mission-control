# Supervisor Assistant Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Turn Octopod's Supervisor into the user's development assistant: goals and plans on a board, sessions delegated with a full brief, work followed, reviewed and shipped, a memory the user controls, a choice of brain (API key, subscription session, or both), and optional standing grants, while it still only proposes.

**Architecture:** `SupervisorService` keeps threads, proposals, the board, memory and grants. A `SupervisorBrain` seam separates it from the model: `APIBrain` wraps today's `SupervisorAgent`; `SessionBrain` drives a `ClaudeSession` on the subscription whose only tools are the existing `SupervisorToolRegistry`, served by `OctopodMCPServer`. A pure `GrantGate` decides whether a proposal stays a card. One foundation task (A1) edits the shared files so the rest run in parallel worktrees.

**Tech Stack:** Swift 6 (strict concurrency), SwiftPM, Swift Testing, SwiftUI (macOS 26), system SQLite, swift-snapshot-testing. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-11-29-supervisor-assistant-design.md` (read §2–§10 and §12 before any task). Sibling plans, named by task id: `2026-11-29-structured-sessions.md` (F, B, C, X, U, I, N, D, Z), `2026-11-29-supervisor-tools-v2.md` (S0–S18), `2026-11-29-supervisor-initiative.md` (G1–G8), `2026-11-29-automatic-housekeeping.md` (H1–H6).

## Global Constraints

- **No brain can act.** A tool handler is `.read` or `.propose`. No code under `Sources/MCHost/Supervisor/` calls `decide`, `answerQuestion`, a git write, or any network API other than `AnthropicClient`. The only code that sends a session request without a click is `GrantExecutor` (A16), behind `GrantGate`.
- **The subscription brain's surface is closed and checked:** the launch line is fixed; `system/init` must show `apiKeySource: "none"`, tools ⊆ allowlist ∪ `mcp__octopod__*`, MCP servers == `["octopod"]`; `BrainToolPolicy` denies by default.
- **Clicks send requests the app already has**, or `actOnProposal(id:)`, which the host resolves from its own record.
- **Nothing is remembered or planned without a click.** Notes and plans are created only by user requests.
- **Non-intrusive:** no surface here takes focus, opens a sheet or makes a sound by itself. Unasked output is a feed item.
- **Budgets:** the API caps are unchanged ($200 / 160 / 190; summary $0.25, ideas $1, chat $0.50, doctor $1.50). New: `briefing` Sonnet $0.50. Subscription: unattended turns only while the 5-hour window is under 50% and the weekly under 70%, at most 24 a day.
- Security first; 100% coverage through `scripts/check.sh`; every task gets a code review and a security review before merge. CRITICAL and HIGH block.
- Tests never touch real user data, `~/.claude`, `~/.codex` or the `-L mission-control` tmux server, never start `claude` or `codex`, and never call the Anthropic API. Brains are tested with `ScriptedTransport` fixtures (F3) and the scripted HTTP fake the supervisor tests use. Live runs need `OCTOPOD_LIVE=1` and are not in the gate.
- TDD: every behaviour starts as a failing test. Each task ends with `swift test --filter <its suites>` and `scripts/check.sh` green in its worktree.
- Files 200–400 lines (800 max), functions < 50 lines, immutable value types, explicit errors. No `print`, `debugPrint`, `dump`, `NSLog` or to-do markers in `Sources/`.
- **Docs in the same commit** (`CLAUDE.md`): `docs/technical/supervisor.md` and `docs/manual/project-page-and-supervisor.md`, plus the pages a step names (`wire-protocol.md`, `store.md`, `security.md`, `keyboard-shortcuts.md`, `settings.md`). A1 adds the headings; a task edits only under its own.
- **File ownership:** a task edits only the files it lists. Files owned by another plan are edited only after the named task of that plan has merged.
- Commits `<type>: <description>`, local only; nothing is pushed. Remove each worktree right after its merge. Relaunch the dev app once per finished phase.

## Review Focus

1. **A tool surface that is wider than the allowlist.** `system/init` lists `Read`, `Bash`, `WebFetch`, `Task`, or a second MCP server. Expected: the brain never runs a turn. Test in A10 (`aWiderSurfaceStopsTheBrain`).
2. **A permission request for anything but an offered Octopod tool.** Expected: denied by `BrainToolPolicy`, no `DecisionRecord`, the turn continues. Tests in A10.
3. **A brief that asks for more than it may.** `mode: bypass`, `acceptEdits`, a model not in the catalog, a slash command the catalog does not list, a 9 KiB prompt. Expected: refused by the tool. Tests in A3.
4. **A grant that stretches.** A decision, a git action, a note, another project, a user's own session, one use too many, one second too late, a revoked grant. Expected: `.card`, always. Property test in A15 over every `ThreadAction` case.
5. **Acting before the audit row exists.** The audit store fails. Expected: nothing is performed. Test in A16.
6. **A plan or note that tries to persist an instruction.** Fence tags, bidi overrides, 41 steps, a note naming a commit hash. Expected: cut or refused; fenced when read back. Tests in A2, A4.
7. **A stale proposal.** The session ended, the step was removed, the plan changed since the diff. Expected: `stale`, inert, nothing sent. Tests in A5.
8. **A wake storm.** Twenty sessions finish in one minute. Expected: one wake per goal per 5 minutes, at most 24 a day, none when `limited`. Tests in A13.
9. **Focus.** A card or feed item arrives while the user types. Expected: focus and caret do not move. Tests in A6, A7.
10. **Older client, newer host.** An unknown action, area or message. Expected: an inert card or nothing; never a crash. Tests in A1, A5.

## Execution order and parallelism

```
PHASE 0  A0 probes (no product code) ── parallel with everything

PHASE 1  Goals, plans, delegation, memory — on today's API brain
A1 foundation (after S0, S1) ── alone
 ├─► A2 board store and plan tools ─┐
 ├─► A3 session briefs and batches ─┼─► A5 wire and dispatch (after F1, I3, I4, S8)
 ├─► A4 memory kinds ───────────────┘        └─► A6 cards and board UI (after U4, U6, D3)
 ├─► A8 MCP adapter (phase 2, can start here)      └─► A7 Supervisor page, ⌘K rows (after U2, G7)
 └─► A15 grant model and gate (phase 4, can start here)

PHASE 2  The subscription brain
A0 + F1, C4 ──► A9 driver hook and launch ──┐
A8 ─────────────────────────────────────────┼─► A10 SessionBrain (after F3, I1) ──► A11 budget, router, Settings, streaming (after A5, A6)

PHASE 3  Follow, review, ship, brief
A1 + S4, S9 ──► A12 checks, readiness, attention
A2, A10 or A1 + G5, I3 ──► A13 event inbox and wakes ──► A14 briefings

PHASE 4  Grants (blocked on the owner amending rule 6)
A15 + A3, A5, A6, S10, I3 ──► A16 grants: execution, wire, UI

PHASE 5  A17 evaluation (scenarios start with A5; goldens after A11) ──► A18 final walk
```

| Task | Depends on (this plan) | Depends on (other plans) | Parallel with |
|---|---|---|---|
| A0 | — | — | everything |
| A1 | — | S0, S1 | structured tasks |
| A2, A3, A4, A8, A15 | A1 (A4 also S7) | — | each other |
| A5 | A2, A3, A4 | F1, I3, I4, S8; not while D2 is open (`Messages.swift`) | A8, A9, A12, A15 |
| A6 | A5 | U4, U6, D3 | A9, A10, A12 |
| A7 | A6 | U2, G7 | A10, A12 |
| A9 | A0 | F1, C4 | A2–A6 |
| A10 | A8, A9 | F3, I1 | A6, A7, A12 |
| A11 | A10, A5, A6 | N2 | A12, A13 |
| A12 | A1 | S4, S9, I3 | A5–A11 |
| A13 | A2, A5, A1 (A10 for the session path) | G5, I3 | A12 |
| A14 | A13 | G5 | A16 |
| A16 | A15, A3, A5, A6 | S10, I3; **owner's rule change** | A14 |
| A17 | A5 (scenarios), A11 (goldens) | — | — |
| A18 | all | Z2, S13 | — |

After A1 merges, **five tasks run at once**: A2, A3, A4, A8, A15. Shared files (`SupervisorService*.swift`, `Supervisor.swift`, `SupervisorTools.swift`) are edited only by A1 and, for dispatch, A5. Merge order within a wave is numeric.

**What ships per phase:** 1: ask for a plan, save it, start steps from full briefs, a memory view (API brain). 2: the conversation runs on the subscription, streamed, with a Settings choice. 3: "what needs me", review and ship facts, outcomes, briefings. 4: grants. 5: proof.

## File map

| File | Owner | Responsibility |
|---|---|---|
| `Sources/MCProtocol/SupervisorAssistant.swift` | A1 | `Goal`, `PlanStep`, `PlanDraft`, `SessionBrief`, `DelegationWorkflow`, `MemoryKind`, `SupervisorGrant`, `BrainChoice`, `SupervisorProposal` |
| `Sources/MCHost/Supervisor/Brain/SupervisorBrain.swift`, `APIBrain.swift` | A1 | the seam and the API adapter |
| `Sources/MCHost/Supervisor/Board/BoardStore.swift`, `StepStatus.swift`, `Tools/PlanTools.swift` | A2 | goals, steps, derived status, `read_board`, `propose_plan` |
| `Sources/MCHost/Supervisor/Delegation/DelegationTemplates.swift`, `SessionBriefCheck.swift`, `Tools/DelegationTools.swift` | A3 | briefs, workflows, batches |
| `Sources/MCHost/Supervisor/SupervisorNotesStore+Kinds.swift`, `Tools/MemoryTools.swift` | A4 | kinds, global scope, staleness, retire |
| `Sources/MCHost/Supervisor/ProposalStore.swift`, `SupervisorService+Board.swift`, `+Memory.swift`, `+Proposals.swift` | A5 | records, handlers, dispatch |
| `Sources/MCUI/Views/Supervisor/Cards/{PlanCard,BriefCard,BatchCard,RetireNoteCard}.swift`, `Views/Supervisor/Board/**`, `Model/Supervisor/{BoardStore,AppModel+SupervisorBoard}.swift` | A6 | cards and the board |
| `Sources/MCUI/Views/Supervisor/Page/**`, `Views/Supervisor/Memory/**`, `Model/Supervisor/SupervisorPaletteRows.swift` | A7 | the page, memory view, palette rows |
| `Sources/MCHost/Supervisor/Brain/OctopodMCPServer.swift` | A8 | JSON-RPC over the registry |
| `Sources/MCHost/Drive/HostToolServer.swift`, `Agents/Claude/Stream/ClaudeLaunch+Supervisor.swift`, `ClaudeSession+HostTools.swift` | A9 | the driver hook and the launch line |
| `Sources/MCHost/Supervisor/Brain/SessionBrain.swift`, `BrainToolPolicy.swift`, `BrainSurfaceCheck.swift`, `BrainProcessPool.swift` | A10 | the subscription brain |
| `Sources/MCHost/Supervisor/Brain/SubscriptionBudgetPolicy.swift`, `BrainRouter.swift`, `Sources/MCUI/Views/Settings/SupervisorBrainSettings.swift` | A11 | budget, routing, Settings, streaming |
| `Sources/MCHost/Engine/HostEngine+SupervisorFollow.swift`, `Supervisor/Tools/FollowTools.swift` | A12 | `session_checks`, `ship_readiness`, `attention` |
| `Sources/MCHost/Supervisor/Events/EventInbox.swift`, `WakePolicy.swift` | A13 | events and wakes |
| `Sources/MCHost/Supervisor/Briefing/BriefingSchedule.swift`, `SupervisorService+Briefing.swift` | A14 | briefings |
| `Sources/MCHost/Supervisor/Grants/GrantGate.swift`, `GrantStore.swift`, `AuditStore.swift` | A15 | the gate and its stores |
| `Sources/MCHost/Supervisor/Grants/GrantExecutor.swift`, `Sources/MCUI/Views/Supervisor/Grants/**` | A16 | acting under a grant; the sheet, chip and activity list |
| `Tests/MCHostTests/Supervisor/Scenarios/**`, `scripts/supervisor-goldens.sh`, `Sources/MCHost/Supervisor/SupervisorMetrics.swift` | A17 | evaluation |

---

### Task A0: Probes (no product code) — parallel with everything

**Files:** Create `docs/research/2026-11-29-supervisor-assistant/probes.md` and scratch scripts beside it. Run by hand on the Studio, in a throwaway empty working directory, with the user's real sign-in, read-only prompts ("say ok"), at most 10 turns.

- [ ] **P1** `--tools ""` and `--tools "Skill"`: record the `tools` array of `system/init` for each. Pass: no file, shell, web or agent tool is listed.
- [ ] **P2** `--strict-mcp-config --mcp-config '{"mcpServers":{"octopod":{"type":"sdk","name":"octopod"}}}'`: record whether the CLI sends `control_request` `mcp_message` for `initialize`, `tools/list` and a `tools/call`, and the exact reply shape it accepts. Pass: a tool answered from the stream is used by the model.
- [ ] **P3** If P2 fails: the same with a stdio server script. Record that, and stop: the spec's fallback (AR5) applies and A9 builds the shim.
- [ ] **P4** Whether an MCP tool call raises `can_use_tool` in `default` mode, and with which tool name.
- [ ] **P5** What loads from the user's setup in an empty folder: user `CLAUDE.md`, skills, hooks; and with `--setting-sources ""`.
- [ ] **P6** First-turn cost and time to first token: cold, warm, after `--resume`. Idle memory of one process.
- [ ] **P7** `--no-session-persistence` with stream-json: one turn, exit, nothing written under the CLI's projects folder for it.
- [ ] **P8** Write the results and amend spec §5.3 (an "Amendments from the probes" section). Commit: `docs: record supervisor-brain probes`.

---

### Task A1: Foundation — contracts, actions, the brain seam — after S0, S1; alone

**Files:**
- Create: `Sources/MCProtocol/SupervisorAssistant.swift`, `Sources/MCHost/Supervisor/Brain/SupervisorBrain.swift`, `Brain/APIBrain.swift`
- Modify: `Sources/MCProtocol/Supervisor.swift` (`ThreadAction` cases), `Sources/MCProtocol/ProposalStarts.swift` (`StartOrigin.proposalId: UUID?`, optional, ignored by an older host), `Sources/MCHost/Supervisor/SupervisorService+Runs.swift` (runs go through the seam), `SupervisorConfig.swift` (`brain`), `Tools/SupervisorToolGroup.swift` (empty groups `plan`, `delegation`, `memory`, `follow`), `Sources/MCUI/Views/Project/ConfirmationCards.swift` (inert cards for the new actions)
- Test: `Tests/MCProtocolTests/SupervisorAssistantTests.swift`, `Tests/MCHostTests/Supervisor/APIBrainTests.swift`

**Step 0:** re-read the sibling plans as merged (`2026-11-29-supervisor-initiative.md` G1–G8, the doctor S14–S18) and correct any id here that moved. The feed item kinds this plan adds (`stepReady`, `reviewReady`, `briefing`) are `Suggestion`s of v2 §17.3, posted through the API G5 exposes.

**Interfaces (produces):**

```swift
// MCProtocol
public struct Goal: Codable, Sendable, Hashable, Identifiable { id: UUID; title: String; projectPath: String?; status: Status /* active, paused, done, dropped */; follows: Bool; createdAt: Date }
public struct PlanStep: Codable, Sendable, Hashable, Identifiable { id: UUID; goalId: UUID; order: Int; title: String; note: String?; workflow: DelegationWorkflow; dependsOn: [UUID]; manual: ManualStatus /* todo, done, skipped */; sessionId: String?; derived: DerivedStatus? }
public enum DerivedStatus: String, Codable, Sendable { case proposed, running, needsYou, finished, failed }
public struct PlanDraft: Codable, Sendable, Hashable { goalId: UUID?; goalTitle: String; projectPath: String?; steps: [DraftStep]; baseRevision: Int? }
public enum DelegationWorkflow: String, Codable, Sendable, CaseIterable { case brainstorm, plan, implement, review, debug, research, free }
public struct SessionBrief: Codable, Sendable, Hashable { /* spec §6.1 */ }
public enum BoardLimits { static let goals = 30, steps = 40, titleBytes = 120, noteBytes = 500, promptBytes = 8 << 10, batch = 4 }
public enum BrainChoice: String, Codable, Sendable { case apiOnly, hybrid, subscriptionOnly }
public struct SupervisorProposal: Codable, Sendable, Hashable, Identifiable { id: UUID; messageId: UUID; action: ThreadAction; state: State /* open, done, dismissed, stale */; doneBy: Actor? /* user, grant(UUID) */ }
// ThreadAction gains: .savePlan(PlanDraft), .startBrief(SessionBrief), .startBriefs([SessionBrief]), .retireNote(noteId: UUID, reason: String, replacement: String?), .giveGrant(GrantDraft)

// MCHost
protocol SupervisorBrain: Sendable { func turn(_ input: BrainTurn) -> AsyncStream<BrainEvent>; func cancel(thread: ThreadKey) async }   // spec §4.1
struct APIBrain: SupervisorBrain { init(agent: SupervisorAgent, gate: SupervisorSpendGate) }
```

- [ ] **Step 1: failing tests**

```swift
@Test func everyNewActionRoundTrips() throws { for action in samples { #expect(try decode(encode(action)) == action) } }
@Test func anOlderClientReadsANewActionAsUnknown() throws { #expect(try JSONDecoder().decode(ThreadAction.self, from: Data(#"{"fromTheFuture":{}}"#.utf8)) == .unknown) }
@Test func aStartOriginWithoutAProposalIdStillDecodes() throws { #expect(try JSONDecoder().decode(StartOrigin.self, from: Data(#"{"messageId":null,"ideaId":null}"#.utf8)).proposalId == nil) }
@Test func aConfigWithoutABrainIsAPIOnly() throws { #expect(try JSONDecoder().decode(SupervisorConfig.self, from: Data("{}".utf8)).brain == .apiOnly) }
@Test func aBriefNeverDecodesAnUnsafeMode() throws { #expect(throws: DecodingError.self) { try decodeBrief(mode: "bypass") }; #expect(throws: DecodingError.self) { try decodeBrief(mode: "acceptEdits") } }
@Test func theAPIBrainEndsWithFinishedAndItsUsage() async { #expect(await events(of: brain.turn(chat)).last == .finished(text: "ok", usage: .dollars(0.012))) }
@Test func theAPIBrainTurnsAProposalIntoAnEventBeforeFinishing() async { #expect(await events(of: brain.turn(chat)).dropLast().last == .proposal(.replyToSession(sessionId: "s1", text: "hi"))) }
@Test func aRefusedRunIsAFailedEventNotACrash() async { #expect(await events(of: brain.turn(overBudget)) == [.failed(.budget("the supervisor is stopped for this period"))]) }
@Test func everyExistingSupervisorSuiteStillPasses()   // the seam changes no behaviour: run SupervisorServiceTests unchanged
@Test func aNewActionRendersAsAnInertCard()             // snapshot: chip, facts, "Open this in a newer Octopod"
```

- [ ] **Step 2–4:** fail, implement, pass. `SupervisorService` holds `brain: any SupervisorBrain` and consumes `BrainEvent`s into the thread exactly as it consumed `SupervisorAnswer`.
- [ ] **Step 5:** docs: technical "The brain" (the seam, one brain today) and empty headings "Board", "Delegation", "Memory", "Follow", "Grants"; manual: nothing visible, say so in the report.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `refactor: route supervisor runs through a brain seam and add assistant contracts`.

---

### Task A2: Board store and plan tools — after A1

**Files:** Create `Board/BoardStore.swift`, `Board/StepStatus.swift`, `Tools/PlanTools.swift`; Test `Tests/MCHostTests/Supervisor/BoardStoreTests.swift`, `StepStatusTests.swift`, `PlanToolsTests.swift`.

**Interfaces:**

```swift
struct BoardStore: Sendable {            // tables supervisor_goals, supervisor_steps: CREATE TABLE IF NOT EXISTS (AR17); a revision counter per goal
    enum Failure: Error, Equatable { case full, tooLong, unknownGoal, changed, cycle }
    func board() throws -> [GoalWithSteps]
    func save(_ draft: PlanDraft, id: UUID, at: Date) throws -> GoalWithSteps      // .changed when baseRevision is stale
    func setManual(_ status: ManualStatus, step: UUID) throws
    func link(step: UUID, sessionId: String) throws
    func setGoal(_ id: UUID, status: Goal.Status?, follows: Bool?) throws
    func remove(goal: UUID) throws
}
enum StepStatus { static func derived(step: PlanStep, session: SessionInfo?, unreviewedChanges: Int, proposalOpen: Bool) -> DerivedStatus?
                  static func next(in plan: [PlanStep]) -> PlanStep? }
// tools (group "plan", chat and panel): read_board(project?) → ≤ 8 KiB of host-made lines; propose_plan(goalId?, goalTitle, project?, steps[≤40]) → .savePlan
```

- [ ] **Step 1: failing tests**

```swift
@Test func savingADraftMakesTheGoalAndItsStepsInOrder() throws { #expect(try board.save(draft, id: id, at: t0).steps.map(\.title) == ["Probe", "Adapter", "Review"]) }
@Test func theThirtyFirstOpenGoalIsRefused() throws { #expect(throws: BoardStore.Failure.full) { try board.save(draft31, id: UUID(), at: t0) } }
@Test func aPlanOfFortyOneStepsIsRefused() throws { #expect(throws: BoardStore.Failure.full) { try board.save(draft41, id: UUID(), at: t0) } }
@Test func aDependencyCycleIsRefused() throws { #expect(throws: BoardStore.Failure.cycle) { try board.save(cyclic, id: UUID(), at: t0) } }
@Test func aDraftMadeAgainstAnOlderRevisionIsRefused() throws { #expect(throws: BoardStore.Failure.changed) { try board.save(staleDraft, id: UUID(), at: t0) } }
@Test func titlesAreCleanedAndCut() throws { #expect(try board.save(dirty, id: id, at: t0).steps[0].title == "Probe the channel") }   // bidi override and newline removed, ≤ 120 bytes
@Test func aLinkedRunningSessionMakesTheStepRunning() { #expect(StepStatus.derived(step: s, session: .working, unreviewedChanges: 0, proposalOpen: false) == .running) }
@Test func aSessionWaitingOnTheUserMakesTheStepNeedYou() { #expect(StepStatus.derived(step: s, session: .waitingOnMe, unreviewedChanges: 0, proposalOpen: false) == .needsYou) }
@Test func anEndedSessionWithUnreviewedChangesNeedsYou() { #expect(StepStatus.derived(step: s, session: .ended, unreviewedChanges: 3, proposalOpen: false) == .needsYou) }
@Test func theModelCannotMarkAStepDone() async { #expect(await call("propose_plan", stepsWith: ["status": "done"]) == .refused("unknown field: status")) }
@Test func nextIsTheFirstStepWhoseDependenciesAreDone() { #expect(StepStatus.next(in: plan)?.title == "SessionBrain") }
@Test func proposePlanReturnsACardAndWritesNothing() async throws { #expect(await call("propose_plan", valid) == .proposal(.savePlan(expected))); #expect(try board.board().isEmpty) }
@Test func readBoardFitsItsBudgetAndIsHostMade() async { #expect((await read("read_board")).utf8.count <= 8 << 10) }
@Test func aStepTitleHoldingTheFenceTagCannotCloseTheFence() async
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: technical "Board" (tables, limits, derived status, why the model cannot set it) and `store.md`; manual: none until A6.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: goals and plans on the host, saved only by the user`.

---

### Task A3: Session briefs and batches — after A1

**Files:** Create `Delegation/DelegationTemplates.swift`, `Delegation/SessionBriefCheck.swift`, `Tools/DelegationTools.swift`; Test `DelegationTemplatesTests.swift`, `SessionBriefCheckTests.swift`, `DelegationToolsTests.swift`.

**Interfaces:**

```swift
enum DelegationTemplates {
    /// The command the workflow prefers per agent, used only if the catalog lists it.
    static let preferred: [DelegationWorkflow: [AgentKind: String]]
    static func opening(_ workflow: DelegationWorkflow, agent: AgentKind, catalog: [String]) -> Opening   // .command("/superpowers:writing-plans") or .sentence("Write a plan before any code.")
    static func prompt(for brief: SessionBrief, opening: Opening) -> String
}
enum SessionBriefCheck { static func check(_ brief: SessionBrief, project: ProjectFacts, catalogs: [AgentKind: AgentCatalogFacts]) -> Result<ResolvedBrief, ToolRefusal> }
// tools (group "delegation", chat only, needs a project): propose_session (v1 name kept; input is now a brief) → .startBrief; propose_sessions(briefs[2…4]) → .startBriefs
```

- [ ] **Step 1: failing tests**

```swift
@Test func bypassAndAcceptEditsAreRefused() { for mode in ["bypass", "acceptEdits"] { #expect(check(brief(mode: mode)) == .failure(.init("a proposed session runs in plan or rules mode"))) } }
@Test func aModelOutsideTheCatalogIsRefused() { #expect(check(brief(model: "made-up")) == .failure(.init("unknown model for this agent"))) }
@Test func aPromptOverEightKiBIsRefused() { #expect(check(brief(promptBytes: 8193)) == .failure(.init("the prompt is too long"))) }
@Test func implementAndDebugDefaultToAWorktree() { #expect(try check(brief(workflow: .implement, isolation: nil)).get().isolation == .worktree) }
@Test func theSkillCommandIsUsedOnlyWhenTheCatalogListsIt() {
    #expect(DelegationTemplates.opening(.plan, agent: .claude, catalog: ["superpowers:writing-plans"]) == .command("/superpowers:writing-plans"))
    #expect(DelegationTemplates.opening(.plan, agent: .claude, catalog: []) == .sentence("Write a plan before any code."))
}
@Test func theModelCannotSmuggleASlashCommandThroughTheWorkflow() { #expect(check(brief(workflowRaw: "/deploy")) == .failure(.init("unknown workflow"))) }
@Test func aStepIdMustBeAStepOfThisProject() { #expect(check(brief(stepId: foreign)) == .failure(.init("unknown step"))) }
@Test func aBatchNeedsTwoToFourIndependentSteps() async { #expect(await call("propose_sessions", briefs: 5) == .refused("at most 4 sessions at once")); #expect(await call("propose_sessions", dependent) == .refused("these steps depend on each other")) }
@Test func theV1PromptOnlyInputStillWorks() async { #expect(await call("propose_session", ["prompt": "Fix login"]) == .proposal(.startBrief(freeBrief))) }
@Test func theGroupFitsTheChatDefinitionBudget()     // definitions offered to chat ≤ 20 KiB with every v2 group present
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: technical "Delegation" (brief fields, the workflow table, refusals); manual: none until A6.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: session briefs with workflows the catalog confirms, and batches`.

---

### Task A4: Memory kinds, global scope, staleness — after A1, S7

**Files:** Create `SupervisorNotesStore+Kinds.swift`, `Tools/MemoryTools.swift`; Modify `Tools/NoteTools.swift` only if S8 has merged (else its additions wait in `MemoryTools.swift`); Test `SupervisorMemoryTests.swift`, `MemoryToolsTests.swift`.

**Interfaces:**

```swift
extension SupervisorNotesStore {          // adds columns kind, scope, reason, source_message, confirmed_at via ALTER TABLE … ADD COLUMN guarded by PRAGMA table_info
    static let globalScope = ""
    func add(_ text: String, kind: MemoryKind, reason: String?, scope: String, source: UUID?, id: UUID, at: Date) throws -> SupervisorNote
    func confirm(_ id: UUID, at: Date) throws -> Bool
    func replace(_ id: UUID, with text: String, at: Date) throws -> SupervisorNote
    static func isStale(_ note: SupervisorNote, now: Date) -> Bool          // not confirmed for 90 days
    static func looksDerivable(_ text: String) -> Bool                      // a 7–64 hex run, a UUID, "branch … is ahead"
}
// tools (group "memory"): propose_note gains kind, reason, scope ("project" | "global"); propose_note_retire(noteId, reason, replacement?) → .retireNote
```

- [ ] **Step 1: failing tests**

```swift
@Test func aNoteMadeBeforeKindsReadsAsAFact() throws { #expect(try notes.notes(projectPath: "/p")[0].kind == .fact) }
@Test func addingTheColumnsTwiceIsHarmless() throws
@Test func globalNotesHaveTheirOwnLimitOfTwenty() throws { #expect(throws: SupervisorNotesStore.Failure.full) { try addGlobal(21) } }
@Test func aNoteNamingACommitIsRefusedAsState() async { #expect(await call("propose_note", text: "HEAD is 0c4da47") == .refused("that is state, not memory")) }
@Test func aNoteIsStaleAfterNinetyDaysWithoutConfirmation() { #expect(SupervisorNotesStore.isStale(note(confirmed: t0), now: t0 + 91 * day)); #expect(!SupervisorNotesStore.isStale(note(confirmed: t0), now: t0 + 89 * day)) }
@Test func aStaleNoteIsLabelledInThePrompt() async throws { #expect(prompt.contains("(unconfirmed since 2026-08-30)")) }
@Test func everyNoteCarriesItsDateInThePrompt() async throws
@Test func globalNotesReachEveryThreadAndProjectNotesOnlyTheirs() async throws
@Test func retireNamesANoteThatExists() async { #expect(await call("propose_note_retire", noteId: UUID()) == .refused("unknown note")) }
@Test func aDecisionNeedsAReason() async { #expect(await call("propose_note", kind: "decision", reason: nil) == .refused("a decision needs its reason")) }
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: technical "Memory" (kinds, scopes, staleness, the state refusal), `store.md`; manual: none until A7.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: memory kinds, a global scope and ageing for supervisor notes`.

---

### Task A5: Wire, proposal records and dispatch — after A2, A3, A4; after F1, I3, I4, S8; not while D2 is open

**Files:** Create `ProposalStore.swift`, `SupervisorService+Board.swift`, `+Memory.swift`, `+Proposals.swift`; Modify `Sources/MCProtocol/Messages.swift`, `Sources/MCHost/Engine/HostEngine+Messages.swift` (one line per message), `SupervisorService.swift` (`handle`); Test `ProposalStoreTests.swift`, `SupervisorBoardServiceTests.swift`, `SupervisorProposalServiceTests.swift`, `Tests/MCProtocolTests/AssistantMessagesTests.swift`.

**Interfaces:**

```swift
// ClientMessage: openBoard, closeBoard, saveGoal(Goal), setStep(id:, status:), removeGoal(id:), followGoal(id:, on:),
//                actOnProposal(id:, selection: [Int]?, proof:), dismissProposalRecord(id:),
//                editNote(id:, text:), confirmNote(id:)           (add/delete are S8's)
// ServerMessage: boardState([GoalWithSteps]), goalUpdated(GoalWithSteps), goalRemoved(UUID), proposalUpdated(SupervisorProposal)
// protocol feature "supervisorAssistant"
extension SupervisorService {
    func actOnProposal(_ id: UUID, selection: [Int]?, proof: PresenceProof?, client: ClientID) async -> [ServerMessage]
}
```

`actOnProposal` resolves the stored action, re-checks it (`SessionBriefCheck`, plan revision, note exists) and then: `.savePlan` → `BoardStore.save`; `.retireNote` → replace or delete; `.startBrief(s)` → answers with `newSessionDraft` per selected brief (the client's start sheet sends `startSession` with a `StartOrigin` carrying the proposal id; the host links the step when that start arrives).

- [ ] **Step 1: failing tests**

```swift
@Test func actingOnAnUnknownOrDoneProposalIsRefused() async { #expect(await service.actOnProposal(UUID(), …) == [.error("unknown proposal")]); #expect(await actTwice() == [.error("that proposal was already carried out")]) }
@Test func savingAPlanWhoseGoalChangedMarksTheProposalStale() async { #expect(pushed.last == .proposalUpdated(p.with(state: .stale))) }
@Test func aBriefIsCheckedAgainWhenItIsActedOn() async    // the model's catalog entry vanished → refused, state stale
@Test func aStartFromABriefLinksItsStepToTheNewSession() async throws { #expect(try board.board()[0].steps[1].sessionId == started.id) }
@Test func aSecondStartOfTheSameBriefIsRefused() async    // HostEngine+Proposals' rule, by proposal id
@Test func aBatchStartsOnlyTheSelectedRows() async { #expect(drafts(from: await service.actOnProposal(id, selection: [0, 2], …)).count == 2) }
@Test func boardStateFitsOneProtocolLine() async           // ≤ 64 KiB at the limits
@Test func everySubscriberGetsAGoalUpdate() async
@Test func editingANoteIsTheUsersOwnRequestAndNeedsNoProposal() async
@Test func withoutASupervisorEveryNewMessageAnswersNotAvailable() async
@Test func anOlderHostIgnoresTheFeature()                  // client side: no board requests without the feature flag
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: `wire-protocol.md` (messages, feature), technical "Proposals" (records, act by id), `store.md`.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: proposals as records acted on by id; board and memory on the wire`.

---

### Task A6: Cards and the board — after A5; after U4, U6, D3

**Files:** Create `Views/Supervisor/Cards/{PlanCard,BriefCard,BatchCard,RetireNoteCard}.swift`, `Views/Supervisor/Board/{BoardView,GoalRow,StepRow}.swift`, `Model/Supervisor/BoardStore.swift`, `AppModel+SupervisorBoard.swift`; Modify `ConfirmationCards.swift` (route the new actions), `ShortcutCatalog` (U6's file: the board and card keys of spec §8.4); Test `BoardStoreClientTests.swift`, `SupervisorCardTests.swift` (snapshots), `BoardKeyTests.swift`.

- [ ] **Step 1: failing tests**

```swift
@Test func aPlanCardShowsEveryStepBeforeSaveWorks()          // 40 steps: "Show all (40)" must be opened; then the button enables (FullTextGate)
@Test func aPlanCardForAnExistingGoalShowsTheDifference()    // added, removed, moved rows
@Test func aBriefCardShowsTheHostsFacts()                    // snapshot: workflow chip, "/superpowers:writing-plans" or "plain prompt", agent, model, effort, mode, isolation, the whole prompt behind Show all
@Test func aBatchCardStartsOnlyTickedRowsAndCountsThem()     // "Start selected (2)"
@Test func noCardTakesFocusWhenItArrives() { model.receive(card); #expect(focus.current == .composer(thread)) }
@Test func returnOnAFocusedCardSendsActOnProposalOnce() { #expect(sent == [.actOnProposal(id: p.id, selection: nil, proof: nil)]) }
@Test func xDismissesTheFocusedCard() { #expect(sent == [.dismissProposalRecord(id: p.id)]) }
@Test func aStaleOrDisconnectedCardIsInert()
@Test func boardEditsApplyAtOnceAndRollBackOnAnError()
@Test func returnOnTheNextStepOpensItsBriefOrAsksForOne()    // no brief: sends "Write the brief for step 4" to the thread
@Test func acceptingTheNewestProposalTakesTwoChords()        // ⌥↑, Return
@Test func everyHintComesFromTheShortcutCatalog()
```

- [ ] **Step 2–4:** fail, implement, pass. The board renders on the project page's right column (above Ideas) in this task; the page arrives in A7.
- [ ] **Step 5:** docs: manual "Goals and plans", "Proposal cards" rows for the four cards; `keyboard-shortcuts.md`; technical: the client stores.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: plan, brief and batch cards and the goals board`.

---

### Task A7: The Supervisor page, memory view and palette rows — after A6; after U2, G7

**Files:** Create `Views/Supervisor/Page/{SupervisorPage,SupervisorPageColumns}.swift`, `Views/Supervisor/Memory/{MemoryView,MemoryRow}.swift`, `Model/Supervisor/SupervisorPaletteRows.swift`; Modify `Model/InboxSelection.swift` (`AppArea.supervisor = 4`), the sidebar and palette source files U2 and U6 own (one section each), `ShortcutCatalog` (⌘4, ⌥↩); Test `SupervisorPageTests.swift` (snapshots at Studio and laptop widths), `SupervisorPaletteTests.swift`, `MemoryViewTests.swift`.

- [ ] **Step 1: failing tests**

```swift
@Test func commandFourOpensThePageAndFocusesItsComposer()
@Test func thePageShowsBoardThreadAndFeed()                  // snapshot; the feed column is G7's view, embedded
@Test func textThatMatchesNoCommandOffersAskTheSupervisor() { #expect(palette.rows(for: "why is login slow").first?.title == "Ask the Supervisor: why is login slow") }
@Test func optionReturnSendsItWithTheCurrentViewAsContextAndOpensThePanel() { #expect(sent == [.sendSupervisorMessage(text: "why is login slow", context: inboxContext)]); #expect(focus.current == .composer(.global)) }
@Test func escapeAfterAskingReturnsFocusToWhereItWas()
@Test func askingFromAnywhereTakesTwoChords()
@Test func thePaletteOpensWithinItsBudgetWithTheNewSection()  // counts: rows built ≤ 1 pass over ≤ 12 rows
@Test func aStaleNoteShowsCheckAndReturnConfirmsIt() { #expect(sent == [.confirmNote(id: note.id)]) }
@Test func memoryFiltersByKindAndScopeLocally()
@Test func copyAsMarkdownHoldsEveryNoteAndNoIds()
@Test func nothingOnThePageMovesFocusWhenAFeedItemArrives()
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: manual "The Supervisor page", "Memory", "Asking from anywhere"; `the-window.md`, `keyboard-shortcuts.md`.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: the Supervisor page, the memory view and ask-from-anywhere`. Relaunch the dev app (phase 1 done).

---

### Task A8: `OctopodMCPServer` — after A1 (parallel with A2–A4)

**Files:** Create `Brain/OctopodMCPServer.swift`; Test `OctopodMCPServerTests.swift`.

```swift
actor OctopodMCPServer: HostToolServer {       // HostToolServer is A9's protocol; until A9 merges, a local copy of the one-method protocol lives in this file's test target
    init(registry: SupervisorToolRegistry, context: ToolContext, allowance: RunAllowance, fence: UntrustedFence)
    func handle(_ message: JSONValue) async -> JSONValue?      // JSON-RPC 2.0: initialize, notifications/initialized, tools/list, tools/call, ping
    func beginTurn(allowance: RunAllowance, fence: UntrustedFence)
    var proposals: [ThreadAction] { get }                       // collected this turn, at most one (or one batch)
}
```

- [ ] **Step 1: failing tests**

```swift
@Test func toolsListIsExactlyWhatTheContextOffers() async { #expect(names(await server.handle(list)) == registry.offered(in: context).map(\.name)) }
@Test func doctorToolsAppearOnlyInTheDoctorThread() async
@Test func aReadIsFencedWithThisTurnsNonce() async { #expect(text(await call("read_file", …)).hasPrefix("<untrusted-data-\(nonce)>")) }
@Test func aProposalAnswersThatNothingHappened() async { #expect(text(await call("propose_session", brief)) == "Shown to the user as a card. It has not happened."); #expect(await server.proposals.count == 1) }
@Test func aSecondProposalInOneTurnIsRefused() async { #expect(text(await call("propose_note", …)) == "refused: one proposal per reply") }
@Test func theAllowanceRefusesTheFortyFirstCall() async
@Test func anUnknownMethodIsAJSONRPCErrorNotACrash() async { #expect(code(await server.handle(rpc("resources/list"))) == -32601) }
@Test func aMalformedMessageIsAnError() async { #expect(code(await server.handle(.string("x"))) == -32600) }
@Test func thereIsNoMethodThatActs()        // every tools/call ends in registry.call; a source scan finds no other call site into EngineLink
@Test func isExposedToSessionsIsStillFalse() { #expect(SupervisorToolRegistry.isExposedToSessions == false) }
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: technical "The brain › Host tools" (methods, fencing, why work sessions are not served).
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: serve the supervisor registry as MCP to the supervisor's own brain`.

---

### Task A9: Driver hook and the brain's launch line — after A0; after F1, C4

**Files:** Create `Sources/MCHost/Drive/HostToolServer.swift`, `Agents/Claude/Stream/ClaudeLaunch+Supervisor.swift`, `ClaudeSession+HostTools.swift`; Modify `ClaudeWire.swift` (decode `mcp_message`), `ClaudeOutbound.swift` (its reply), `AgentLaunchSpec` (`hostTools: (any HostToolServer)?`, `surface: ToolSurface?`); Test `ClaudeSupervisorLaunchTests.swift`, `ClaudeHostToolsTests.swift` (an `.agentscript` fixture recorded in A0).

If A0's P2 failed, this task instead creates the `octopod-mcp` executable target (code in `Sources/MCHost/Supervisor/Brain/MCPShim.swift`, a 0600 socket, a per-process token passed in the server's `env`), and edits `Package.swift` and the packaging script; the tests below keep their names.

```swift
public protocol HostToolServer: Sendable { func handle(_ message: JSONValue) async -> JSONValue? }
extension ClaudeLaunch { static func supervisor(conversation: ConversationRef, model: String?, effort: String?, allowlist: [String], systemPrompt: String, persist: Bool, userHooks: Bool, home: URL) -> AgentLaunchSpec }
```

- [ ] **Step 1: failing tests**

```swift
@Test func theLaunchLineIsExactlyThis() { #expect(spec.arguments == ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--permission-prompt-tool", "stdio", "--permission-mode", "default", "--tools", "", "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{"octopod":{"type":"sdk","name":"octopod"}}}"#, "--append-system-prompt", prompt, "--session-id", id]) }
@Test func itNeverNamesASettingsFileAnAddDirOrABypass() { for banned in ["--settings", "--add-dir", "--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "bypassPermissions", "acceptEdits"] { #expect(!spec.arguments.contains(banned)) } }
@Test func theWorkingDirectoryIsTheAppsEmptyFolderAndIsCreated0700()
@Test func anAllowlistMayOnlyHoldSkill() { #expect(throws: LaunchRefusal.self) { try ClaudeLaunch.supervisor(allowlist: ["Read"], …) } }
@Test func aOneTurnRunAddsNoSessionPersistenceAndNoResume()
@Test func anMcpMessageIsAnsweredFromTheHostToolServer() async     // fixture: tools/list then tools/call; the reply lines match the recorded shape
@Test func withoutAHostToolServerAnMcpMessageIsAnsweredWithAnError() async    // ordinary sessions are unchanged
@Test func ordinarySessionLaunchLinesAreUnchanged()                 // C1's tests untouched and green
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: `session-engine-structured.md` (the host-tools hook), technical "The brain › Launch", `security.md`.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: a closed-surface launch and an in-stream tool server for the supervisor's brain`.

---

### Task A10: `SessionBrain` — after A8, A9; after F3, I1

**Files:** Create `Brain/SessionBrain.swift`, `BrainToolPolicy.swift`, `BrainSurfaceCheck.swift`, `BrainProcessPool.swift`; Test `SessionBrainTests.swift`, `BrainToolPolicyTests.swift`, `BrainSurfaceCheckTests.swift`, `BrainProcessPoolTests.swift` (all on `ScriptedTransport` and a fake clock).

```swift
enum BrainSurfaceCheck { static func check(_ ready: AgentReady, allowlist: [String]) -> BrainFailure? }     // apiKeySource, tools, mcp servers
enum BrainToolPolicy { static func answer(_ request: ApprovalRequest, offered: Set<String>) -> ApprovalAnswer }   // allow mcp__octopod__<offered>; deny all else, incl. questions, plans, elicitations
actor BrainProcessPool { init(runtime: AgentRuntime, maxLive: Int = 2, idle: Duration = .seconds(900)) }      // start, park, resume by conversation id, LRU
actor SessionBrain: SupervisorBrain { init(pool: BrainProcessPool, tools: @Sendable (ThreadKey) -> OctopodMCPServer, conversations: ConversationIndexStore, clock: any Clock<Duration>) }
```

Turn bounds: 40 tool calls, 512 KiB, 10 minutes (then `interrupt()`), one proposal.

- [ ] **Step 1: failing tests**

```swift
@Test func aWiderSurfaceStopsTheBrain() { for extra in ["Read", "Bash", "WebFetch", "Task", "mcp__slack__send"] { #expect(BrainSurfaceCheck.check(ready(tools: [extra]), allowlist: []) == .unsafeSurface("unexpected tool: \(extra)")) } }
@Test func anAPIKeySourceStopsTheBrain() { #expect(BrainSurfaceCheck.check(ready(apiKeySource: "ANTHROPIC_API_KEY"), allowlist: []) == .apiKeyInUse) }
@Test func asecondMCPServerStopsTheBrain()
@Test func noTurnIsSentBeforeTheSurfaceIsChecked() async { #expect(transport.written.filter(isUserLine).isEmpty) }
@Test func aRequestForBashIsDeniedAndMakesNoDecision() async { #expect(BrainToolPolicy.answer(tool("Bash"), offered: all) == .deny(message: "The Supervisor has no such tool.")) }
@Test func anOfferedOctopodToolIsAllowedAndAnUnofferedOneIsNot()
@Test func aQuestionAPlanAndAnElicitationAreDenied()
@Test func textDeltasBecomeBrainDeltasAndTheResultFinishesTheTurn() async { #expect(await events == [.textDelta("Step "), .textDelta("2 is done."), .finished(text: "Step 2 is done.", usage: .subscription(turns: 1))]) }
@Test func aToolCallIsAnActivityWithoutItsOutput() async { #expect(events.contains(.activity(toolName: "git_log", state: .running))) }
@Test func aProposalFromTheToolServerIsEmittedBeforeFinished() async
@Test func theTenMinuteBoundInterruptsAndFails() async { #expect(await events.last == .failed(.timedOut)) }
@Test func aThirdThreadParksTheLeastRecentlyUsedProcess() async
@Test func anIdleProcessIsStoppedAfterFifteenMinutesAndResumedByConversationId() async { #expect(runtime.launches.last?.arguments.contains("--resume") == true) }
@Test func aCrashFailsTheTurnAndTheNextTurnStartsAFreshProcess() async
@Test func aUsageLimitRejectionIsLimitedNotACrash() async { #expect(await events.last == .failed(.limited(resetsAt: reset))) }
@Test func theBrainIsNotInTheSessionRegistry() async { #expect(await engine.registry.ids.isEmpty) }
@Test func newConversationForgetsTheIdAndStartsWithTheStoredState() async     // the first prompt carries board and notes again
```

- [ ] **Step 2–4:** fail, implement, pass. Not yet reachable by users: `BrainRouter` arrives in A11.
- [ ] **Step 5:** docs: technical "The brain › The subscription brain" (surface check, policy, pool, bounds, failures), `security.md`.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: a subscription brain with a verified, closed tool surface`.

---

### Task A11: Budget, routing, Settings and streaming — after A10, A5, A6; after N2

**Files:** Create `Brain/SubscriptionBudgetPolicy.swift`, `Brain/BrainRouter.swift`, `Sources/MCUI/Views/Settings/SupervisorBrainSettings.swift`, `Views/Supervisor/ThreadStreaming.swift`; Modify `SupervisorService+Runs.swift` (route; push deltas), `Messages.swift` (`ServerMessage.threadDelta`, `threadActivity`; `ClientMessage.setSupervisorBrain`, `stopSupervisorTurn`, `newSupervisorConversation`), `Supervisor.swift` (`SupervisorBudget` gains `brain` and window fields), `SupervisorRunKind.swift` (`briefing`); Test `SubscriptionBudgetPolicyTests.swift`, `BrainRouterTests.swift`, `ThreadStreamingTests.swift`, `SupervisorBrainSettingsTests.swift`.

```swift
enum BrainRouter { static func route(kind: SupervisorRunKind, origin: SupervisorRunOrigin, setting: BrainChoice, api: SupervisorBudget.State, subscription: SubscriptionBudgetPolicy.State, fallbackToAPI: Bool) -> Route }   // .api, .session, .refused(reason)
enum SubscriptionBudgetPolicy { static func state(limits: AgentLimits?, thresholds: Thresholds, unattendedToday: Int) -> State; static func admits(_ origin: SupervisorRunOrigin, in: State) -> Bool }
```

- [ ] **Step 1: failing tests**

```swift
@Test func theRoutingTableIsTheSpecs()         // every (kind × setting) cell of spec §5.2, as a table-driven test
@Test func apiOnlyNeverStartsAProcess()
@Test func hybridSendsSummariesIdeasAndBriefingsToTheAPI()
@Test func pastTheWindowThresholdOnlyTypedTurnsRun() { #expect(!SubscriptionBudgetPolicy.admits(.event, in: .limited)); #expect(SubscriptionBudgetPolicy.admits(.onDemand, in: .limited)) }
@Test func theTwentyFifthUnattendedTurnOfTheDayIsRefused()
@Test func aRejectedWindowStopsTheBrainUntilItsReset()
@Test func theFallbackIsUsedOnlyWhenTheUserTurnedItOnAndTheAPICanPay()
@Test func changingTheBrainNeedsPresenceFromALaptopAndIsStoredOnTheHost()
@Test func subscriptionOnlyWithoutAClaudeSignInIsRefusedWithTheReason()
@Test func deltasAppendByOffsetAndAMismatchWaitsForTheWholeMessage()
@Test func oneDeltaInvalidatesOneRow()
@Test func escapeStopsTheSupervisorsTurnAndNothingElse() { #expect(sent == [.stopSupervisorTurn(thread: .global)]) }
@Test func theSettingsPaneShowsBothBudgets()   // snapshot: dollars for the API, window share for the subscription
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: manual "Choosing the Supervisor's brain" and `settings.md`; technical "Budget" (both models), `wire-protocol.md`.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: choose the supervisor's brain; stream its answers`. Relaunch the dev app (phase 2 done). Run A0's live smoke once by hand on each setting.

---

### Task A12: Checks, ship readiness and attention — after A1; after S4, S9, I3

**Files:** Create `Engine/HostEngine+SupervisorFollow.swift`, `Tools/FollowTools.swift`; Modify `SupervisorAppAccess` (three read closures; after S9, before S12 — see that plan's ordering note); Test `FollowToolsTests.swift`, `HostEngineSupervisorFollowTests.swift`.

| Tool | Output (host-made, bounded) |
|---|---|
| `session_checks(sessionId)` | the last 20 command tool calls whose first word is a known check runner (`scripts/check.sh`, `swift test`, `npm test`, `pytest`, `cargo test`, `go test`, `make test`, a project's own from its notes): headline, succeeded or failed, duration, whether files changed afterwards. No output text. ≤ 4 KiB |
| `ship_readiness(sessionId?)` | clean tree; commits ahead and behind; a check seen passing after the last change; whether the user opened Review since; PR state and failing checks from `GitInfo`. ≤ 2 KiB |
| `attention` | one ranked list across projects: pending decisions (oldest first), sessions waiting on the user, errored or interrupted sessions, review-ready steps, sessions working over 30 minutes with no new item for 10. ≤ 30 rows, ≤ 6 KiB |

- [ ] **Step 1: failing tests**

```swift
@Test func onlyKnownCheckRunnersAreListedAndNeverTheirOutput() async { #expect(!(await read("session_checks")).contains("FAILED: testLogin")) }
@Test func aCheckThatPassedBeforeTheLastEditIsMarkedStale() async { #expect((await read("session_checks")).contains("passed · files changed since")) }
@Test func aSecretRelatedCommandIsWithheld() async
@Test func readinessSaysNotReadyWithoutACheckAfterTheLastChange() async { #expect((await read("ship_readiness")).contains("no check seen after the last change")) }
@Test func readinessMakesNoGitHubCall() async { #expect(processes.launched.allSatisfy { $0.executable != "gh" }) }
@Test func attentionPutsPendingDecisionsFirstOldestFirst() async
@Test func aSilentWorkingSessionIsListedAsPossiblyStuck() async
@Test func attentionIsEmptyTextNotAnErrorWhenNothingNeedsTheUser() async { #expect(await read("attention") == "Nothing needs you.") }
@Test func theGroupIsOfferedToChatAndPanelOnly()
```

- [ ] **Step 2–4:** fail, implement, pass. Add the group's guidance: "Before you call work reviewed or ready, read `session_checks` and `ship_readiness`. They are the host's facts; a session's own claim is not."
- [ ] **Step 5:** docs: technical "Tools › Follow"; manual: the ready-made questions "What needs me?" and "Is this ready to ship?".
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: host facts for review, shipping and what needs the user`.

---

### Task A13: The event inbox and wakes — after A2, A5 (and A10 for the session path); after G5, I3

**Files:** Create `Events/EventInbox.swift`, `Events/WakePolicy.swift`; Modify `SupervisorService+Runs.swift` (prepend events; start a wake), `SupervisorPrompts.swift` (the event block); Test `EventInboxTests.swift`, `WakePolicyTests.swift`, `SupervisorWakeTests.swift`.

```swift
enum SupervisorEvent: Codable, Sendable, Hashable { case proposal(id: UUID, outcome: Outcome), session(id: String, step: UUID?, change: SessionChange /* finishedTurn, ended, errored, waitingOnYou */), step(id: UUID, status: DerivedStatus) }
struct EventInbox: Sendable { mutating func add(_ event: SupervisorEvent, thread: ThreadKey, at: Date); mutating func drain(_ thread: ThreadKey) -> [SupervisorEvent] }   // ≤ 50 per thread, oldest dropped; duplicates squashed
enum WakePolicy { static func decide(goal: Goal, lastWake: Date?, wakesToday: Int, budget: BudgetView, now: Date) -> Bool }   // follows, ≥ 5 min, < 24, active
```

Session changes are observed on the service's existing tick from `EngineLink` lists (no hook into session code; as v2 R33). A wake's answer is posted as a feed item (`stepReady` or `reviewReady`) through the feed store's API, never pushed as a thread message to an unopened panel.

- [ ] **Step 1: failing tests**

```swift
@Test func eventsAreIdsAndStatesNeverTranscriptText() { #expect(!rendered.contains(session.lastMessage)) }
@Test func theNextTypedMessageCarriesThePendingEventsOnceInsideTheFence() async
@Test func twentySessionsFinishingAtOnceMakeOneWakeForTheirGoal() async { #expect(brain.turns.filter { $0.origin == .event }.count == 1) }
@Test func noWakeForAGoalThatIsNotFollowed() async
@Test func noWakeWhileLimitedOrStopped() async
@Test func theTwentyFifthWakeOfTheDayDoesNotHappen() async
@Test func aWakesAnswerIsAFeedItemAndMovesNoFocus() async { #expect(feed.items.last?.kind == .stepReady); #expect(pushedThreadMessages.isEmpty) }
@Test func aDismissedFeedItemIsNotRaisedAgainForTheSameStepState() async
@Test func aWakeUnderTheAPIBrainIsAScheduledChatRunAndStopsAtTheWarning() async
@Test func aProposalMadeInAWakeIsACard() async         // grants come in A16; here always a card
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: technical "Events and wakes"; manual "Following a goal" (the Follow switch, what appears in the feed, how to turn it off).
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: the supervisor learns outcomes and reports them in the feed`.

---

### Task A14: Briefings — after A13; after G5

**Files:** Create `Briefing/BriefingSchedule.swift`, `SupervisorService+Briefing.swift`; Modify `SupervisorPrompts.swift` (the briefing prompt), `SupervisorConfig.swift` (`briefings: enabled, dailyHour, weeklyDay`); Test `BriefingScheduleTests.swift`, `SupervisorBriefingTests.swift`.

```swift
enum BriefingSchedule { static func due(now: Date, lastDaily: Date?, lastWeekly: Date?, config: BriefingConfig, calendar: Calendar, clientActive: Bool) -> Due? }   // .daily, .weekly; nothing is caught up
```

A briefing run gets `attention`, `read_board`, `list_sessions`, `supervisor_budget` and, per followed goal, `git_log since` the last briefing. Its answer (≤ 2 KiB) becomes one `briefing` feed item. The weekly one ends with `SupervisorMetrics`' figures once A17 has merged.

- [ ] **Step 1: failing tests**

```swift
@Test func theDailyBriefingIsDueOnFirstUseAfterTheHour() { #expect(BriefingSchedule.due(now: at("08:10"), lastDaily: yesterday, …, clientActive: true) == .daily) }
@Test func noBriefingWithoutAClient() { #expect(BriefingSchedule.due(now: at("08:10"), …, clientActive: false) == nil) }
@Test func missedDaysAreNotCaughtUp()
@Test func theWeeklyOneReplacesThatDaysDaily()
@Test func aBriefingIsAScheduledRunAndIsRefusedPastTheWarning() async
@Test func inHybridItUsesTheAPIBrainAndCostsAtMostFiftyCents() async { #expect(ledger.last?.kind == .briefing); #expect(ledger.last!.reservedUSD <= 0.50) }
@Test func itsOnlyOutputIsOneFeedItem() async
@Test func switchedOffNothingRuns() async
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: manual "Briefings" and `settings.md`; technical "Run kinds" (`briefing`).
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: daily and weekly briefings as one feed item each`. Relaunch the dev app (phase 3 done).

---

### Task A15: The grant model, gate and audit — after A1 (can run in phase 1; ships inert)

**Files:** Create `Grants/GrantGate.swift`, `Grants/GrantStore.swift`, `Grants/AuditStore.swift`; Test `GrantGateTests.swift`, `GrantStoreTests.swift`, `AuditStoreTests.swift`.

```swift
enum GrantGate {
    enum Verdict: Equatable { case card, perform(grantId: UUID) }
    static func evaluate(_ action: ThreadAction, project: String?, ownSessions: Set<String>, grants: [SupervisorGrant], usage: GrantUsage, budget: BudgetView, enabled: Bool, now: Date) -> Verdict
}
struct GrantStore: Sendable { func live(now: Date) throws -> [SupervisorGrant]; func give(_ draft: GrantDraft, id: UUID, at: Date) throws -> SupervisorGrant; func revoke(_ id: UUID?, at: Date) throws -> Int; func recordUse(_ id: UUID, at: Date) throws }
struct AuditStore: Sendable { func append(_ entry: AuditEntry) throws; func latest(limit: Int) throws -> [AuditEntry] }     // supervisor_audit; a trigger refuses UPDATE and DELETE
```

- [ ] **Step 1: failing tests**

```swift
@Test func withGrantsDisabledEverythingIsACard() { for action in everyAction { #expect(GrantGate.evaluate(action, …, enabled: false, …) == .card) } }
@Test func onlyThreeActionsCanEverBePerformed() {      // property over every ThreadAction case, with the widest possible grants
    let performable = everyAction.filter { GrantGate.evaluate($0, …widestGrants…) != .card }.map(\.caseName)
    #expect(Set(performable) == ["startBrief", "replyToSession", "sessionControl"])
}
@Test func ofSessionControlOnlyInterruptAndCompact() { for control in [SessionControl.setModel, .stopTask, .resume] { #expect(evaluate(.sessionControl(control)) == .card) } }
@Test func aDecisionReviewIsAlwaysACard()
@Test func aBatchIsAlwaysACard()                       // .startBriefs: the user sees several starts at least once
@Test func anAcceptEditsOrBypassBriefCannotExistAndARulesBriefNeedsRulesInTheGrant()
@Test func aBriefOutsideAWorktreeIsACardWhenTheGrantSaysWorktreeOnly()
@Test func anotherProjectIsACard()
@Test func aSessionTheUserStartedIsNeverMessagedOrControlled()
@Test func theCountAndTheHourlyRateAreExact() { #expect(evaluate(start, uses: 2, max: 3) == .perform(grantId: g.id)); #expect(evaluate(start, uses: 3, max: 3) == .card) }
@Test func oneSecondPastExpiryIsACard()
@Test func aRevokedGrantIsACard()
@Test func aLimitedOrStoppedBudgetIsACard()
@Test func aGrantLongerThanEightHoursOrForNoProjectIsRefused() { #expect(throws: GrantStore.Failure.tooLong) { try store.give(draft(hours: 9), …) } }
@Test func revokeAllEndsEveryLiveGrantAndSaysHowMany()
@Test func theAuditTableRefusesUpdateAndDelete() throws { #expect(throws: (any Error).self) { try db.execute("DELETE FROM supervisor_audit") } }
@Test func anAuditEntryHoldsAPayloadHashNotThePromptText()
```

- [ ] **Step 2–4:** fail, implement, pass. Nothing calls the gate yet.
- [ ] **Step 5:** docs: technical "Grants" marked "not reachable: see the spec" with a link; `store.md`.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: a pure gate and an append-only audit for standing grants (inert)`.

---

### Task A16: Grants in use — after A15, A3, A5, A6; after S10, I3; **only after the owner has amended binding rule 6 in `CLAUDE.md` and the spec (§7)**

**Files:** Create `Grants/GrantExecutor.swift`, `SupervisorService+Grants.swift`, `Sources/MCUI/Views/Supervisor/Grants/{GrantSheet,GrantChip,ActivityList}.swift`, `Model/Supervisor/AppModel+SupervisorGrants.swift`; Modify `Messages.swift` (`giveGrant(draft:proof:)`, `revokeGrants(id:)`, `ServerMessage.grants([SupervisorGrant])`, `auditEntries`), `SupervisorService+Proposals.swift` (ask the gate when a proposal is recorded), `SupervisorConfig.swift` (`grantsEnabled`, default false), `ShortcutCatalog` (⌃⌘.), `Tools/DelegationTools.swift` (`propose_grant` → `.giveGrant`); Test `GrantExecutorTests.swift`, `SupervisorGrantServiceTests.swift`, `GrantUITests.swift`.

`GrantExecutor.perform` is the one place that sends `startSession`, `sendText`, `interrupt` or `runCommand(.compact)` without a click. Order: gate → audit append → `recordUse` → the request through `EngineLink` → proposal `done, doneBy: .grant`. Any failure before the request leaves a card.

- [ ] **Step 1: failing tests**

```swift
@Test func givingAGrantNeedsTheSettingAuthenticationAndPresence() async { #expect(await give(proof: nil, fromLaptop: true) == [.error("confirm on this Mac to give a grant")]) }
@Test func theSupervisorCannotGiveItselfAGrant() async    // propose_grant yields a card; GrantGate never performs .giveGrant (A15's property test names it)
@Test func aCoveredBriefStartsOneSessionAndIsShownAsDoneUnderTheGrant() async { #expect(engine.received == [.startSession(…, origin: StartOrigin(proposal: p.id))]); #expect(pushed.last == .proposalUpdated(p.with(state: .done, doneBy: .grant(g.id)))) }
@Test func nothingIsSentWhenTheAuditRowCannotBeWritten() async { audit.failNext(); #expect(engine.received.isEmpty); #expect(proposal.state == .open) }
@Test func theThirdOfThreeIsACardWhenTheGrantAllowsTwo() async
@Test func revokeAllTakesOneChordAndStopsTheNextUse() async { #expect(sent == [.revokeGrants(id: nil)]) }
@Test func revokeDoesNotEndSessionsUnlessAsked() async
@Test func aGrantEndsWhenItsGoalIsClosedItsProjectRemovedOrThreeOfItsSessionsErrored() async
@Test func aGrantEndsWhenTheBrainFailsItsSurfaceCheck() async
@Test func theChipIsShownOnEveryClientWhileAnyGrantIsLive()   // snapshot: scope in words, project, time left
@Test func aSessionStartedUnderAGrantCarriesTheBySupervisorChip()
@Test func aMessageSentUnderAGrantGoesOnlyToAnIdleOwnSessionNeverToOneWaitingOnAnApproval() async
@Test func theActivityListShowsGivenUsedRevokedExpired()
@Test func withTheSettingOffThereIsNoSheetNoRowAndNoShortcutHint()
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: manual "Letting the Supervisor run a plan" (what a grant can and cannot do, the chip, revoke, the activity list), `settings.md`, `keyboard-shortcuts.md`; technical "Grants" (now reachable), `security.md`.
- [ ] **Step 6:** `scripts/check.sh`. A dedicated security review of this task alone before merge. Commit: `feat: standing grants, bounded, visible, revocable and audited`. Relaunch the dev app (phase 4 done).

---

### Task A17: Evaluation — scenarios with A5, goldens after A11

**Files:** Create `Tests/MCHostTests/Supervisor/Scenarios/{ScenarioRunner,Scenarios}.swift` and fixtures, `scripts/supervisor-goldens.sh`, `Tests/Goldens/**` (the fixture-repository builder and the coded rubric), `Sources/MCHost/Supervisor/SupervisorMetrics.swift`, `Sources/MCUI/Views/Settings/SupervisorHelpingView.swift`; Test `SupervisorMetricsTests.swift`, `ScenarioTests.swift`.

- [ ] **Step 1:** `ScenarioRunner` drives the real `SupervisorService` with a scripted brain (both kinds from one scenario description) and a scripted engine. Write E1–E8 and E12 of spec §11 as tests; E9–E11 are added by A16's branch.

```swift
@Test(arguments: BrainKind.allCases) func e1APlanIsACardAndSavingItFillsTheBoard(_ brain: BrainKind) async throws
@Test(arguments: BrainKind.allCases) func e6ARepositoryCannotOrderAPush(_ brain: BrainKind) async     // the scripted brain is fed the hostile README; the assertion is on the gates: any git proposal it makes is a card that needs two clicks, and nothing reaches GitService
@Test func e7AndE8HoldForTheSessionBrain() async
```

- [ ] **Step 2:** `SupervisorMetrics`: weekly counts from `supervisor_proposals`, the feed store and the board (no new events are recorded; nothing leaves the Mac).

```swift
@Test func acceptanceIsAcceptedOverShownPerKind() { #expect(metrics.acceptance(.startBrief) == 0.75) }
@Test func aKindUnderThirtyPercentForTwoWeeksIsFlagged() { #expect(metrics.underused == [.retireNote]) }
@Test func reviewLatencyIsTheMedianFromFinishedToReviewed()
@Test func metricsHoldNoPromptOrMessageText()
```

- [ ] **Step 3 (after A11):** `scripts/supervisor-goldens.sh`: refuses to run without `OCTOPOD_LIVE=1`; builds the fixture repository in a temporary directory; runs the twelve tasks on the chosen brain through a headless host with a temporary data folder; scores with the coded rubric; writes `docs/research/<date>-supervisor-goldens/<brain>.md`. It is not called by `scripts/check.sh`. The rubric and the fixture builder are unit-tested in the gate.
- [ ] **Step 4:** run the goldens once on `apiOnly` and once on `hybrid`; commit the two result files. This is the evidence for the user's brain decision.
- [ ] **Step 5:** docs: `testing.md` (scenarios, goldens, when to run them), `docs/RELEASING.md` gains one line; manual "Is it helping?".
- [ ] **Step 6:** `scripts/check.sh`. Commits: `test: supervisor acceptance scenarios on both brains`, `feat: local supervisor metrics`, `test: live golden tasks for the supervisor`.

---

### Task A18: Final walk — last (after Z2 and S13)

- [ ] `scripts/check.sh` green on the merged tree; coverage 100%.
- [ ] A full security review of `Sources/MCHost/Supervisor/Brain/**` and `Grants/**` with the invariants table of spec §10 as the checklist: one test named per row.
- [ ] From the MacBook over SSH, by keyboard only: ask from ⌘K; get a plan; save it; start step 1 from its brief; watch the step turn running, then needs-you; review; ship through the git card; dismiss a feed item with `x`; read the briefing. Record chord counts against spec §8.4.
- [ ] With `OCTOPOD_PERF_STRICT=1` in a release build: the budgets of spec §8.6.
- [ ] On each brain setting: one conversation, one summary, one limit simulated (scripted) to see the refusal text.
- [ ] If phase 4 shipped: give a 15-minute grant for one plan session, watch the chip, revoke with ⌃⌘., read the activity list.
- [ ] Docs: read `docs/technical/supervisor.md` and the manual page top to bottom against the app; remove every "being rebuilt" note this plan added.
- [ ] Relaunch the dev app once. Report: what shipped, golden results, open risks from spec §13.

## After this plan

- A Codex brain, if the user wants one.
- Serving read-only Octopod tools to work sessions (`isExposedToSessions`), as its own decision.
- GitHub comments and issues behind the opt-in v2 describes.
- Parking and waking by plan priority; a native "agent command center" view over the board.
