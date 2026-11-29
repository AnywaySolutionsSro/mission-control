import Foundation
import Testing
@testable import MCProtocol

struct SupervisorContextTests {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)
    static let id = UUID(uuidString: "00000000-0000-0000-0000-0000000000CD")!

    static func record(_ detail: String, tool: String = "Bash", headline: String = "p · Bash: x", rule: String? = nil)
        -> DecisionRecord
    {
        DecisionRecord(
            id: id, sessionId: "s", requestId: "r", toolName: tool, headline: headline, detail: detail, status: .pending,
            decidedBy: nil, reason: nil, createdAt: at, decidedAt: nil, ruleReason: rule)
    }

    @Test func fieldsAreSanitizedAndBounded() {
        let context = SupervisorContext(
            area: .sessions, projectPath: "/p/demo", sessionId: "s-1", decisionId: Self.id,
            item: "Bash \u{1B}[31m·\u{202E} rm\n-rf", excerpt: "line one\n\u{1B}]0;title\u{07}line two\u{200B}")
        #expect(context.item == "Bash · rm -rf")
        #expect(context.excerpt == "line one\nline two")
        #expect(context.label == "Sessions · Bash · rm -rf")
        #expect(SupervisorContext(area: .decided, excerpt: "x").label == "Decided for you")
        #expect(SupervisorContext(area: .inbox, item: " \u{200B} ", excerpt: "").item == nil)

        let huge = SupervisorContext(
            area: .inbox, projectPath: "/" + String(repeating: "p", count: 1_000), sessionId: String(repeating: "s", count: 128),
            item: String(repeating: "é", count: 500), excerpt: String(repeating: "x", count: 100_000))
        #expect(huge.byteCount <= SupervisorContext.maxBytes)
        #expect(huge.item!.utf8.count <= SupervisorContext.maxItemBytes)
        #expect(huge.excerpt.hasSuffix("…"))
    }

    @Test func pathsAndIdsMustBeClean() {
        #expect(SupervisorContext(area: .project, projectPath: "relative/p", excerpt: "").projectPath == nil)
        #expect(SupervisorContext(area: .project, projectPath: "/p\u{1B}[2J", excerpt: "").projectPath == nil)
        #expect(SupervisorContext(area: .project, projectPath: "/" + String(repeating: "a", count: 1_024), excerpt: "").projectPath == nil)
        #expect(SupervisorContext(area: .sessions, sessionId: "", excerpt: "").sessionId == nil)
        #expect(SupervisorContext(area: .sessions, sessionId: "a b", excerpt: "").sessionId == nil)
        #expect(SupervisorContext(area: .sessions, sessionId: "a\u{200B}", excerpt: "").sessionId == nil)
        #expect(SupervisorContext(area: .sessions, sessionId: String(repeating: "a", count: 129), excerpt: "").sessionId == nil)
        #expect(SupervisorContext.fit("ééé", bytes: 5) == "éé")
    }

    @Test func decodingIsTolerantAndBoundsAgain() throws {
        let raw = Data(#"{"area":"hologram","item":"a\u001b[2Jb","excerpt":"ok","future":1}"#.utf8)
        let context = try JSONDecoder().decode(SupervisorContext.self, from: raw)
        #expect(context.area == .unknown && context.item == "ab" && context.excerpt == "ok")
        #expect(context.area.label == "Elsewhere")
        let empty = try JSONDecoder().decode(SupervisorContext.self, from: Data("{}".utf8))
        #expect(empty == SupervisorContext(area: .unknown, excerpt: ""))
        let hostile = Data((#"{"area":"inbox","excerpt":""# + String(repeating: "x", count: 40_000) + #""}"#).utf8)
        #expect(try JSONDecoder().decode(SupervisorContext.self, from: hostile).byteCount <= SupervisorContext.maxBytes)
        for area in SupervisorContext.Area.allCases {
            #expect(!area.label.isEmpty)
            let context = SupervisorContext(area: area, projectPath: "/p", sessionId: "s", decisionId: Self.id, item: "i", excerpt: "e")
            #expect(try JSONDecoder().decode(SupervisorContext.self, from: JSONEncoder().encode(context)) == context)
        }
    }

    @Test func secretRelatedDecisions() {
        #expect(SupervisorContext.isSecretRelated(Self.record("ls", rule: SupervisorContext.sensitiveRuleReason)))
        #expect(SupervisorContext.isSecretRelated(Self.record("cat ~/.SSH/config")))
        #expect(SupervisorContext.isSecretRelated(Self.record("curl -H 'Authorization: Bearer abc'")))
        #expect(SupervisorContext.isSecretRelated(Self.record("x", headline: "p · Read: /app/.env")))
        // The app's own folder, under its name from before the rename and after it.
        #expect(SupervisorContext.isSecretRelated(Self.record("cat ~/Library/Application Support/MissionControl/config.json")))
        #expect(SupervisorContext.isSecretRelated(Self.record("cat ~/Library/Application Support/Octopod/config.json")))
        #expect(!SupervisorContext.isSecretRelated(Self.record("swift test", rule: "not covered by rules")))
    }

    @Test func writtenOutCredentialsAreSecretRelated() {
        let secrets = [
            "git clone https://bot:hunter2@example.com/r.git", "curl ftp://u:@example.com", "export AKIAABCDEFGHIJKLMNOP",
            "echo sk_live_abc", "echo sk_test_abc", "echo github_pat_abc", "echo xoxb-1", "echo xoxp-1", "echo ghp_abc",
            "STRIPE_KEY=abc make", "export GH_TOKEN = abc", "DB_SECRET=x", "ADMIN_PASSWORD=x", "PASSWD=x", "api_key=x",
            "Api_Key=x", "config 'KEY'=x",
        ]
        for detail in secrets {
            #expect(SupervisorContext.isSecretRelated(Self.record(detail)), "\(detail)")
        }
        // Hidden characters cannot split a marker or a pattern.
        #expect(SupervisorContext.isSecretRelated(Self.record("cat ~/.s\u{200B}sh/config")))
        #expect(SupervisorContext.isSecretRelated(Self.record("AWS_KEY\u{202E}=x")))
        #expect(SupervisorContext.isSecretRelated(Self.record("AKIA\u{0007}ABCDEFGHIJKLMNOP")))
        let plain = ["git clone https://example.com/r.git", "ls -la", "make test KEYS", "echo akia123", "swift build -c release"]
        for detail in plain {
            #expect(!SupervisorContext.isSecretRelated(Self.record(detail)), "\(detail)")
        }
    }

    @Test func aSecretRelatedHeadlineCarriesNoToolInput() {
        let session = SessionInfo(id: "s", name: "s", projectPath: "/p/demo", status: .idle, lastActivity: Self.at, task: nil)
        let secret = Self.record("cat ~/.ssh/id_rsa", headline: "demo · Bash: cat ~/.ssh/id_rsa")
        #expect(SupervisorContext.shownHeadline(secret, sessions: [session]) == "demo · Bash")
        #expect(SupervisorContext.shownHeadline(secret, sessions: []) == "Bash")
        let plain = Self.record("swift test", headline: "demo · Bash: swift test")
        #expect(SupervisorContext.shownHeadline(plain, sessions: [session]) == "demo · Bash: swift test")
    }

    @Test func globalThreadMessages() throws {
        let global = ThreadMessage(
            id: Self.id, projectPath: ThreadMessage.globalThread, role: .user, body: "hi", at: Self.at, ideaId: nil,
            contextLabel: "Inbox · x")
        #expect(global.isGlobal)
        #expect(!ThreadMessage(id: Self.id, projectPath: "/p", role: .user, body: "hi", at: Self.at, ideaId: nil).isGlobal)
        // An older peer's message has no label.
        let old = Data(#"{"id":"00000000-0000-0000-0000-0000000000CD","projectPath":"/p","role":"user","body":"b","at":0}"#.utf8)
        #expect(try JSONDecoder().decode(ThreadMessage.self, from: old).contextLabel == nil)
    }

    @Test func messagesRoundTrip() throws {
        let context = SupervisorContext(area: .inbox, decisionId: Self.id, item: "Bash · ls", excerpt: "Command:\nls")
        let clients: [ClientMessage] = [
            .openSupervisor, .closeSupervisor, .sendSupervisorMessage(text: "safe?", context: context),
            .sendSupervisorMessage(text: "hi", context: nil),
        ]
        for message in clients {
            #expect(try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(message)) == message)
        }
        let withoutContext = Data(#"{"sendSupervisorMessage":{"text":"hi"}}"#.utf8)
        #expect(try JSONDecoder().decode(ClientMessage.self, from: withoutContext) == .sendSupervisorMessage(text: "hi", context: nil))
        let thread = [ThreadMessage(
            id: Self.id, projectPath: ThreadMessage.globalThread, role: .supervisor, body: "**ok**", at: Self.at, ideaId: nil,
            contextLabel: "Sessions · s")]
        for message in [ServerMessage.supervisorThread(thread), .supervisorThread([]), .threadMessage(thread[0])] {
            #expect(try JSONDecoder().decode(ServerMessage.self, from: JSONEncoder().encode(message)) == message)
        }
    }
}
