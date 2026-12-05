import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Reading tmux's pane listing and an agent's command line (`TmuxPane`, `LingeringTerminals`).
/// Everything here is text a test writes: no tmux runs, and the probe is a table.
struct LingeringTerminalsTests {
    private static let id = "AAAAAAAA-0000-4000-8000-0000000000A7"
    private static let other = "BBBBBBBB-0000-4000-8000-0000000000B7"
    private static let started = Date(timeIntervalSince1970: 1_800_000_100)

    private static func pane(_ session: String, _ pid: Int32, _ command: String, path: String = "/tmp", dead: Bool = false) -> TmuxPane {
        TmuxPane(session: session, sessionId: "$\(pid)", pid: pid, dead: dead, path: path, command: command)
    }

    /// Every pid but `gone` started at `started`; `programs` names what the kernel says runs.
    private static func probe(gone: Set<Int32> = [], programs: [Int32: String] = [:]) -> OrphanReaper.Probe {
        OrphanReaper.Probe(
            startTime: { gone.contains($0) ? nil : started }, executable: { programs[$0] }, pgid: { $0 }, killGroup: { _, _ in })
    }

    @Test func aListingIsReadLineByLine() {
        let listing = [
            "demo-1\t$1\t5001\t0\t/tmp/demo\t/opt/claude/bin/claude --resume \(Self.id)",
            "demo-2\t$2\t5002\t1\t\tcodex",
            // The command keeps its tabs: it is the last field.
            "demo-3\t$3\t5003\t0\t/tmp\tclaude\t--resume\t\(Self.id)",
            "", "short\t$1\t1", "bad name\t$4\t5004\t0\t/\tclaude", "-dash\t$5\t5005\t0\t/\tclaude", "demo-4\t$6\t1\t0\t/\tclaude",
            "demo-5\t$7\tx\t0\t/\tclaude", "demo-6\t$8\t5006\t2\t/\tclaude", "demo-7\t$9\t99999999999\t0\t/\tclaude",
            "demo-9\t10\t5009\t0\t/\tclaude", "demo-a\t$\t5010\t0\t/\tclaude", "demo-b\t$1234567890123\t5011\t0\t/\tclaude",
            "demo-c\t$1x\t5012\t0\t/\tclaude",
        ].joined(separator: "\n")
        #expect(TmuxPane.parse(listing) == [
            TmuxPane(session: "demo-1", sessionId: "$1", pid: 5_001, dead: false, path: "/tmp/demo", command: "/opt/claude/bin/claude --resume \(Self.id)"),
            TmuxPane(session: "demo-2", sessionId: "$2", pid: 5_002, dead: true, path: "", command: "codex"),
            TmuxPane(session: "demo-3", sessionId: "$3", pid: 5_003, dead: false, path: "/tmp", command: "claude\t--resume\t\(Self.id)"),
        ])
    }

    /// Z3 M-6: an old engine's TUI whose start prompt makes its line longer than
    /// `maxLineBytes` is still listed, with its conversation: the command is cut, never the
    /// line skipped. A cut inside a character leaves a replacement character, not a trap.
    @Test func anOverLongLineIsCutAndKeepsItsConversation() throws {
        let prompt = String(repeating: "\\303\\251 \\\"quoted\\\" ", count: 2_000)
        let line = "demo-8\t$10\t5008\t0\t/tmp/demo\t/opt/claude/bin/claude --resume \(Self.id) '\(prompt)'"
        #expect(line.utf8.count > TmuxPane.maxLineBytes)
        let pane = try #require(TmuxPane.parse(line).first)
        #expect(pane.session == "demo-8" && pane.pid == 5_008 && pane.path == "/tmp/demo")
        #expect(pane.command.hasPrefix("/opt/claude/bin/claude --resume \(Self.id) '"))
        #expect(pane.command.utf8.count < TmuxPane.maxLineBytes)
        let found = LingeringTerminals.find(in: [pane], excluding: [], probe: Self.probe())
        #expect(found.map(\.conversationId) == [Self.id.lowercased()])
        // Cut inside a two-byte character.
        let wide = "demo-9\t$11\t5009\t0\t/\tclaude " + String(repeating: "é", count: TmuxPane.maxLineBytes)
        let cut = try #require(TmuxPane.parse(wide).first)
        #expect(cut.command.hasPrefix("claude é") && cut.command.utf8.count <= TmuxPane.maxLineBytes)
    }

    @Test func atMostSoManyPanesAreRead() {
        let listing = (0..<(TmuxPane.maxPanes + 10)).map { "s-\($0)\t$\($0)\t\(5_000 + $0)\t0\t/\tclaude" }.joined(separator: "\n")
        #expect(TmuxPane.parse(listing).count == TmuxPane.maxPanes)
    }

    @Test(arguments: [
        ("/usr/bin/env -u CLAUDECODE -u CODEX_HOME PATH=/usr/bin /opt/claude/bin/claude --settings /x --session-id \(id)", AgentKind.claude, id),
        ("claude --resume=\(id) --permission-mode default", .claude, id),
        ("claude -r \(id)", .claude, id),
        ("claude --session-id=\(id)", .claude, id),
        ("\"/opt/claude/bin/claude\" --resume '\(id)'", .claude, id),
        // `--resume` without a value: the reading goes on to the next option.
        ("claude --resume --session-id \(id)", .claude, id),
        ("claude --resume= -r \(id)", .claude, id),
        ("claude -- --resume \(id)", .claude, nil),
        ("claude --resume not-a-uuid", .claude, nil),
        ("claude --resume", .claude, nil),
        ("/opt/codex/bin/codex resume \(id) --cd /tmp", .codex, id),
        ("codex resume -- \(id)", .codex, id),
        ("codex --cd /tmp resume \(id)", .codex, nil),
        ("codex resume", .codex, nil),
        ("env codex", .codex, nil),
    ] as [(String, AgentKind, String?)])
    func anAgentsCommandLineNamesItsConversation(command: String, agent: AgentKind, conversation: String?) {
        let found = LingeringTerminals.agentCommand(command)
        #expect(found?.agent == agent)
        #expect(found?.conversation == conversation?.lowercased())
    }

    @Test(arguments: [
        ("codex --cd /work/demo --sandbox workspace-write", "/work/demo"),
        ("codex -C /work/demo", "/work/demo"),
        ("codex --cd=/work/demo", "/work/demo"),
        ("codex --cd relative", nil),
        ("codex --cd", nil),
        ("codex -- --cd /work/demo", nil),
    ] as [(String, String?)])
    func codexNamesItsFolder(command: String, folder: String?) {
        #expect(LingeringTerminals.agentCommand(command)?.folder == folder)
    }

    @Test(arguments: ["", "/bin/zsh -l", "/usr/bin/env", "/usr/bin/env PATH=/x", "claudette --resume x", "node /opt/claude/cli.js", "env -u",
                      "/ --resume x", "// claude"])
    func anythingElseIsNoAgentByItsCommand(command: String) {
        #expect(LingeringTerminals.agentCommand(command) == nil)
    }

    @Test func aTuiWhoseCommandDoesNotReadIsStillSeen() {
        // A path with a space is split by tmux's quoting; the word still names the program.
        let spaced = Self.pane("a", 20, "'/Applications/My Tools/claude' --resume \(Self.id)")
        #expect(LingeringTerminals.reading(spaced) { _ in nil } == LingeringTerminals.Reading(agent: .claude, conversation: nil, folder: nil))
        // A shell that runs the agent: the kernel names the program.
        let shell = Self.pane("b", 21, "/bin/zsh -l")
        #expect(LingeringTerminals.reading(shell) { _ in "/opt/codex/bin/codex" } == LingeringTerminals.Reading(agent: .codex, conversation: nil, folder: nil))
        #expect(LingeringTerminals.reading(shell) { _ in "/bin/zsh" } == nil)
    }

    @Test func hostileWordsNameNoConversation() {
        for word in ["../\(Self.id)", "-\(Self.id)", "\(Self.id)\u{0}", "\(Self.id)é", "🙂", String(repeating: "a", count: 4096)] {
            #expect(LingeringTerminals.agentCommand("claude --resume \(word)")?.conversation == nil)
        }
        let many = "claude " + Array(repeating: "-x", count: LingeringTerminals.maxTokens).joined(separator: " ") + " --resume \(Self.id)"
        #expect(LingeringTerminals.agentCommand(many)?.conversation == nil)
    }

    @Test func eachTmuxSessionIsFoundOnceByItsFirstAgentPane() {
        let panes = [
            Self.pane("a", 10, "/bin/zsh"),
            Self.pane("a", 11, "claude --resume \(Self.id)"),
            Self.pane("a", 12, "codex"),
            Self.pane("skip", 13, "claude"),
            Self.pane(String(repeating: "x", count: LingeringTerminals.maxNameBytes + 1), 14, "claude", path: "/"),
            Self.pane("gone", 15, "claude", path: "/"),
            Self.pane("cd", 16, "codex --cd /var/empty", path: "/elsewhere"),
            Self.pane("nowhere", 17, "claude", path: "relative"),
        ]
        let found = LingeringTerminals.find(in: panes, excluding: ["skip"], probe: Self.probe(gone: [15]))
        #expect(found.map(\.name) == ["a", "cd", "nowhere"])
        #expect(found[0] == LingeringTerminal(
            name: "a", sessionId: "$11", agent: .claude, conversationId: Self.id.lowercased(),
            folder: LingeringTerminals.canonical("/tmp"), pid: 11, startedAt: Self.started))
        #expect(found[0].identity == ProcessIdentity(pid: 11, pgid: 11, startedAt: Self.started))
        #expect(found[0].wire.id == "terminal:a")
        // Codex's `--cd` wins over the pane's folder; a folder that is not absolute is unknown.
        #expect(found[1].folder == LingeringTerminals.canonical("/var/empty"))
        #expect(found[2].folder == nil)
    }

    @Test func aTuiHoldsItsConversationAndEveryOneOfItsAgentInItsFolder() {
        let tui = LingeringTerminal(
            name: "a", sessionId: "$1", agent: .claude, conversationId: Self.id.lowercased(), folder: LingeringTerminals.canonical("/tmp"),
            pid: 11, startedAt: Self.started)
        #expect(tui.holds(agent: .codex, conversation: Self.id, folder: "/elsewhere"))
        #expect(tui.holds(agent: .claude, conversation: Self.other, folder: "/tmp/"))
        #expect(tui.holds(agent: .claude, conversation: Self.other, folder: nil))
        #expect(!tui.holds(agent: .claude, conversation: Self.other, folder: "/elsewhere"))
        #expect(!tui.holds(agent: .codex, conversation: Self.other, folder: "/tmp"))
        let nowhere = LingeringTerminal(
            name: "b", sessionId: "$2", agent: .codex, conversationId: nil, folder: nil, pid: 12, startedAt: Self.started)
        #expect(nowhere.holds(agent: .codex, conversation: Self.other, folder: "/anywhere"))
    }
}
