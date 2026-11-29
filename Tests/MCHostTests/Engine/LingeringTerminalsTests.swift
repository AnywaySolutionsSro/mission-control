import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Reading tmux's pane listing and an agent's command line (`TmuxPane`, `LingeringTerminals`).
/// Everything here is text a test writes: no tmux runs.
struct LingeringTerminalsTests {
    private static let id = "AAAAAAAA-0000-4000-8000-0000000000A7"
    private static let started = Date(timeIntervalSince1970: 1_800_000_100)

    @Test func aListingIsReadLineByLine() {
        let listing = [
            "demo-1\t5001\t0\t/tmp/demo\t/opt/claude/bin/claude --resume \(Self.id)",
            "demo-2\t5002\t1\t\tcodex",
            // The command keeps its tabs: it is the last field.
            "demo-3\t5003\t0\t/tmp\tclaude\t--resume\t\(Self.id)",
            "", "short\t1", "bad name\t5004\t0\t/\tclaude", "-dash\t5005\t0\t/\tclaude", "demo-4\t1\t0\t/\tclaude",
            "demo-5\tx\t0\t/\tclaude", "demo-6\t5006\t2\t/\tclaude", "demo-7\t99999999999\t0\t/\tclaude",
            "demo-8\t5008\t0\t/\t" + String(repeating: "a", count: TmuxPane.maxLineBytes),
        ].joined(separator: "\n")
        let panes = TmuxPane.parse(listing)
        #expect(panes == [
            TmuxPane(session: "demo-1", pid: 5_001, dead: false, path: "/tmp/demo", command: "/opt/claude/bin/claude --resume \(Self.id)"),
            TmuxPane(session: "demo-2", pid: 5_002, dead: true, path: "", command: "codex"),
            TmuxPane(session: "demo-3", pid: 5_003, dead: false, path: "/tmp", command: "claude\t--resume\t\(Self.id)"),
        ])
    }

    @Test func atMostSoManyPanesAreRead() {
        let listing = (0..<(TmuxPane.maxPanes + 10)).map { "s-\($0)\t\(5_000 + $0)\t0\t/\tclaude" }.joined(separator: "\n")
        #expect(TmuxPane.parse(listing).count == TmuxPane.maxPanes)
    }

    @Test(arguments: [
        ("/usr/bin/env -u CLAUDECODE -u CODEX_HOME PATH=/usr/bin /opt/claude/bin/claude --settings /x --session-id \(id)", AgentKind.claude, id),
        ("claude --resume=\(id) --permission-mode default", .claude, id),
        ("claude -r \(id)", .claude, id),
        ("claude --session-id=\(id)", .claude, id),
        ("\"/opt/claude/bin/claude\" --resume '\(id)'", .claude, id),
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
        #expect(found?.0 == agent)
        #expect(found?.1 == conversation?.lowercased())
    }

    // A program path with a space is split by tmux's quoting into words that name nothing.
    @Test(arguments: ["", "/bin/zsh -l", "'/Applications/My Tools/claude' --resume x", "/usr/bin/env", "/usr/bin/env PATH=/x", "claudette --resume x", "node /opt/claude/cli.js", "env -u"])
    func anythingElseIsNoAgent(command: String) {
        #expect(LingeringTerminals.agentCommand(command) == nil)
    }

    @Test func hostileWordsNameNoConversation() {
        for word in ["../\(Self.id)", "-\(Self.id)", "\(Self.id)\u{0}", "\(Self.id)é", "🙂", String(repeating: "a", count: 4096)] {
            #expect(LingeringTerminals.agentCommand("claude --resume \(word)")?.1 == nil)
        }
        let many = "claude " + Array(repeating: "-x", count: LingeringTerminals.maxTokens).joined(separator: " ") + " --resume \(Self.id)"
        #expect(LingeringTerminals.agentCommand(many)?.1 == nil)
    }

    @Test func eachTmuxSessionIsFoundOnceByItsFirstAgentPane() {
        let panes = [
            TmuxPane(session: "a", pid: 10, dead: false, path: "/tmp", command: "/bin/zsh"),
            TmuxPane(session: "a", pid: 11, dead: false, path: "/tmp", command: "claude --resume \(Self.id)"),
            TmuxPane(session: "a", pid: 12, dead: false, path: "/tmp", command: "codex"),
            TmuxPane(session: "skip", pid: 13, dead: false, path: "/tmp", command: "claude"),
            TmuxPane(session: String(repeating: "x", count: LingeringTerminals.maxNameBytes + 1), pid: 14, dead: false, path: "/", command: "claude"),
            TmuxPane(session: "gone", pid: 15, dead: false, path: "/", command: "claude"),
        ]
        let found = LingeringTerminals.find(in: panes, excluding: ["skip"]) { $0 == 15 ? nil : Self.started }
        #expect(found == [LingeringTerminal(
            name: "a", agent: .claude, conversationId: Self.id.lowercased(), cwd: "/tmp", pid: 11, startedAt: Self.started)])
        #expect(found[0].identity == ProcessIdentity(pid: 11, pgid: 11, startedAt: Self.started))
        #expect(found[0].wire.id == "terminal:a")
    }
}
