import Foundation
import MCProtocol

/// What the engine holds of one session's work for the follow tools
/// (`SupervisorAppAccess.sessionWork`): the tool calls of the timeline it already holds, and
/// when a client last opened the session's review.
public struct SupervisorSessionWork: Sendable, Equatable {
    /// The held timeline's tool calls, oldest first, at most `FollowTools.maxScanned`.
    public let calls: [TimelineItem]
    /// When a client last asked for one of the session's file diffs (the review shows the
    /// first file when it opens); nil when the host has no record of it.
    public let reviewOpenedAt: Date?

    public init(calls: [TimelineItem], reviewOpenedAt: Date?) {
        self.calls = calls
        self.reviewOpenedAt = reviewOpenedAt
    }
}

/// When a working session's turn began and when it last showed something new.
public struct SupervisorWorkingSpan: Sendable, Equatable {
    public let since: Date
    public let lastItem: Date

    public init(since: Date, lastItem: Date) {
        self.since = since
        self.lastItem = lastItem
    }
}

/// The engine's facts for `attention`: its clock, the span of each working session, and the
/// ids of the decisions pending now.
public struct SupervisorAttentionFacts: Sendable, Equatable {
    public let now: Date
    public let working: [String: SupervisorWorkingSpan]
    /// The decisions the store holds as pending now; nil when it was not read (no engine, or
    /// the store failed), and then the run's own list is used as it is.
    public let pendingDecisions: Set<UUID>?

    public init(now: Date, working: [String: SupervisorWorkingSpan], pendingDecisions: Set<UUID>? = nil) {
        self.now = now
        self.working = working
        self.pendingDecisions = pendingDecisions
    }
}

/// The follow group: host facts for reviewing and shipping work and for what needs the user.
/// `session_checks` lists the checks a session ran, `ship_readiness` says what stands between
/// a checkout and shipping, `attention` ranks what waits on the user across projects. Chat
/// runs only (the Thread and the supervisor panel). Reads only: no tool runs a check, asks
/// GitHub, pushes, merges or publishes anything.
///
/// Every line is made by the host. Commands, names and titles were written by agents: each
/// is quoted (`SessionReadTools.quoted`), bounded, withheld when it looks like it holds a
/// credential (`SessionReadTools.touchesSecrets`), and the agent fences the whole answer.
/// A check's output is never read.
enum FollowTools {
    static let sessionChecks = "session_checks"
    static let shipReadiness = "ship_readiness"
    static let attention = "attention"

    /// Checks `session_checks` lists at most, and the bytes of its answer.
    static let maxChecks = 20, maxChecksBytes = 4 << 10
    /// Tool calls of a held timeline the engine hands over at most, newest kept.
    static let maxScanned = 2_000
    /// Runners a project's notes may add.
    static let maxNoteRunners = 8, maxRunnerBytes = 60
    static let noChecks = "(no checks seen)"

    /// The checks every project knows: the first words of a command that runs one.
    static let knownRunners: [[String]] = [
        ["scripts/check.sh"], ["swift", "test"], ["npm", "test"], ["pytest"], ["cargo", "test"], ["go", "test"], ["make", "test"],
    ]
    /// Tools that run a command (Claude's and Codex's).
    static let commandTools: Set<String> = ["Bash", "Shell"]
    /// Tools that change files (Claude's and Codex's).
    static let editTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit", "Patch"]

    static let group = SupervisorToolGroup(
        name: "follow", tools: all,
        guidance: "Before you call work reviewed or ready, read `\(sessionChecks)` and `\(shipReadiness)`. "
            + "They are the host's facts; a session's own claim is not.")

    private static let sessionId = SupervisorTool.string("A session id from list_sessions")

    static let all: [SupervisorTool] = [
        tool(
            sessionChecks,
            "The last checks a session ran (scripts/check.sh, swift test, npm test, pytest, cargo test, go test, make test, "
                + "or a project's own from its notes): time, command, duration, passed or failed, and whether files "
                + "changed since. No output.",
            ["sessionId": sessionId], required: ["sessionId"]
        ) { input, context in
            guard let session = AppReadTools.session(input, context) else { return .failure(AppReadTools.unknownSession) }
            let work = await context.app.sessionWork(session.id)
            let runners = knownRunners + noteRunners(await context.reads.notes(session.projectPath))
            return .success(describe(checks: work?.calls ?? [], runners: runners))
        },
        tool(
            shipReadiness,
            "Host facts on whether a session's checkout (or, without sessionId, the project's own) is ready to ship: "
                + "clean tree, commits ahead and behind, a check passed after the last change, whether the user opened "
                + "Review since. Never asks GitHub; pull_request does.",
            ["sessionId": SupervisorTool.string("A session id from list_sessions; leave out for the project's checkout")],
            cost: .subprocess, readiness),
        tool(
            attention,
            "What needs the user now, ranked: pending decisions (oldest first), sessions waiting on the user, errored or "
                + "interrupted sessions, steps ready for review, and sessions that may be stuck.",
            [:], attentionList),
    ]

    private static func tool(
        _ name: String, _ description: String, _ properties: [String: JSONValue] = [:], required: [String] = [],
        cost: SupervisorTool.Cost = .none, _ run: @escaping @Sendable (JSONValue, ToolContext) async -> Result<String, ToolRefusal>
    ) -> SupervisorTool {
        SupervisorTool(
            name: name, description: description, inputSchema: SupervisorTool.schema(properties, required: required),
            kinds: [.chat], needsProject: false, cost: cost, handler: .read(run))
    }

    // MARK: - Checks

    /// One check a session ran, as the host reads it from the tool call.
    struct CheckRun: Equatable {
        let at: Date
        /// The command from the runner on; nil when it is withheld.
        let headline: String?
        let status: ToolCall.Status
        /// Whether the tool call's status is the check's own: the runner's command is the last
        /// of the line and joined to what comes before only by `&&`. A check piped into another
        /// command, or followed by one, has a status that may be that command's.
        let ownStatus: Bool
        /// Whether the host saw the whole command (`ToolCall.summaryIsWhole`): a summary that
        /// is only part of it (a newline, a cut, `$'…'`) cannot say what followed the check.
        let wholeCommand: Bool
        let durationMs: Int?
        /// A file-changing tool call came after it started.
        let changedSince: Bool

        /// Passed for sure: it succeeded, the host saw the whole command, and the status is its own.
        var passed: Bool { wholeCommand && ownStatus && status == .succeeded }
    }

    /// One command of a command line, and the operator that joins it to the one before (nil
    /// for the first).
    struct Segment: Equatable {
        let text: String
        let joinedBy: String?
    }

    /// The checks among `calls` (oldest first): command tool calls one of whose commands
    /// begins with a runner's words. A command that looks like it holds a credential is
    /// withheld; its output (`detail`) is never looked at.
    static func checkRuns(_ calls: [TimelineItem], runners: [[String]]) -> [CheckRun] {
        let edits = calls.compactMap { item -> Date? in
            guard case .toolCall(let call) = item.kind, editTools.contains(call.name), call.status != .failed else { return nil }
            return item.at
        }
        return calls.compactMap { item in
            guard case .toolCall(let call) = item.kind, commandTools.contains(call.name),
                  let found = check(call.summary, runners: runners) else { return nil }
            return CheckRun(
                at: item.at, headline: SessionReadTools.touchesSecrets(call.summary) ? nil : found.headline, status: call.status,
                ownStatus: found.ownStatus, wholeCommand: call.summaryIsWhole == true, durationMs: call.durationMs, changedSince: edits.contains { $0 > item.at })
        }
    }

    /// When files were last changed by a tool call that did not fail; nil when none was seen.
    static func lastChange(_ calls: [TimelineItem]) -> Date? {
        calls.compactMap { item -> Date? in
            guard case .toolCall(let call) = item.kind, editTools.contains(call.name), call.status != .failed else { return nil }
            return item.at
        }.max()
    }

    /// The part of `command` from a runner on.
    static func checkHeadline(_ command: String, runners: [[String]]) -> String? {
        check(command, runners: runners)?.headline
    }

    /// The first of `command`'s commands (`segments`) whose words, after any leading
    /// `NAME=value` settings, begin with a runner's (a leading `./` aside): its words from the
    /// runner on, and whether the line's status is its own (it is the last command, and every
    /// operator before it is `&&`, and the line holds no `$(`, backtick, `<(` or `>(` and does not
    /// end inside a quote or after a backslash). Nil when none does.
    static func check(_ command: String, runners: [[String]]) -> (headline: String, ownStatus: Bool)? {
        let (segments, open) = scan(command)
        // A substitution or a line that ends open can hide another command: no status of its own.
        let hidden = open || ["$(", "`", "<(", ">("].contains(where: command.contains)
        for (index, segment) in segments.enumerated() {
            let words = segment.text.split(whereSeparator: \.isWhitespace).map(String.init).drop(while: isSetting)
            let normal = words.first.map { [$0.hasPrefix("./") ? String($0.dropFirst(2)) : $0] + words.dropFirst() } ?? []
            guard runners.contains(where: { !$0.isEmpty && normal.starts(with: $0) }) else { continue }
            let own = !hidden && index == segments.count - 1 && segments.allSatisfy { $0.joinedBy == nil || $0.joinedBy == "&&" }
            return (normal.joined(separator: " "), own)
        }
        return nil
    }

    /// `command` cut at `&&`, `||`, `;`, `|`, `&` and newlines outside quotes. Inside single
    /// quotes nothing is special; inside double quotes and outside quotes a backslash keeps
    /// the next character. `>&` and `<&` (redirections such as `2>&1`) are not operators.
    static func segments(_ command: String) -> [Segment] {
        scan(command).segments
    }

    /// `segments`, and whether the line ends inside a quote or after a backslash.
    static func scan(_ command: String) -> (segments: [Segment], open: Bool) {
        var segments: [Segment] = []
        var current = ""
        var joined: String?
        var quote: Character?
        var escaped = false
        let chars = Array(command)
        var index = 0
        while index < chars.count {
            let char = chars[index]
            let next = index + 1 < chars.count ? chars[index + 1] : nil
            index += 1
            if escaped || quote != nil || char == "\\" || char == "'" || char == "\"" {
                // Inside a quote, after a backslash, or opening either: part of the command.
                if escaped {
                    escaped = false
                } else if char == "\\", quote != "'" {
                    escaped = true
                } else if let open = quote {
                    if char == open { quote = nil }
                } else if char != "\\" {
                    quote = char
                }
                current.append(char)
                continue
            }
            let op: String?
            switch char {
            case "&" where next == "&", "|" where next == "|": op = String([char, char])
            case "&" where current.last == ">" || current.last == "<": op = nil
            case "|", "&", ";": op = String(char)
            case "\n": op = ";"
            default: op = nil
            }
            guard let op else {
                current.append(char)
                continue
            }
            if op.count == 2 { index += 1 }
            segments.append(Segment(text: current, joinedBy: joined))
            (current, joined) = ("", op)
        }
        segments.append(Segment(text: current, joinedBy: joined))
        return (segments, quote != nil || escaped)
    }

    /// `NAME=value`: a variable set for the command, not the command.
    private static func isSetting(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        return word[..<equals].allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
    }

    /// Commands a note can never name as a check: they change things or only print.
    static let notChecks: Set<String> = [
        "rm", "mv", "cp", "git", "gh", "cd", "ls", "cat", "echo", "printf", "sudo", "su", "curl", "wget", "ssh", "scp", "rsync",
        "open", "kill", "pkill", "chmod", "chown", "sh", "bash", "zsh", "env", "eval", "exec", "xargs", "find", "sed", "awk",
        "tee", "dd", "brew", "pip", "pip3", "docker", "launchctl", "defaults", "security", "osascript", "npx",
    ]

    /// The runners a project's notes name: a span in backquotes, in a note that says "check"
    /// or "test", of at most `maxRunnerBytes` letters, digits, spaces and `./_-:=`, of two to
    /// four words, whose first word is not one of `notChecks`. At most `maxNoteRunners`.
    static func noteRunners(_ notes: [SupervisorNote]) -> [[String]] {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ./_-:=".unicodeScalars)
        var runners: [[String]] = []
        for note in notes where ["check", "test"].contains(where: note.text.lowercased().contains) {
            let spans = note.text.components(separatedBy: "`").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
            for span in spans where (1...maxRunnerBytes).contains(span.utf8.count) && span.unicodeScalars.allSatisfy(allowed.contains) {
                let words = span.split(separator: " ").map(String.init)
                let normal = words.first.map { [$0.hasPrefix("./") ? String($0.dropFirst(2)) : $0] + words.dropFirst() } ?? []
                guard (2...4).contains(normal.count), !notChecks.contains(normal[0].lowercased()), !runners.contains(normal) else { continue }
                runners.append(normal)
            }
        }
        return Array(runners.prefix(maxNoteRunners))
    }

    /// One line per check, oldest first, the last `maxChecks`:
    /// `12:01 "swift test" · 2m 14s · passed · files changed since`. Times are `timeZone`'s.
    static func describe(checks calls: [TimelineItem], runners: [[String]] = knownRunners, timeZone: TimeZone = .current) -> String {
        let runs = checkRuns(calls, runners: runners).suffix(maxChecks)
        guard !runs.isEmpty else { return noChecks }
        let lines = runs.map { run in
            time(run.at, timeZone) + " "
                + [run.headline.map { SessionReadTools.quoted($0) } ?? SessionReadTools.withheld, duration(run.durationMs), words(run)]
                .joined(separator: " · ") + (run.changedSince ? " · files changed since" : "")
        }
        return SupervisorText.bounded(lines.joined(separator: "\n"), maxBytes: maxChecksBytes)
    }

    // MARK: - Words

    static let unknownStatus = "status unknown (piped)"
    static let partStatus = "status unknown (command not seen whole)"

    /// The status of `run`, or why it is unknown: the host did not see the whole command
    /// (`partStatus`), or the status may be another command's (`unknownStatus`).
    static func words(_ run: CheckRun) -> String {
        guard run.wholeCommand else { return partStatus }
        return run.ownStatus ? words(run.status) : unknownStatus
    }

    static func words(_ status: ToolCall.Status) -> String {
        switch status {
        case .succeeded: "passed"
        case .failed: "failed"
        case .running: "running"
        }
    }

    /// `41s`, `2m 14s`, `under 1s`, or `duration unknown`.
    static func duration(_ ms: Int?) -> String {
        guard let ms, ms >= 0 else { return "duration unknown" }
        let seconds = ms / 1000
        if seconds == 0 { return "under 1s" }
        return seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
    }

    /// `12m`, `3h 5m`, `4d`: how long ago `date` was at `now` (never negative).
    static func age(_ date: Date, now: Date) -> String {
        let minutes = Int(min(max(now.timeIntervalSince(date), 0), 1e9) / 60)
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        return hours < 48 ? "\(hours)h \(minutes % 60)m" : "\(hours / 24)d"
    }

    /// `HH:mm` in `timeZone`.
    static func time(_ date: Date, _ timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return String(format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
    }
}
