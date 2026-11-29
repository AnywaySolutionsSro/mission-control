import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X4: app-server's answers to Octopod's command requests, read as untrusted (`CodexReplies`).
@Suite struct CodexRepliesTests {
    static let cwd = "/ws"

    static func match(_ path: JSONValue, root: JSONValue = .string(cwd), kind: JSONValue = "file") -> JSONValue {
        ["root": root, "path": path, "match_type": kind, "file_name": "x", "score": 1]
    }

    static func table(_ output: CommandOutput?) -> (title: String, rows: [[String]]) {
        if case .table(let title, let rows) = output { (title, rows) } else { ("", []) }
    }

    static func text(_ output: CommandOutput?) -> String {
        if case .text(let text) = output { text } else { "" }
    }

    // MARK: Files

    @Test func aMatchIsKeptOnlyAsAPathUnderTheFolder() {
        let long = String(repeating: "p", count: CodexShown.pathLength + 1)
        let reply: JSONValue = ["files": [
            Self.match("a.txt"), Self.match("a.txt"), Self.match("dir/sub", kind: "directory"), Self.match("-n 🙂 e\u{301}.txt"),
            Self.match("/etc/passwd"), Self.match("../up"), Self.match("a/../b"), Self.match("a//b"), Self.match("./a"), Self.match("a/"),
            Self.match("~/x"), Self.match(""), Self.match("rtl\u{202E}.txt"), Self.match("esc\u{1B}[0m"), Self.match(.string(long)), Self.match(7),
            Self.match("other.txt", root: "/elsewhere"), Self.match("noroot.txt", root: .null), Self.match("link.txt", kind: "symlink"),
            Self.match("nokind.txt", kind: .null), "text", .null,
        ]]
        #expect(CodexReplies.files(reply, cwd: Self.cwd) == [
            FileMatch(path: "a.txt", isDirectory: false), FileMatch(path: "dir/sub", isDirectory: true),
            FileMatch(path: "-n 🙂 e\u{301}.txt", isDirectory: false),
        ])
        // An answer without a list is not "nothing found".
        for unreadable: JSONValue in [.null, [:], ["files": "text"], ["files": [:]], "text"] {
            #expect(CodexReplies.files(unreadable, cwd: Self.cwd) == nil)
        }
        #expect(CodexReplies.files(["files": []], cwd: Self.cwd) == [])
    }

    @Test func theMatchesAreBounded() {
        let many = (0..<5_000).map { Self.match(.string("f\($0)")) }
        let found = CodexReplies.files(["files": .array(many)], cwd: Self.cwd)
        #expect(found?.count == CodexReplies.maxMatches)
        #expect(found?.first?.path == "f0")
    }

    @Test func instructionPathsAreCleanAbsoluteOnes() {
        let listed: JSONValue = ["/ws/AGENTS.md", "/ws/AGENTS.md", "AGENTS.md", "/ws/../etc/x", "/ws/rtl\u{202E}", 7, .null]
        #expect(CodexReplies.paths(listed) == ["/ws/AGENTS.md"])
        #expect(CodexReplies.paths(nil).isEmpty); #expect(CodexReplies.paths("text").isEmpty)
        let many = JSONValue.array((0..<2_000).map { .string("/ws/\($0)") })
        #expect(CodexReplies.paths(many).count == CodexReplies.maxRows)
        #expect(CodexReplies.instructions(["/ws/AGENTS.md"]) == .table(title: "Instruction files", rows: [["/ws/AGENTS.md"]]))
    }

    // MARK: Addresses

    @Test func onlyAPlainHttpsAddressIsOpened() {
        for good in ["https://auth.example/authorize?client_id=a&state=b", "HTTPS://Auth.Example/x", "https://auth.example:8443/cb#frag"] {
            #expect(CodexReplies.url(good) == good)
        }
        let long = "https://auth.example/" + String(repeating: "a", count: CodexReplies.maxURLBytes)
        let bad: [String?] = [
            nil, "", "http://auth.example/x", "javascript:alert(1)", "file:///etc/passwd", "data:text/html,x", "https://", "https:///x", "https:relative", "https:",
            "https://user\u{40}auth.example/x", "https://user:pw\u{40}auth.example/x", "https://auth.example/a b", "https://auth.example/\n",
            "https://auth.example/\u{202E}gro.elpmaxe", "https://auth.example/\u{1B}[0m", "auth.example/x", "//auth.example/x", long,
            "-https://auth.example", "x-apple.systempreferences:com.apple.preference",
        ]
        for url in bad {
            #expect(CodexReplies.url(url) == nil, "\(url ?? "nil")")
        }
    }

    @Test func aForkIsAnotherThreadWithAUUID() {
        let thread = "00000000-0000-4000-8000-000000000001"
        let other = "00000000-0000-4000-8000-00000000000A"
        #expect(CodexReplies.forked(["thread": ["id": .string(other)]], from: thread) == other)
        for reply: JSONValue in [["thread": ["id": .string(thread)]], ["thread": ["id": "thr-2"]], ["thread": ["id": 7]], ["thread": "x"], [:], .null] {
            #expect(CodexReplies.forked(reply, from: thread) == nil)
        }
    }

    // MARK: Tables

    @Test func usageNamesEachWindow() {
        let at = CodexMapping.t0
        func window(_ percent: Double, _ minutes: Int?, resets: Date? = nil) -> UsageWindow? {
            UsageWindow(usedPercent: percent, resetsAt: resets, windowMinutes: minutes, observedAt: at)
        }
        let windows = [window(12.4, 300, resets: at), window(99.6, 10_080), window(0, 90), window(5, 45), window(7, nil)].compactMap { $0 }
        #expect(CodexReplies.usage(AgentLimits(windows: windows, rejected: false, observedAt: at)) == .table(title: "Usage", rows: [
            ["5-hour limit", "12% used, resets 2027-01-15T08:00:00Z"], ["7-day limit", "100% used"], ["90-minute limit", "0% used"],
            ["45-minute limit", "5% used"], ["Limit", "7% used"],
        ]))
        #expect(CodexReplies.usage(AgentLimits(windows: [], rejected: true, observedAt: at)) == .table(title: "Usage", rows: [["Status", "A limit is used up"]]))
        #expect(CodexReplies.label(minutes: 1_440) == "1-day limit"); #expect(CodexReplies.label(minutes: 60) == "1-hour limit")
    }

    @Test func theQueueIsListedByIdWithOneLineOfText() {
        let reply: JSONValue = ["data": [
            ["id": "q-1", "input": [["type": "localImage", "path": "/x"], ["type": "text", "text": "first \u{1B}[31mline\nsecond"], ["type": "text", "text": "more"]]],
            ["id": "q-2", "input": []], ["id": "q-3"], ["id": "../x", "input": []], ["id": ""], ["id": 7], ["input": []], "text",
            ["id": "q-4", "input": [["type": "text", "text": .string(String(repeating: "t", count: 100_000))]]],
        ]]
        let (title, rows) = Self.table(CodexReplies.queue(reply))
        #expect(title == "Queued messages")
        #expect(rows.prefix(3) == [["q-1", "first line"], ["q-2", ""], ["q-3", ""]])
        #expect(rows.count == 4)
        #expect(rows[3][1].count == CodexShown.summaryLength)
        #expect(CodexReplies.queue(["data": []]) == .table(title: "Queued messages", rows: []))
        for unreadable: JSONValue in [.null, [:], ["data": "text"]] {
            #expect(CodexReplies.queue(unreadable) == nil)
        }
    }

    @Test func backgroundTerminalsAreListedOnceByProcessId() {
        let reply: JSONValue = ["data": [
            ["itemId": "exec-1", "processId": "proc-1", "command": "/bin/zsh -lc 'npm run dev'"],
            ["processId": "proc-1", "command": "again"], ["processId": "proc-2", "command": "echo \u{1B}[31mred\u{202E}\nsecond line"],
            ["processId": "proc-3"], ["processId": "../x", "command": "x"], ["processId": "", "command": "x"], ["processId": 7], ["command": "x"],
            ["processId": "proc-4", "command": .string(String(repeating: "c", count: 1_000_000))], "text",
        ]]
        let tasks = CodexReplies.background(reply) ?? []
        #expect(tasks.prefix(3) == [
            BackgroundTaskInfo(id: "proc-1", kind: .shell, summary: "npm run dev"), BackgroundTaskInfo(id: "proc-2", kind: .shell, summary: "echo red"),
            BackgroundTaskInfo(id: "proc-3", kind: .shell, summary: ""),
        ])
        #expect(tasks.count == 4)
        #expect(tasks[3].summary.count == CodexShown.summaryLength)
        let many = (0..<1_000).map { JSONValue.object(["processId": .string("p\($0)")]) }
        #expect(CodexReplies.background(["data": .array(many)])?.count == BackgroundTaskInfo.maxTasks)
        #expect(CodexReplies.background(["data": []]) == [])
        for unreadable: JSONValue in [.null, [:], ["data": "text"]] {
            #expect(CodexReplies.background(unreadable) == nil)
        }
    }

    @Test func theTablesAreBounded() {
        let hooks = (0..<3_000).map { _ in JSONValue.object(["eventName": "stop", "handlerType": "prompt"]) }
        let folders = JSONValue.array((0..<4).map { _ in ["hooks": .array(hooks)] })
        let rows = Self.table(CodexReplies.hooks(["data": folders])).rows
        #expect(rows.count == CodexReplies.maxRows)
        let long: JSONValue = ["data": [["hooks": [[
            "eventName": "stop", "handlerType": "command", "matcher": .string(String(repeating: "m", count: 1_000_000)),
            "command": .string(String(repeating: "c", count: 1_000_000)),
        ]]]]]
        let wide = Self.table(CodexReplies.hooks(long)).rows
        #expect(wide.first?[1].count == CodexShown.summaryLength)
        #expect((wide.first?[2].count ?? 0) <= CodexShown.summaryLength + "command: ".count)
        #expect(CodexReplies.hooks(["data": []]) == .table(title: "Hooks", rows: []))
        for unreadable: JSONValue in [.null, [:], ["data": "text"]] {
            #expect(CodexReplies.hooks(unreadable) == nil)
        }
        #expect(CodexReplies.table("T", (0..<1_000).map { ["\($0)"] }) == .table(title: "T", rows: (0..<CodexReplies.maxRows).map { ["\($0)"] }))
    }

    @Test func aGoalIsShownCleanAndCut() {
        let big = String(repeating: "g", count: 100_000)
        let shown = Self.text(CodexReplies.goal(["goal": ["objective": .string(big), "status": "paused"]]))
        #expect(shown.utf8.count <= CodexReplies.maxGoalBytes + 16)
        #expect(shown.hasSuffix("\n(paused)"))
        for none: JSONValue in [["goal": .null], ["goal": ["objective": " \n"]], ["goal": ["objective": "\u{202E}"]]] {
            #expect(CodexReplies.goal(none) == .text("No goal is set."))
        }
        // Without a goal member, or with one that is not a goal, the answer says nothing.
        for unreadable: JSONValue in [.null, [:], ["goal": ["objective": 7]], ["goal": "text"], ["goal": [:]]] {
            #expect(CodexReplies.goal(unreadable) == nil)
        }
    }

    @Test func thePlanIsAPlainWordOrNothing() {
        #expect(CodexReplies.plan(["account": ["planType": "prolite"]]) == "prolite")
        for reply: JSONValue in [["account": ["planType": "pro lite"]], ["account": ["planType": ""]], ["account": ["planType": 7]], ["account": .null], .null] {
            #expect(CodexReplies.plan(reply) == nil)
        }
    }
}
