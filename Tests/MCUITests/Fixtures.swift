import Foundation
import MCProtocol

/// Deterministic data for model and snapshot tests.
enum Fixtures {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func ago(_ seconds: TimeInterval) -> Date {
        now.addingTimeInterval(-seconds)
    }

    static func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!
    }

    static func session(
        _ id: String,
        project: String,
        status: SessionStatus,
        age: TimeInterval,
        task: String?,
        agent: AgentKind = .claude
    ) -> SessionInfo {
        SessionInfo(
            id: id,
            name: "\(project)-\(id.dropFirst(2))",
            projectPath: "/Users/me/code/\(project)",
            status: status,
            lastActivity: ago(age),
            task: task,
            agent: agent
        )
    }

    static func decision(
        _ n: Int,
        session: String,
        tool: String = "Bash",
        headline: String,
        detail: String,
        reason: String? = nil,
        age: TimeInterval,
        status: DecisionStatus = .pending,
        decidedBy: DecidedBy? = nil
    ) -> DecisionRecord {
        DecisionRecord(
            id: id(n),
            sessionId: session,
            requestId: "r-\(n)",
            toolName: tool,
            headline: headline,
            detail: detail,
            status: status,
            decidedBy: decidedBy,
            reason: reason,
            createdAt: ago(age),
            decidedAt: status == .pending ? nil : now
        )
    }

    static func resolved(_ record: DecisionRecord, _ status: DecisionStatus, by: DecidedBy = .user) -> DecisionRecord {
        DecisionRecord(
            id: record.id,
            sessionId: record.sessionId,
            requestId: record.requestId,
            toolName: record.toolName,
            headline: record.headline,
            detail: record.detail,
            status: status,
            decidedBy: by,
            reason: record.reason,
            createdAt: record.createdAt,
            decidedAt: now
        )
    }

    static let sessions: [SessionInfo] = [
        session("s-7f3a", project: "atelier", status: .waitingOnMe, age: 720, task: "Ship the gallery grid"),
        session("s-21c9", project: "billing-api", status: .waitingOnMe, age: 360, task: "Upgrade to Rust 1.92", agent: .codex),
        session("s-c04e", project: "mission-control", status: .waitingOnMe, age: 48, task: "Trim the sessions table"),
        session("s-9b10", project: "docs-site", status: .working, age: 2, task: "Rewrite the pairing guide", agent: .codex),
        session("s-e5d2", project: "search-svc", status: .errored, age: 180, task: "Fix flaky ranking test"),
    ]

    static let decisions: [DecisionRecord] = [
        decision(
            1, session: "s-7f3a", headline: "Push to main",
            detail: "git push origin main",
            reason: "pushes 3 commits straight to the default branch", age: 720
        ),
        decision(
            2, session: "s-21c9", tool: "Edit", headline: "Edit outside project: ~/.zshrc",
            detail: "~/.zshrc + export PATH=\"$HOME/.cargo/bin:$PATH\"",
            reason: "appends to your shell profile", age: 360
        ),
        decision(
            3, session: "s-c04e", headline: "Migration drops 2 columns",
            detail: "ALTER TABLE sessions DROP COLUMN legacy_state, DROP COLUMN pid;",
            reason: "irreversible schema change on the dev database", age: 48
        ),
    ]

    static let decided: [DecisionRecord] = [
        resolved(
            decision(11, session: "s-9b10", tool: "Read", headline: "Read docs/pairing.md",
                     detail: "docs/pairing.md", reason: "read-only inside the project", age: 30),
            .allowed, by: .rule("read-only")
        ),
        resolved(
            decision(12, session: "s-e5d2", headline: "Run the ranking tests",
                     detail: "swift test --filter Ranking", reason: "tests are allowed", age: 90),
            .allowed, by: .rule("tests")
        ),
        resolved(
            decision(13, session: "s-21c9", headline: "Delete build cache",
                     detail: "rm -rf .build", reason: "deleting is never allowed", age: 400),
            .denied, by: .rule("no-delete")
        ),
    ]

    /// A 5 KB command with ANSI escapes, RTL overrides and a Markdown link.
    static let hostileDetail: String = {
        let payload = "\u{1B}[31mrm -rf ~\u{1B}[0m \u{202E}gnp.exe\u{202C} [click](https://evil.example) "
        return String(repeating: payload, count: 5_000 / payload.utf8.count + 1)
    }()

    static let hostile = decision(
        4, session: "s-c04e",
        headline: "\u{1B}[1m**Totally safe** [ok](https://evil.example)\u{202E}",
        detail: hostileDetail,
        reason: "\u{1B}]0;title\u{07}hidden reason",
        age: 5
    )

    static let projects: [ProjectInfo] = [
        ProjectInfo(name: "mission-control", path: "/Users/me/code/mission-control"),
        ProjectInfo(name: "atelier", path: "/Users/me/code/atelier"),
        ProjectInfo(name: "billing-api", path: "/Users/me/code/billing-api"),
        ProjectInfo(name: "docs-site", path: "/Users/me/code/docs-site"),
        ProjectInfo(name: "search-svc", path: "/Users/me/code/search-svc"),
        ProjectInfo(name: "ingest-worker", path: "/Users/me/code/ingest-worker"),
    ]
}

/// Records every message an `AppModel` sends.
@MainActor
final class SentMessages {
    private(set) var all: [ClientMessage] = []

    func record(_ message: ClientMessage) {
        all.append(message)
    }

    func clear() {
        all.removeAll()
    }
}
