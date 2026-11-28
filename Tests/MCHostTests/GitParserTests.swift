import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// G9: git and gh output, including hostile output, becomes bounded, checked facts.
struct GitParserTests {
    static let sha = "0123456789abcdef0123456789abcdef01234567"

    @Test func statusReadsTheBranchSyncAndChanges() {
        let output = [
            "# branch.oid \(Self.sha)", "# branch.head mc/abc-fix", "# branch.upstream origin/mc/abc-fix",
            "# branch.ab +3 -2", "# stash 1",
            "1 .M N... 100644 100644 100644 aaa bbb Sources/a.swift",
            "2 R. N... 100644 100644 100644 aaa bbb R100 new.swift", "old.swift",
            "u UU N... 1 2 3 4 a b c conflict.swift",
            "? untracked.txt", "! ignored.o",
        ].joined(separator: "\0") + "\0"
        let summary = GitOutputParser.status(output)
        #expect(summary == GitStatusSummary(
            branch: "mc/abc-fix", rawBranch: "mc/abc-fix", headSha: "0123456789ab", upstream: "origin/mc/abc-fix",
            ahead: 3, behind: 2, changedFiles: 4))
    }

    @Test func detachedInitialAndMalformedHeaders() {
        let output = [
            "# branch.oid (initial)", "# branch.head (detached)", "# branch.ab +x -2", "# branch.ab +1", "# lonely",
            "# branch.ab -1 +2",
        ].joined(separator: "\0")
        #expect(GitOutputParser.status(output) == GitStatusSummary())
    }

    @Test func aHostileBranchIsShownSanitizedButKeptRaw() {
        let raw = "evil\u{1B}[31m\u{202E}name"
        let summary = GitOutputParser.status("# branch.head \(raw)\0")
        #expect(summary.rawBranch == raw)
        #expect(summary.branch == "evilname")
        #expect(!BranchName.isSafe(raw))
    }

    @Test func commitsAreParsedNewestFirstAndBounded() {
        let output = "abc1234\u{1F}Fix it\u{1F}Me\u{1F}1800000000\u{1E}\n"
            + "def5678\u{1F}\u{1B}]8;;https://x\u{7}click\u{1B}]8;;\u{7}\u{1F}You\u{1F}1800000100\u{1E}\n"
            + "nothex!\u{1F}s\u{1F}a\u{1F}1\u{1E}\n"
            + "abc\u{1F}too\u{1F}few\u{1E}\n"
            + "abc\u{1F}s\u{1F}a\u{1F}later\u{1E}\n"
            + "\u{1F}s\u{1F}a\u{1F}1\u{1E}\n"
            + "0123456789abcdef0\u{1F}" + String(repeating: "x", count: 500) + "\u{1F}a\u{1F}5\u{1E}\n"
        let commits = GitOutputParser.commits(output)
        #expect(commits.count == 3)
        #expect(commits[0] == GitCommit(sha: "abc1234", subject: "Fix it", author: "Me", date: Date(timeIntervalSince1970: 1_800_000_000)))
        #expect(commits[1].subject == "click")
        #expect(commits[2].sha == "0123456789ab")
        #expect(commits[2].subject.count == GitOutputParser.maxSubject)
    }

    @Test func numbersAndLastLines() {
        #expect(GitOutputParser.number("3\n") == 3)
        #expect(GitOutputParser.number("-1") == nil)
        #expect(GitOutputParser.number("x") == nil)
        #expect(GitOutputParser.lastLine("one\ntwo\n  \n") == "two")
        #expect(GitOutputParser.lastLine("") == "")
        #expect(GitService.problem("", fallback: "f") == "f")
        #expect(GitService.problem("fatal: \u{1B}[1mnot a repo\n", fallback: "f") == "fatal: not a repo")
        #expect(GitService.problem("error: rejected\nhint: pull first\n", fallback: "f") == "error: rejected")
        #expect(GitService.problem("remote: busy\nhint: retry\n", fallback: "f") == "remote: busy")
    }

    // MARK: gh

    static func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    @Test func aPullRequestWithItsChecks() throws {
        let data = Self.json([
            "number": 42, "title": "Add the Git panel", "state": "OPEN", "isDraft": true,
            "url": "https://github.com/o/r/pull/42", "reviewDecision": "CHANGES_REQUESTED", "mergeable": "CONFLICTING",
            "statusCheckRollup": [
                ["__typename": "CheckRun", "name": "build", "status": "COMPLETED", "conclusion": "SUCCESS",
                 "detailsUrl": "https://github.com/o/r/actions/runs/1"],
                ["__typename": "CheckRun", "name": "test", "status": "IN_PROGRESS", "conclusion": ""],
                ["__typename": "StatusContext", "context": "ci/legacy", "state": "FAILURE",
                 "targetUrl": "https://ci.example.com/1"],
                ["__typename": "Other"],
            ],
        ])
        let pr = try #require(GitHubParser.pullRequest(data))
        #expect(pr.info == PullRequestInfo(
            number: 42, title: "Add the Git panel", state: .draft, url: "https://github.com/o/r/pull/42",
            reviewDecision: .changesRequested, mergeable: .conflicting))
        #expect(pr.checks == [
            CICheck(name: "build", state: .passed, url: "https://github.com/o/r/actions/runs/1"),
            CICheck(name: "test", state: .pending, url: nil),
            CICheck(name: "ci/legacy", state: .failed, url: nil),
        ])
    }

    @Test func hostilePullRequestsAreCutOrRefused() throws {
        let hostile = Self.json([
            "number": 7, "title": "\u{1B}[2J\u{202E}" + String(repeating: "t", count: 400), "state": "MERGED",
            "url": "javascript:alert(1)", "reviewDecision": 5, "mergeable": ["x"],
            "statusCheckRollup": (0..<80).map { ["name": "c\($0)\u{7}", "state": "SUCCESS", "targetUrl": "file:///etc/passwd"] },
        ])
        let pr = try #require(GitHubParser.pullRequest(hostile))
        #expect(pr.info.title.count == GitHubParser.maxTitle)
        #expect(!pr.info.title.contains("\u{1B}"))
        #expect(pr.info.url == nil)
        #expect(pr.info.state == .merged && pr.info.reviewDecision == ReviewDecision.none && pr.info.mergeable == .unknown)
        #expect(pr.checks.count == GitHubParser.maxChecks)
        #expect(pr.checks[0] == CICheck(name: "c0", state: .passed, url: nil))
        #expect(GitHubParser.pullRequest(Self.json(["number": 7, "title": "t", "statusCheckRollup": "no"]))?.checks == [])

        for bad in [
            Data("not json".utf8), Data("[1]".utf8), Self.json(["number": "7", "title": "t"]),
            Self.json(["number": 1.5, "title": "t"]), Self.json(["number": 0, "title": "t"]),
            Self.json(["number": 99_999_999, "title": "t"]), Self.json(["number": 3]),
        ] {
            #expect(GitHubParser.pullRequest(bad) == nil)
        }
    }

    @Test func statesMapToTheirMeaning() {
        #expect(GitHubParser.state("OPEN", isDraft: false) == .open)
        #expect(GitHubParser.state("CLOSED", isDraft: false) == .closed)
        #expect(GitHubParser.state("NEW", isDraft: false) == .unknown)
        #expect(GitHubParser.review("APPROVED") == .approved)
        #expect(GitHubParser.review("REVIEW_REQUIRED") == .reviewRequired)
        #expect(GitHubParser.mergeable("MERGEABLE") == .mergeable)
        for failed in ["FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE"] {
            #expect(GitHubParser.conclusion(failed) == .failed)
        }
        for skipped in ["SKIPPED", "NEUTRAL", "STALE"] {
            #expect(GitHubParser.conclusion(skipped) == .skipped)
        }
        #expect(GitHubParser.conclusion(nil) == .unknown)
        #expect(GitHubParser.commitStatus("ERROR") == .failed)
        #expect(GitHubParser.commitStatus("PENDING") == .pending)
        #expect(GitHubParser.commitStatus("EXPECTED") == .pending)
        #expect(GitHubParser.commitStatus("SUCCESS") == .passed)
        #expect(GitHubParser.commitStatus(nil) == .unknown)
    }

    @Test func theCreatedPullRequestAddressIsTheLastGitHubLine() {
        let output = "Creating draft pull request for mc/x into main\n\nhttps://evil.example/x\nhttps://github.com/o/r/pull/9\n"
        #expect(GitHubParser.createdURL(output) == "https://github.com/o/r/pull/9")
        #expect(GitHubParser.createdURL("https://evil.example/x") == nil)
    }
}
