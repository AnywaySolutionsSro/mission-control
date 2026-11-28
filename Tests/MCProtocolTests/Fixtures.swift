import Foundation
@testable import MCProtocol

enum Fixtures {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static let session = SessionInfo(
        id: "s-1",
        name: "alpha",
        projectPath: "/Users/me/code/alpha",
        status: .waitingOnMe,
        lastActivity: date,
        task: "Fix the build"
    )

    static let decision = DecisionRecord(
        id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        sessionId: "s-1",
        requestId: "r-1",
        toolName: "Bash",
        headline: "git push",
        detail: "git push origin main",
        status: .allowed,
        decidedBy: .rule("read-only"),
        reason: "safe",
        createdAt: date,
        decidedAt: date
    )

    static let pendingDecision = DecisionRecord(
        id: UUID(uuidString: "66666666-2222-3333-4444-555555555555")!,
        sessionId: "s-1",
        requestId: "r-2",
        toolName: "Edit",
        headline: "Edit file",
        detail: "Sources/x.swift",
        status: .pending,
        decidedBy: nil,
        reason: nil,
        createdAt: date,
        decidedAt: nil
    )
}
