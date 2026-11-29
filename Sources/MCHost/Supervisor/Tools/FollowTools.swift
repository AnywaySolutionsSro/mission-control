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

/// The engine's facts for `attention`: its clock, and the span of each working session.
public struct SupervisorAttentionFacts: Sendable, Equatable {
    public let now: Date
    public let working: [String: SupervisorWorkingSpan]

    public init(now: Date, working: [String: SupervisorWorkingSpan]) {
        self.now = now
        self.working = working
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
        let durationMs: Int?
        /// A file-changing tool call came after it started.
        let changedSince: Bool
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
                  let headline = checkHeadline(call.summary, runners: runners) else { return nil }
            return CheckRun(
                at: item.at, headline: SessionReadTools.touchesSecrets(call.summary) ? nil : headline, status: call.status,
                durationMs: call.durationMs, changedSince: edits.contains { $0 > item.at })
        }
    }

    /// When files were last changed by a tool call that did not fail; nil when none was seen.
    static func lastChange(_ calls: [TimelineItem]) -> Date? {
        calls.compactMap { item -> Date? in
            guard case .toolCall(let call) = item.kind, editTools.contains(call.name), call.status != .failed else { return nil }
            return item.at
        }.max()
    }

    /// The part of `command` from a runner on: the first of its commands (split at `&&`,
    /// `||`, `;` and `|`) whose words, after any leading `NAME=value` settings, begin with a
    /// runner's (a leading `./` aside). Nil when none does.
    static func checkHeadline(_ command: String, runners: [[String]]) -> String? {
        var parts = [command]
        for separator in ["&&", "||", ";", "|"] {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        for part in parts {
            let words = part.split(whereSeparator: \.isWhitespace).map(String.init).drop(while: isSetting)
            let first = words.first.map { $0.hasPrefix("./") ? String($0.dropFirst(2)) : $0 }
            let normal = first.map { [$0] + words.dropFirst() } ?? []
            if runners.contains(where: { !$0.isEmpty && normal.starts(with: $0) }) { return normal.joined(separator: " ") }
        }
        return nil
    }

    /// `NAME=value`: a variable set for the command, not the command.
    private static func isSetting(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        return word[..<equals].allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
    }

    /// The runners a project's notes name: a span in backquotes, in a note that says "check"
    /// or "test", of at most `maxRunnerBytes` letters, digits, spaces and `./_-:=`, and at most
    /// four words. At most `maxNoteRunners`.
    static func noteRunners(_ notes: [SupervisorNote]) -> [[String]] {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ./_-:=".unicodeScalars)
        var runners: [[String]] = []
        for note in notes where ["check", "test"].contains(where: note.text.lowercased().contains) {
            let spans = note.text.components(separatedBy: "`").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
            for span in spans where (1...maxRunnerBytes).contains(span.utf8.count) && span.unicodeScalars.allSatisfy(allowed.contains) {
                let words = span.split(separator: " ").map(String.init)
                let normal = words.first.map { [$0.hasPrefix("./") ? String($0.dropFirst(2)) : $0] + words.dropFirst() } ?? []
                if (1...4).contains(normal.count), !runners.contains(normal) { runners.append(normal) }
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
                + [run.headline.map { SessionReadTools.quoted($0) } ?? SessionReadTools.withheld, duration(run.durationMs), words(run.status)]
                .joined(separator: " · ") + (run.changedSince ? " · files changed since" : "")
        }
        return SupervisorText.bounded(lines.joined(separator: "\n"), maxBytes: maxChecksBytes)
    }

    // MARK: - Words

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
