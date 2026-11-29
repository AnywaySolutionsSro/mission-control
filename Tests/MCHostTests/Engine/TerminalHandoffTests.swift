import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// What happened, in order, across a fake tmux and the stub drivers of one test.
final class OrderLog: Sendable {
    private let entries = Mutex<[String]>([])
    var all: [String] { entries.withLock { $0 } }
    func note(_ entry: String) { entries.withLock { $0.append(entry) } }
}

/// A tmux server in memory, answering the calls of a `ScriptedRunner`: it keeps the windows
/// that were started and not killed. No tmux ever runs.
final class HandoffTmux: Sendable {
    struct State {
        var windows: Set<String> = []
        var commands: [[String]] = []
        var panes: [String: [Int32]] = [:]
        /// What `list-panes -a` prints for a window, after its name (`TmuxPane.format`):
        /// listed while the window is there.
        var listed: [String: [String]] = [:]
        /// Each window's tmux id (`$<n>`), for `list-panes -a`, `list-sessions -F
        /// #{session_id}` and `kill-session -t $<n>`.
        var ids: [String: String] = [:]
        /// The targets `kill-session` was given.
        var killTargets: [String] = []
        /// How often `list-panes -a` was asked.
        var paneListings = 0
        /// Calls that answer with a failure, by their first argument.
        var failing: Set<String> = []
        /// `kill-session` answers 0 and the window stays.
        var killLeavesWindow = false
        /// `list-sessions` writes bytes that are not UTF-8.
        var listIsGarbage = false
        /// This many of the next lists show no window at all.
        var listsHidingWindows = 0
        /// This many of the next lists also show a name that has no window.
        var listsShowingExtra: (count: Int, name: String)?
        /// After this many more lists, `list-sessions` fails.
        var failingAfterLists: Int?
        /// `new-session` answers with a failure although the window is then there (another
        /// caller started it first).
        var startFailsWithWindow = false
        /// Runs while tmux starts a window, and while it kills one.
        var onStart: (@Sendable () -> Void)?
        var onKill: (@Sendable () -> Void)?
        /// Runs once, at the next list.
        var onList: (@Sendable () -> Void)?
    }

    let state = Mutex(State())
    let order: OrderLog

    init(order: OrderLog = OrderLog()) {
        self.order = order
    }

    var windows: Set<String> { state.withLock { $0.windows } }
    /// The command of every window started, after tmux's own arguments.
    var commands: [[String]] { state.withLock { $0.commands } }

    func set(_ change: @Sendable (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    var respond: @Sendable ([String]) -> ProcessResult {
        { args in self.answer(args) }
    }

    private static let names = ["list-sessions": "tmux.list", "new-session": "tmux.new-session", "kill-session": "tmux.kill-session"]

    private func answer(_ args: [String]) -> ProcessResult {
        let call = args.first ?? ""
        if let name = Self.names[call] { order.note(name) }
        return state.withLock { state in
            if call == "new-session", state.startFailsWithWindow, let at = args.firstIndex(of: "-s") {
                state.windows.insert(args[at + 1])
                return ProcessResult(status: 1, stdout: Data(), stderr: Data("duplicate session".utf8))
            }
            guard !state.failing.contains(call) else {
                return ProcessResult(status: 1, stdout: Data(), stderr: Data("tmux said no".utf8))
            }
            switch call {
            case "list-sessions" where args.contains("#{session_id}"):
                let ids = state.windows.sorted().compactMap { state.ids[$0] }
                return ProcessResult(status: 0, stdout: Data(ids.joined(separator: "\n").utf8), stderr: Data())
            case "list-sessions":
                return Self.list(&state)
            case "new-session":
                state.onStart?()
                if let at = args.firstIndex(of: "-s"), args.indices.contains(at + 1) { state.windows.insert(args[at + 1]) }
                if let at = args.firstIndex(of: "--") { state.commands.append(Array(args[(at + 1)...])) }
            case "kill-session":
                let target = args.last ?? ""
                state.killTargets.append(target)
                let name = target.hasPrefix("$") ? state.ids.first { $0.value == target }?.key ?? "" : String(target.dropFirst())
                guard state.windows.contains(name) else {
                    return ProcessResult(status: 1, stdout: Data(), stderr: Data("can't find session".utf8))
                }
                if !state.killLeavesWindow { state.windows.remove(name) }
                state.onKill?()
            case "list-panes" where args.contains("-a"):
                state.paneListings += 1
                let lines = state.listed.sorted { $0.key < $1.key }.filter { state.windows.contains($0.key) }
                    .flatMap { name, panes in panes.map { name + "\t" + (state.ids[name] ?? "$0") + "\t" + $0 } }
                return ProcessResult(status: 0, stdout: Data(lines.joined(separator: "\n").utf8), stderr: Data())
            case "list-panes":
                let name = String((args.dropLast(2).last ?? "").dropFirst())
                let pids = state.panes[name, default: []].map(String.init).joined(separator: "\n")
                return ProcessResult(status: 0, stdout: Data(pids.utf8), stderr: Data())
            default:
                break
            }
            return ProcessResult(status: 0, stdout: Data(), stderr: Data())
        }
    }
}

extension HandoffTmux {
    fileprivate static func list(_ state: inout State) -> ProcessResult {
        if let onList = state.onList {
            state.onList = nil
            onList()
        }
        if let left = state.failingAfterLists {
            guard left > 0 else { return ProcessResult(status: 1, stdout: Data(), stderr: Data("tmux said no".utf8)) }
            state.failingAfterLists = left - 1
        }
        guard !state.listIsGarbage else { return ProcessResult(status: 0, stdout: Data([0xFF, 0xFE]), stderr: Data()) }
        var names = state.windows
        if state.listsHidingWindows > 0 {
            state.listsHidingWindows -= 1
            names = []
        }
        if let extra = state.listsShowingExtra {
            names.insert(extra.name)
            state.listsShowingExtra = extra.count > 1 ? (extra.count - 1, extra.name) : nil
        }
        return ProcessResult(status: 0, stdout: Data(names.sorted().joined(separator: "\n").utf8), stderr: Data())
    }
}

/// Processes in a table: which run, and which groups were killed.
final class FakeProcesses: Sendable {
    struct State {
        var started: [Int32: Date] = [:]
        var groups: [Int32: Int32] = [:]
        var killed: [Int32] = []
        /// A killed group's processes stay.
        var survivesKill = false
        /// A killed group's processes still show for this many more looks.
        var lingersAfterKill = 0
        var lingering: [Int32: Int] = [:]
    }

    let state = Mutex(State())
    var killed: [Int32] { state.withLock { $0.killed } }

    func run(_ pid: Int32, startedAt: Date, group: Int32? = nil) {
        state.withLock {
            $0.started[pid] = startedAt
            $0.groups[pid] = group ?? pid
        }
    }

    func end(_ pid: Int32) {
        state.withLock { $0.started[pid] = nil }
    }

    func set(_ change: @Sendable (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    var probe: OrphanReaper.Probe {
        OrphanReaper.Probe(
            startTime: { pid in
                self.state.withLock { state in
                    guard let left = state.lingering[pid] else { return state.started[pid] }
                    if left <= 1 {
                        state.lingering[pid] = nil
                        state.started[pid] = nil
                    } else {
                        state.lingering[pid] = left - 1
                    }
                    return state.started[pid] ?? nil
                }
            },
            executable: { _ in nil },
            pgid: { pid in self.state.withLock { $0.groups[pid] } },
            killGroup: { group, _ in
                self.state.withLock { state in
                    state.killed.append(group)
                    guard !state.survivesKill else { return }
                    for (pid, owner) in state.groups where owner == group {
                        if state.lingersAfterKill > 0 {
                            state.lingering[pid] = state.lingersAfterKill
                        } else {
                            state.started[pid] = nil
                        }
                    }
                }
            })
    }
}

@Suite struct TerminalHandoffTests {
    static let claudePath = "/opt/claude/bin/claude"
    static let codexPath = "/opt/codex/bin/codex"
    static let conversation = "00000000-0000-4000-8000-0000000000c1"
    static let started = Date(timeIntervalSince1970: 1_800_000_000)

    let fake = HandoffTmux()
    let processes = FakeProcesses()
    let cwd = URL(fileURLWithPath: "/work/demo")

    private func handoff(
        claude: String? = claudePath, codex: String? = codexPath, appEnvironment: [String: String] = [:]
    ) -> TerminalHandoff {
        let runner = ScriptedRunner(respond: fake.respond)
        let tmux = TmuxController(
            runner: runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake", sleep: { _ in },
            appEnvironment: appEnvironment)
        return TerminalHandoff(tmux: tmux, claude: { claude }, codex: { codex }, probe: processes.probe)
    }

    private func session(_ agent: AgentKind = .claude, mode: PermissionMode = .rules, name: String = "demo-c1") -> SessionInfo {
        SessionInfo(
            id: "s-1", name: name, projectPath: "/work/demo", status: .idle, lastActivity: Self.started, task: nil,
            agent: agent, permissionMode: mode, drive: .structured)
    }

    // MARK: The command

    @Test func claudeResumesByConversationIdInTheSessionsMode() async throws {
        let command = try await handoff().command(for: session(mode: .acceptEdits), conversationId: Self.conversation)
        #expect(command == [Self.claudePath, "--resume", Self.conversation, "--permission-mode", "acceptEdits"])
    }

    @Test func codexResumesByThreadId() async throws {
        let command = try await handoff().command(for: session(.codex), conversationId: Self.conversation)
        // `--` keeps the id from ever being read as an option (`CodexLaunch.terminalResume`).
        #expect(command == [Self.codexPath, "resume", "--", Self.conversation])
    }

    @Test(arguments: ["", "-p", "--dangerously-skip-permissions", "not-a-uuid", "../../etc/passwd", "a\u{1B}[31m",
                      "00000000-0000-4000-8000-0000000000c1\n--help", String(repeating: "a", count: 4_096), "🙂"])
    func anIdThatIsNotAConversationIdNeverReachesACommandLine(id: String) async {
        for agent in [AgentKind.claude, .codex] {
            await #expect(throws: HandoffFailure.noConversation) {
                try await handoff().command(for: session(agent), conversationId: id)
            }
        }
    }

    @Test func anAgentThatIsNotInstalledHasNoCommand() async {
        await #expect(throws: HandoffFailure.agentMissing) {
            try await handoff(codex: nil).command(for: session(.codex), conversationId: Self.conversation)
        }
        await #expect(throws: HandoffFailure.agentMissing) {
            try await handoff(claude: nil).command(for: session(), conversationId: Self.conversation)
        }
        await #expect(throws: HandoffFailure.agentMissing) {
            try await handoff().command(for: session(.unknown), conversationId: Self.conversation)
        }
        // A path that is not absolute, or holds a control character, is never run.
        for path in ["claude", "/opt/cl\u{07}aude"] {
            await #expect(throws: HandoffFailure.agentMissing) {
                try await handoff(claude: path).command(for: session(), conversationId: Self.conversation)
            }
            await #expect(throws: HandoffFailure.agentMissing) {
                try await handoff(codex: path).command(for: session(.codex), conversationId: Self.conversation)
            }
        }
    }

    // MARK: Opening

    @Test func openingStartsTheResumeCommandInAWindowNamedForTheSession() async throws {
        let handoff = handoff()
        try await handoff.open(session(), conversationId: Self.conversation, cwd: cwd, env: ["PATH": "/usr/bin"], isDriven: false)
        #expect(fake.windows == ["demo-c1"])
        #expect(fake.commands.last?.suffix(5) == [Self.claudePath, "--resume", Self.conversation, "--permission-mode", "default"])
        #expect(fake.order.all == ["tmux.list", "tmux.new-session"])
        #expect(await handoff.isOpen(session()))
    }

    @Test func theHandoffRefusesWhileADriverLives() async {
        await #expect(throws: HandoffFailure.stillDriven) {
            try await handoff().open(session(), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: true)
        }
        // Nothing was asked of tmux.
        #expect(fake.order.all.isEmpty)
    }

    @Test func aSecondWindowForTheSessionIsRefused() async throws {
        let handoff = handoff()
        try await handoff.open(session(), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: false)
        await #expect(throws: HandoffFailure.alreadyOpen) {
            try await handoff.open(session(), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: false)
        }
        #expect(fake.commands.count == 1)
    }

    @Test func aTmuxThatCannotSayWhatItHasCountsAsOpenAndOpensNothing() async {
        for garbage in [false, true] {
            fake.set { state in
                state.listIsGarbage = garbage
                state.failing = garbage ? [] : ["list-sessions"]
            }
            #expect(await handoff().isOpen(session()))
            await #expect(throws: HandoffFailure.tmux(TerminalHandoff.listCode)) {
                try await handoff().open(session(), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: false)
            }
            fake.set { $0 = HandoffTmux.State() }
        }
        #expect(fake.commands.isEmpty)
    }

    @Test func aWindowThatCannotBeStartedIsNotLeftBehind() async {
        fake.set { $0.failing = ["new-session"] }
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.startCode)) {
            try await handoff().open(session(), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: false)
        }
        #expect(fake.order.all == ["tmux.list", "tmux.new-session", "tmux.kill-session"])
        // A name tmux could read as a target, or an environment key that is not one, starts nothing.
        fake.set { $0 = HandoffTmux.State() }
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.startCode)) {
            try await handoff().open(session(name: "a.b:c"), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: false)
        }
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.startCode)) {
            try await handoff().open(session(), conversationId: Self.conversation, cwd: cwd, env: ["A=B": "x"], isDriven: false)
        }
        #expect(fake.windows.isEmpty)
    }

    // MARK: Closing

    @Test func closingKillsTheWindowAndWaitsUntilTmuxReportsItGone() async throws {
        let handoff = handoff()
        try await handoff.open(session(), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: false)
        try await handoff.close(session())
        #expect(fake.order.all.suffix(2) == ["tmux.kill-session", "tmux.list"])
        #expect(await !handoff.isOpen(session()))
        // A window that is gone already closes without a complaint.
        try await handoff.close(session())
    }

    @Test func aWindowThatStaysIsNeverReportedClosed() async throws {
        let handoff = handoff()
        try await handoff.open(session(), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: false)
        fake.set { $0.killLeavesWindow = true }
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.stillOpenCode)) { try await handoff.close(session()) }
        // Asked a bounded number of times.
        #expect(fake.order.all.filter { $0 == "tmux.list" }.count == 1 + TerminalHandoff.closePolls)
        fake.set { $0 = HandoffTmux.State(); $0.failing = ["list-sessions"] }
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.listCode)) { try await handoff.close(session()) }
    }

    @Test func closingWaitsForTheTerminalsAgentToBeGone() async throws {
        let handoff = handoff()
        try await handoff.open(session(), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: false)
        fake.set { $0.panes["demo-c1"] = [4_242, 0, 77] }
        processes.run(4_242, startedAt: Self.started)
        let running = await handoff.processes(of: session())
        // A pid that does not run is not a process of the window.
        #expect(running == [ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: Self.started)])
        // A process whose group cannot be read is still followed, and can never be killed.
        processes.set { $0.groups[4_242] = nil }
        #expect(await handoff.processes(of: session()) == [ProcessIdentity(pid: 4_242, pgid: 0, startedAt: Self.started)])
        processes.set { $0.groups[4_242] = 4_242 }
        // The window closes, the agent ignores it: it is killed by the identity it had, and then it is gone.
        try await handoff.close(session(), processes: running)
        #expect(processes.killed == [4_242])
    }

    @Test func anAgentThatOutlivesItsWindowKeepsTheHandoffOpen() async throws {
        let handoff = handoff()
        try await handoff.open(session(), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: false)
        fake.set { $0.panes["demo-c1"] = [4_242] }
        processes.run(4_242, startedAt: Self.started)
        processes.set { $0.survivesKill = true }
        // The processes are read from the window when the caller knows none.
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.stillRunningCode)) { try await handoff.close(session()) }
        #expect(processes.killed == [4_242])
    }

    @Test func onlyTheSameProcessLeadingItsOwnGroupIsEverKilled() async throws {
        let handoff = handoff()
        // The pid now belongs to another program (another start time): the agent is gone.
        processes.run(4_242, startedAt: Self.started.addingTimeInterval(60))
        try await handoff.close(session(), processes: [ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: Self.started)])
        #expect(processes.killed.isEmpty)
        // A process in somebody else's group, in no readable group, or with a pid nobody may
        // signal, is left alone: the hand-off stays open instead.
        processes.run(50, startedAt: Self.started, group: 7)
        processes.run(1, startedAt: Self.started)
        processes.run(60, startedAt: Self.started)
        processes.set { $0.groups[60] = nil }
        // Nor is the host's own group ever a target.
        processes.run(getpgrp(), startedAt: Self.started)
        for pid: Int32 in [50, 1, 60, getpgrp()] {
            let known = [ProcessIdentity(pid: pid, pgid: pid, startedAt: Self.started)]
            await #expect(throws: HandoffFailure.tmux(TerminalHandoff.stillRunningCode)) {
                try await handoff.close(session(), processes: known)
            }
        }
        #expect(processes.killed.isEmpty)
        // A recorded start time that cannot be compared proves nothing: never "gone".
        for unreadable in [-Double.infinity, .nan, -1] {
            let known = [ProcessIdentity(pid: 4_000, pgid: 4_000, startedAt: Date(timeIntervalSince1970: unreadable))]
            await #expect(throws: HandoffFailure.tmux(TerminalHandoff.stillRunningCode)) {
                try await handoff.close(session(), processes: known)
            }
        }
        #expect(processes.killed.isEmpty)
    }

    // MARK: The sign-in window

    @Test func theSignInOpensInAWindowAClientCanAttachTo() async throws {
        let handoff = handoff()
        let name = try await handoff.openSignIn(.claude, cwd: cwd, env: ["BROWSER": "/usr/bin/true"])
        #expect(name == "login-claude")
        #expect(name == LoginCoordinator.windowName(.claude))
        // The subscription sign-in, on the sessions' server: never `--console`.
        #expect(fake.commands.last?.suffix(3) == [Self.claudePath, "auth", "login"])
        #expect(fake.windows == ["login-claude"])
        #expect(await handoff.signInIsOpen(.claude) == true)
        // A second press keeps the sign-in under way.
        #expect(try await handoff.openSignIn(.claude, cwd: cwd, env: [:]) == name)
        #expect(fake.commands.count == 1)
        try await handoff.closeSignIn(.claude)
        #expect(fake.order.all.suffix(2) == ["tmux.kill-session", "tmux.list"])
        #expect(await handoff.signInIsOpen(.claude) == false)
    }

    @Test func onlyAnInstalledClaudeSignsInInATerminal() async {
        for agent in [AgentKind.codex, .unknown] {
            await #expect(throws: HandoffFailure.agentMissing) { try await handoff().openSignIn(agent, cwd: cwd, env: [:]) }
        }
        for path in [nil, "claude", "/opt/cl\u{07}aude"] as [String?] {
            await #expect(throws: HandoffFailure.agentMissing) {
                try await handoff(claude: path).openSignIn(.claude, cwd: cwd, env: [:])
            }
        }
        #expect(fake.order.all.isEmpty)
    }

    @Test func aSignInThatCannotOpenSaysSoAndLeavesNoWindow() async {
        fake.set { $0.failing = ["list-sessions"] }
        #expect(await handoff().signInIsOpen(.claude) == nil)
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.listCode)) { try await handoff().openSignIn(.claude, cwd: cwd, env: [:]) }
        fake.set { $0.failing = ["new-session"] }
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.startCode)) { try await handoff().openSignIn(.claude, cwd: cwd, env: [:]) }
        // Nothing is killed: a window that is there would be somebody's sign-in.
        #expect(fake.order.all.suffix(2) == ["tmux.new-session", "tmux.list"])
        #expect(fake.windows.isEmpty)
    }

    @Test func aSignInStartedByAnotherCallerMeanwhileIsKept() async throws {
        // The start fails because the window appeared between the look and the start.
        fake.set { $0.startFailsWithWindow = true }
        #expect(try await handoff().openSignIn(.claude, cwd: cwd, env: [:]) == "login-claude")
        #expect(fake.windows == ["login-claude"])
        #expect(!fake.order.all.contains("tmux.kill-session"))
        // tmux cannot say whether it is there: the failure is told, and still nothing is killed.
        fake.set { $0 = HandoffTmux.State(); $0.failing = ["new-session"]; $0.failingAfterLists = 1 }
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.listCode)) { try await handoff().openSignIn(.claude, cwd: cwd, env: [:]) }
        #expect(!fake.order.all.contains("tmux.kill-session"))
    }

    // MARK: What the window is started with

    @Test func theWindowKeepsWhatItIsGivenAndLosesTheAppsKeys() async throws {
        let app = ["ANTHROPIC_API_KEY": "never-passed-on", "CLAUDE_CONFIG_DIR": "/app/claude", "CLAUDE_CODE_CHILD_SESSION": "1", "HOME": "/h"]
        let handoff = handoff(appEnvironment: app)
        let env = ["PATH": "/usr/bin", "CLAUDE_CONFIG_DIR": "/work/claude-config"]
        try await handoff.open(session(), conversationId: Self.conversation, cwd: cwd, env: env, isDriven: false)
        let command = try #require(fake.commands.last)
        // The app's agent and secret variables are removed in front of the command; what the
        // window was given on purpose is not.
        #expect(command.prefix(6) == ["/usr/bin/env", "-u", "ANTHROPIC_API_KEY", "-u", "CLAUDE_CODE_CHILD_SESSION", "PATH=/usr/bin"])
        #expect(!command.contains("CLAUDE_CONFIG_DIR"))
        #expect(!command.joined(separator: " ").contains("never-passed-on"))
        // The sign-in window is started the same way.
        _ = try await handoff.openSignIn(.claude, cwd: cwd, env: ["CLAUDE_CONFIG_DIR": "/work/claude-config", "BROWSER": "/usr/bin/true"])
        #expect(fake.commands.last?.prefix(5) == ["/usr/bin/env", "-u", "ANTHROPIC_API_KEY", "-u", "CLAUDE_CODE_CHILD_SESSION"])
    }

    @Test func theTerminalGetsThePathAndClaudesConfigFolderOnly() {
        let scrubbed = ["PATH": "/usr/bin", "CLAUDE_CONFIG_DIR": "/work/claude-config", "HOME": "/h", "LANG": "en", "SSH_AUTH_SOCK": "/s"]
        #expect(HostEngine.terminalEnvironment(scrubbed, for: .claude) == ["PATH": "/usr/bin", "CLAUDE_CONFIG_DIR": "/work/claude-config"])
        // Codex has no use for Claude's folder.
        #expect(HostEngine.terminalEnvironment(scrubbed, for: .codex) == ["PATH": "/usr/bin"])
        #expect(HostEngine.terminalEnvironment([:], for: .claude).isEmpty)
        // What the engine scrubs first never holds a key.
        let raw = ["ANTHROPIC_API_KEY": "k", "CLAUDE_CONFIG_DIR": "/c", "PATH": "/app", "CLAUDE_CODE_X": "1"]
        #expect(HostEngine.terminalEnvironment(AgentEnvironment.scrubbed(raw, path: "/login"), for: .claude) == ["PATH": "/login", "CLAUDE_CONFIG_DIR": "/c"])
    }

    @Test(arguments: ["/work/#(touch pwned)", "/work/#{pane_pid}", "/work/a#b", "relative/path", "", "/work/a\u{1B}b", "/work/a\nb"])
    func aFolderTmuxWouldExpandStartsNothing(folder: String) async {
        let cwd = URL(fileURLWithPath: folder.isEmpty ? "x" : folder)
        #expect(!TmuxController.isSafeDirectory(folder))
        // `URL(fileURLWithPath:)` makes a relative path absolute, so those are checked above only.
        guard !TmuxController.isSafeDirectory(cwd.path) else { return }
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.startCode)) {
            try await handoff().open(session(), conversationId: Self.conversation, cwd: cwd, env: [:], isDriven: false)
        }
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.startCode)) { try await handoff().openSignIn(.claude, cwd: cwd, env: [:]) }
        #expect(!fake.order.all.contains("tmux.new-session"))
        #expect(fake.windows.isEmpty)
    }

    @Test func aKilledAgentIsGivenAMomentToGo() async throws {
        let handoff = handoff()
        processes.run(4_242, startedAt: Self.started)
        processes.set { $0.lingersAfterKill = TerminalHandoff.killPolls - 1 }
        try await handoff.close(session(), processes: [ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: Self.started)])
        #expect(processes.killed == [4_242])
        // Longer than the bound, and the hand-off stays open.
        processes.run(4_243, startedAt: Self.started)
        processes.set { $0.lingersAfterKill = TerminalHandoff.killPolls + 5 }
        await #expect(throws: HandoffFailure.tmux(TerminalHandoff.stillRunningCode)) {
            try await handoff.close(session(), processes: [ProcessIdentity(pid: 4_243, pgid: 4_243, startedAt: Self.started)])
        }
    }

    @Test func aWindowWithUnreadablePanesHasNoProcesses() async {
        fake.set { $0.failing = ["list-panes"] }
        #expect(await handoff().processes(of: session()).isEmpty)
        // More panes than a window of ours has are not all followed.
        fake.set { $0 = HandoffTmux.State(); $0.panes["demo-c1"] = Array(100..<200) }
        for pid in Int32(100)..<200 { processes.run(pid, startedAt: Self.started) }
        #expect(await handoff().processes(of: session()).count == TerminalHandoff.maxProcesses)
    }
}
