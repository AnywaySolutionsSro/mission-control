import Foundation
import Testing
@testable import MCProtocol

/// G9: worktree isolation and the Git panel on the wire.
struct GitProtocolTests {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static let info = GitInfo(
        target: .session(id: "s-1"), branch: "mc/abc-fix", headSha: "0123456789ab", upstream: "origin/mc/abc-fix",
        ahead: 2, behind: 1, changedFiles: 3,
        commits: [GitCommit(sha: "0123456", subject: "Fix it", author: "Me", date: date)],
        pullRequest: PullRequestInfo(
            number: 12, title: "Fix it", state: .draft, url: "https://github.com/o/r/pull/12",
            reviewDecision: .reviewRequired, mergeable: .mergeable),
        checks: [CICheck(name: "build", state: .passed, url: nil)],
        github: .available, githubProblem: nil, worktreePath: "/w/s-1",
        keptWorktrees: [KeptWorktree(sessionId: "s-0", branch: "mc/old", path: "/w/s-0", changedFiles: 1, unmergedCommits: 2)],
        problem: nil, refreshedAt: date
    )

    static let preview = GitActionPreview(
        token: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, action: .push, target: .project(path: "/p"),
        directory: "/p", command: ["git", "push", "-u", "origin", "main"], expiresAt: date
    )

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try LineCodec.encode(value)
        #expect(try LineCodec.decode(T.self, from: data) == value)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try LineCodec.decode(type, from: Data(json.utf8))
    }

    @Test func everyGitMessageRoundTrips() throws {
        for message in [
            ClientMessage.gitStatus(target: .session(id: "s-1")), .gitStatus(target: .project(path: "/p")),
            .previewGitAction(target: .session(id: "s-1"), action: .createDraftPR),
            .previewGitAction(target: .session(id: "s-1"), action: .removeWorktree),
            .confirmGitAction(token: Self.preview.token),
            .startSession(projectPath: "/p", prompt: "go on", permissionMode: .rules, isolation: .worktree),
        ] {
            try roundTrip(message)
        }
        for message in [
            ServerMessage.gitInfo(Self.info), .gitActionPreview(Self.preview),
            .gitActionResult(GitActionResult(
                action: .createDraftPR, target: .project(path: "/p"), succeeded: true, message: "ok",
                url: "https://github.com/o/r/pull/1")),
        ] {
            try roundTrip(message)
        }
        #expect(Self.preview.id == Self.preview.token)
        #expect(Self.info.keptWorktrees[0].id == "s-0")
    }

    @Test func aStartWithoutIsolationDecodesAsNil() throws {
        let message = try decode(ClientMessage.self, #"{"startSession":{"projectPath":"/p","permissionMode":"rules"}}"#)
        #expect(message == .startSession(projectPath: "/p", prompt: nil, permissionMode: .rules, isolation: nil))
    }

    @Test func unknownValuesFromANewerPeerFallBack() throws {
        #expect(try decode(SessionIsolation.self, #""container""#) == .sameCheckout)
        #expect(try decode(SessionIsolation.self, #""worktree""#) == .worktree)
        #expect(try decode(PullRequestState.self, #""queued""#) == .unknown)
        #expect(try decode(ReviewDecision.self, #""dismissed""#) == ReviewDecision.none)
        #expect(try decode(Mergeability.self, #""blocked""#) == .unknown)
        #expect(try decode(CheckState.self, #""neutral""#) == .unknown)
        #expect(try decode(GitHubAccess.self, #""rateLimited""#) == .unknown)
        #expect(throws: DecodingError.self) { try decode(SessionIsolation.self, "7") }
    }

    @Test(arguments: [
        "https://github.com/o/r/pull/1",
        "https://github.com/o/r/actions/runs/5?check_suite_focus=true", "https://github.com/%zz",
    ])
    func gitHubAddressesAreAllowed(_ address: String) {
        #expect(GitHubURL.isAllowed(address))
        #expect(GitHubURL.checked(address) == address)
    }

    @Test(arguments: [
        "http://github.com/o/r", "https://github.com.evil.com/o", "https://github.com/", "https://github.com",
        "https://user@github.com/o", "https://github.com:8443/o", "javascript:alert(1)", "https://github.com/o r",
        "https://github.com/o\u{7F}", "https://github.com/o\\r", "https://evil.com/https://github.com/x",
        "https://github.com/<x>", "https://github.com/é", "https://github.com/a\"b", "https://github.com/" + String(repeating: "a", count: 600), "",
    ])
    func otherAddressesAreRefused(_ address: String) {
        #expect(!GitHubURL.isAllowed(address))
        #expect(GitHubURL.checked(address) == nil)
    }

    @Test func nothingCheckedIsNil() {
        #expect(GitHubURL.checked(nil) == nil)
    }
}
