import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C4: the CLI's answers to Octopod's control requests are untrusted. Each reader is tolerant
/// and bounded, and what it cannot read is left out.
struct ClaudeRepliesTests {
    private typealias R = ClaudeReplies
    static let hostile = #"\u001b[31mred‮txt"#

    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private func rows(_ output: CommandOutput?) -> [[String]] {
        if case .table(_, let rows)? = output { rows } else { [["not a table"]] }
    }

    // MARK: File search

    @Test func matchesAreRelativePathsAndDirectoriesLoseTheirSeparator() throws {
        let reply = try json(#"{"suggestions":[{"path":"Sources/MCHost/"},{"path":"Sources/MCHost/Engine/HostEngine.swift","score":0.9},{"path":"-rf"},{"path":"emoji 🙂 é.txt"}]}"#)
        #expect(R.fileMatches(reply, folders: []) == [
            FileMatch(path: "Sources/MCHost", isDirectory: true),
            FileMatch(path: "Sources/MCHost/Engine/HostEngine.swift", isDirectory: false),
            FileMatch(path: "-rf", isDirectory: false), FileMatch(path: "emoji 🙂 é.txt", isDirectory: false),
        ])
    }

    @Test func aMatchThatCouldLeaveTheFolderIsLeftOut() throws {
        let long = String(repeating: "p", count: R.maxPathLength + 1)
        let reply = try json(
            #"{"suggestions":[{"path":"/etc/passwd"},{"path":"../up"},{"path":"a/../../b"},{"path":"a/./b"},{"path":"a//b"},"#
                + #"{"path":"~/x"},{"path":""},{"path":"/"},{"path":"\#(Self.hostile)"},{"path":"line\nbreak"},{"path":"\#(long)"},"#
                + #"{"path":7},{"nope":"x"},"x",{"path":"kept"},{"path":"kept"},{"path":"kept/"}]}"#)
        #expect(R.fileMatches(reply, folders: []) == [FileMatch(path: "kept", isDirectory: false)])
    }

    @Test func matchesRelativeToAnotherFolderAreNotThisSessions() throws {
        let reply = try json(#"{"suggestions":[{"path":"a.txt"}],"cwd":"/ws"}"#)
        #expect(R.fileMatches(reply, folders: ["/ws", "/private/ws"]) == [FileMatch(path: "a.txt", isDirectory: false)])
        #expect(R.fileMatches(reply, folders: ["/elsewhere"]) == [])
        #expect(R.fileMatches(try json(#"{"suggestions":[{"path":"a.txt"}],"cwd":7}"#), folders: ["/ws"]) == [])
        // An older CLI names no folder: the paths are relative to the session's.
        #expect(R.fileMatches(try json(#"{"suggestions":[{"path":"a.txt"}],"cwd":null}"#), folders: ["/ws"])?.count == 1)
    }

    @Test func matchesAreCapped() throws {
        let many = (0..<600).map { #"{"path":"f\#($0)"}"# }.joined(separator: ",")
        #expect(R.fileMatches(try json(#"{"suggestions":[\#(many)]}"#), folders: [])?.count == R.maxMatches)
        // No matches is an empty list; an answer without a list is not an answer.
        #expect(R.fileMatches(try json(#"{"suggestions":[]}"#), folders: []) == [])
        #expect(R.fileMatches(try json(#"{"suggestions":"x"}"#), folders: []) == nil)
        #expect(R.fileMatches(try json("{}"), folders: []) == nil)
        #expect(R.fileMatches(.null, folders: []) == nil)
    }

    // MARK: MCP

    @Test func serversMapStatesAndCountTools() throws {
        let reply = try json(
            #"{"mcpServers":[{"name":"a","status":"needs-auth"},{"name":"b","status":"connected","tools":[{"name":"x"},{"name":"y"}]},"#
                + #"{"name":"c","status":"pending","toolCount":4},{"name":"d","status":"failed","toolCount":-1},"#
                + #"{"name":"e","status":"disabled","toolCount":1e15},{"name":"f","status":"brand-new"},{"name":"g"},"#
                + #"{"name":"a","status":"connected"},{"name":"\#(Self.hostile)","status":"connected"},{"name":""},{"status":"connected"},7]}"#)
        // A name that would have to be cleaned is left out: it is what a reconnect sends.
        #expect(R.servers(reply) == [
            McpServerInfo(name: "a", state: .needsAuth, toolCount: nil), McpServerInfo(name: "b", state: .connected, toolCount: 2),
            McpServerInfo(name: "c", state: .pending, toolCount: 4), McpServerInfo(name: "d", state: .failed, toolCount: nil),
            McpServerInfo(name: "e", state: .disabled, toolCount: R.maxToolCount), McpServerInfo(name: "f", state: .unknown, toolCount: nil),
            McpServerInfo(name: "g", state: .unknown, toolCount: nil),
        ])
        let many = (0..<300).map { #"{"name":"s\#($0)","status":"connected"}"# }.joined(separator: ",")
        #expect(R.servers(try json(#"{"mcpServers":[\#(many)]}"#))?.count == ClaudeEventMapper.maxServers)
        #expect(R.servers(try json(#"{"mcpServers":[]}"#)) == [])
        for unreadable in [#"{"mcpServers":"none"}"#, #"{"mcpServers":null}"#, "{}", "null", "[]"] {
            #expect(R.servers(try json(unreadable)) == nil)
        }
    }

    // MARK: Rewind

    @Test func aRewindNeedsTheClisWord() throws {
        #expect(R.rewind(try json(#"{"canRewind":true,"filesChanged":["a.txt","\#(Self.hostile)","",7],"insertions":2,"deletions":3}"#))
            == .possible(files: ["a.txt", "redtxt"], added: 2, removed: 3))
        #expect(R.rewind(try json(#"{"canRewind":true,"filesChanged":[]}"#)) == .possible(files: [], added: 0, removed: 0))
        // Possible, but the answer does not say what would change.
        #expect(R.rewind(try json(#"{"canRewind":true}"#)) == .possible(files: nil, added: 0, removed: 0))
        #expect(R.rewind(try json(#"{"canRewind":true,"filesChanged":"a.txt","insertions":-4,"deletions":1.5}"#)) == .possible(files: nil, added: 0, removed: 0))
        #expect(R.rewind(try json(#"{"canRewind":false,"error":"no checkpoint"}"#)) == .refused)
        // Anything but a yes or a no says nothing.
        for unsaid in [#"{"canRewind":"true"}"#, #"{"canRewind":1}"#, "{}", "null", "[]"] {
            #expect(R.rewind(try json(unsaid)) == .unsaid)
        }
        let many = (0..<600).map { #""f\#($0)""# }.joined(separator: ",")
        guard case .possible(let files?, _, _) = R.rewind(try json(#"{"canRewind":true,"filesChanged":[\#(many)]}"#)) else { Issue.record("possible"); return }
        #expect(files.count == R.maxRows)
    }

    // MARK: Context

    @Test func theContextShareIsTheClisOrComputed() throws {
        #expect(R.contextPercent(try json(#"{"percentage":4.9,"totalTokens":1,"maxTokens":2}"#)) == 4.9)
        #expect(R.contextPercent(try json(#"{"totalTokens":50,"maxTokens":200}"#)) == 25)
        // A share outside 0...100 is not the CLI's to give: the counts decide, capped.
        #expect(R.contextPercent(try json(#"{"percentage":250,"totalTokens":50,"maxTokens":200}"#)) == 25)
        #expect(R.contextPercent(try json(#"{"percentage":-1,"totalTokens":900,"maxTokens":200}"#)) == 100)
        for unknown in [#"{"percentage":"5"}"#, #"{"totalTokens":5}"#, #"{"totalTokens":5,"maxTokens":0}"#, #"{"totalTokens":-5,"maxTokens":10}"#, "{}", "null"] {
            #expect(R.contextPercent(try json(unknown)) == nil)
        }
    }

    @Test func theContextTableListsTheTotalAndEachCategory() throws {
        let reply = try json(
            #"{"totalTokens":49099,"maxTokens":1000000,"categories":[{"name":"System prompt","tokens":3100},{"name":"\#(Self.hostile)","tokens":7},"#
                + #"{"name":"no count"},{"name":"","tokens":1},{"name":"negative","tokens":-1},7]}"#)
        #expect(R.context(reply) == .table(title: "Context", rows: [["Total", "49099 of 1000000 tokens"], ["System prompt", "3100"], ["redtxt", "7"]]))
        #expect(R.context(try json(#"{"categories":[]}"#)) == .table(title: "Context", rows: []))
        #expect(R.context(try json(#"{"totalTokens":5,"maxTokens":10}"#)) == nil)
        #expect(R.context(.null) == nil)
    }

    @Test func memoryFilesArePathKindAndTokens() throws {
        let reply = try json(#"{"memoryFiles":[{"path":"/ws/CLAUDE.md","type":"Project","tokens":812},{"path":"/ws/\#(Self.hostile)"},{"type":"User"},{"path":""}]}"#)
        #expect(R.memoryFiles(reply) == .table(title: "Memory files", rows: [["/ws/CLAUDE.md", "Project", "812"], ["/ws/redtxt", "", ""]]))
        #expect(R.memoryFiles(try json(#"{"memoryFiles":[]}"#)) == .table(title: "Memory files", rows: []))
        #expect(R.memoryFiles(try json(#"{"memoryFiles":{}}"#)) == nil)
        #expect(R.memoryFiles(.null) == nil)
    }

    // MARK: Usage and status

    @Test func usageShowsTheSessionAndTheWindows() throws {
        let reply = try json(
            #"{"session":{"total_cost_usd":0.425,"total_lines_added":12,"total_lines_removed":3},"subscription_type":"max","#
                + #""rate_limits":{"five_hour":{"utilization":36.6,"resets_at":"2027-01-01T05:00:00Z"},"seven_day":{"utilization":12,"resets_at":null},"#
                + #""seven_day_opus":{"utilization":99}}}"#)
        #expect(R.usage(reply) == .table(title: "Usage", rows: [
            ["Cost (list price)", "$0.42"], ["Lines", "+12 −3"], ["Plan", "max"],
            ["5-hour limit", "37% used, resets 2027-01-01T05:00:00Z"], ["7-day limit", "12% used"],
        ]))
    }

    @Test func usageLeavesOutWhatItCannotRead() throws {
        let reply = try json(
            #"{"session":{"total_cost_usd":-1,"total_lines_added":12},"subscription_type":null,"#
                + #""rate_limits":{"five_hour":{"utilization":250},"seven_day":{"utilization":"12"}}}"#)
        #expect(R.usage(reply) == .table(title: "Usage", rows: []))
        #expect(R.usage(try json(#"{"session":{"total_cost_usd":1e300},"rate_limits":null}"#)) == .table(title: "Usage", rows: []))
        #expect(R.usage(try json(#"{"session":{},"subscription_type":"\#(Self.hostile)"}"#)) == .table(title: "Usage", rows: [["Plan", "redtxt"]]))
        for unreadable in [#"{"subscription_type":"max"}"#, #"{"session":[]}"#, "null"] {
            #expect(R.usage(try json(unreadable)) == nil)
        }
    }

    @Test func statusNeverShowsTheSettingsThemselves() throws {
        let reply = try json(
            #"{"effective":{"env":{"EXAMPLE_TOKEN":"hunter2"}},"sources":[{"source":"userSettings","settings":{"apiKeyHelper":"hunter2"}}],"#
                + #""applied":{"model":"claude-opus-5-5","effort":"high","advisor":"hunter2"}}"#)
        let status = R.status(reply)
        #expect(status == .table(title: "Status", rows: [["Model", "claude-opus-5-5"], ["Effort", "high"]]))
        #expect(!String(describing: status).contains("hunter2"))
        #expect(R.status(try json(#"{"applied":{"model":"m","effort":null}}"#)) == .table(title: "Status", rows: [["Model", "m"]]))
        #expect(R.status(try json(#"{"applied":{}}"#)) == .table(title: "Status", rows: []))
        #expect(R.status(try json(#"{"applied":"opus","effective":{"model":"opus"}}"#)) == nil)
        #expect(R.status(.null) == nil)
    }

    // MARK: Rules, hooks and task output

    @Test func rulesShowWhatIsStoredWithNothingHidden() throws {
        let reply = try json(
            #"{"rules":[{"behavior":"allow","rule":"Bash(npm run:*)","source":"userSettings"},"#
                + #"{"behavior":"deny","rule":"Bash(rm‮ -rf)","source":"session","notInEffect":true},{"behavior":"ask","rule":""},{"behavior":"ask"},7]}"#)
        #expect(R.rules(reply) == .table(title: "Permission rules", rows: [
            ["allow", "Bash(npm run:*)", "userSettings", ""], ["deny", #"Bash(rm\u{202E} -rf)"#, "session", "not in effect"],
        ]))
        let many = (0..<600).map { #"{"behavior":"allow","rule":"r\#($0)"}"# }.joined(separator: ",")
        #expect(rows(R.rules(try json(#"{"rules":[\#(many)]}"#))).count == R.maxRows)
        // A rule that does not fit its cell is cut where the reader can see it.
        let long = rows(R.rules(.object(["rules": .array([.object(["rule": .string(String(repeating: "r", count: 5_000))])])])))
        #expect(long.first?[1].count == R.maxCellLength)
        #expect(long.first?[1].hasSuffix("…") == true)
        #expect(R.rules(try json(#"{"rules":[]}"#)) == .table(title: "Permission rules", rows: []))
        #expect(R.rules(try json(#"{"rules":"all"}"#)) == nil)
        #expect(R.rules(.null) == nil)
    }

    @Test func hooksShowTheMenusLabelWithNothingHidden() throws {
        let reply = try json(
            #"{"hooks":[{"event":"PreToolUse","matcher":"Bash","type":"command","displayText":"./check.sh\u001b[2K","sourceLabel":"User settings","#
                + #""commandText":"./check.sh --token hunter2","editable":{"matcher":"Bash","config":{"command":"hunter2"}}},"#
                + #"{"event":"Stop"},{"matcher":"x"},7]}"#)
        let hooks = R.hooks(reply)
        #expect(hooks == .table(title: "Hooks", rows: [
            ["PreToolUse", "Bash", "command", "./check.sh␛[2K", "User settings"], ["Stop", "", "", "", ""],
        ]))
        // The stored command and the raw entry are not read.
        #expect(!String(describing: hooks).contains("hunter2"))
        let long = rows(R.hooks(.object(["hooks": .array([.object(["event": "Stop", "displayText": .string(String(repeating: "d", count: 5_000))])])])))
        #expect(long.first?[3].count == R.maxCellLength)
        #expect(long.first?[3].hasSuffix("…") == true)
        #expect(R.hooks(try json(#"{"hooks":[]}"#)) == .table(title: "Hooks", rows: []))
        #expect(R.hooks(try json(#"{"hooks":{}}"#)) == nil)
        #expect(R.hooks(.null) == nil)
    }

    @Test func taskOutputIsPlainBoundedText() throws {
        #expect(R.taskOutput(try json(#"{"output":"line one\nline \u001b[31mtwo","total_bytes":18,"truncated":false}"#)) == .text("line one\nline two"))
        #expect(R.taskOutput(try json(#"{"output":""}"#)) == .text(""))
        #expect(R.taskOutput(try json(#"{"output":7}"#)) == nil)
        #expect(R.taskOutput(.null) == nil)
        let long = String(repeating: "x", count: 100_000) + "END"
        guard case .text(let text)? = R.taskOutput(.object(["output": .string(long)])) else { Issue.record("not text"); return }
        #expect(text.utf8.count <= R.maxOutputBytes)
    }

    @Test func countsAreWholeAndNotNegative() {
        #expect(R.count(.number(7)) == 7)
        #expect(R.count(.number(0)) == 0)
        for bad in [JSONValue.number(-1), .number(1.5), .number(.nan), .number(.infinity), .number(1e30), .string("7"), .null] {
            #expect(R.count(bad) == nil)
        }
        #expect(R.count(nil) == nil)
        #expect(R.cell(.string(String(repeating: "c", count: 5_000))).count == R.maxCellLength)
        #expect(R.cell(.number(1)) == "")
    }
}
