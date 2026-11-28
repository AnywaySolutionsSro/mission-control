import Foundation
import Testing
@testable import MCProtocol

struct MentionedPathsTests {
    @Test func findsAbsoluteHomeAndRelativePaths() {
        let text = """
        Report: /private/tmp/claude-501/-Users-me-code-site/10b9e52f-0a5e-45d6-b7c9-f5c75f2d93a2/scratchpad/unlighthouse/.unlighthouse/reports/lighthouse.html.
        See `docs/report.md`, ./out/a.pdf and **build/App.app**; open file:///tmp/x/report.html or ~/Desktop/shot.png.
        Fixed Sources/MCUI/A.swift:42:7 and (src/b.ts:9), plus [the log](logs/run.log)!
        """
        #expect(MentionedPaths.extract(from: text) == [
            "/private/tmp/claude-501/-Users-me-code-site/10b9e52f-0a5e-45d6-b7c9-f5c75f2d93a2/scratchpad/unlighthouse/.unlighthouse/reports/lighthouse.html",
            "docs/report.md", "out/a.pdf", "build/App.app", "/tmp/x/report.html", "~/Desktop/shot.png",
            "Sources/MCUI/A.swift", "src/b.ts", "logs/run.log",
        ])
    }

    @Test func skipsWhatIsNotAPath() {
        let text = """
        https://example.com/a/b.html report.html ../up/x.txt a/../b.txt ~bob/x/y.txt /etc/hosts a/b a/.env x/y.toolongextension
        a/b.c-d /usr/lib/x.so\u{7}z dir/name.
        """
        #expect(MentionedPaths.extract(from: text) == [])
        #expect(MentionedPaths.candidate(String(repeating: "a/", count: 600) + "b.txt") == nil)
        #expect(MentionedPaths.hasExtension("x.") == false)
    }

    @Test func eachPathOnceAndAtMostThirtyTwo() {
        let many = (0..<40).map { "d/f\($0).txt" }.joined(separator: " ")
        #expect(MentionedPaths.extract(from: "a/b.txt a/b.txt").count == 1)
        #expect(MentionedPaths.extract(from: many).count == MentionedPaths.maxPerText)
    }
}

struct SignInLinkTests {
    static let mcp = "https://auth.example.com/authorize?response_type=code&client_id=x&redirect_uri=http%3A%2F%2Flocalhost%3A54321%2Fcallback&state=s"

    @Test func aLoopbackCallbackIsASignInLink() throws {
        let link = try #require(SignInLink(sessionId: "s-1", url: Self.mcp))
        #expect(link.port == 54321)
        #expect(link.site == "auth.example.com")
        #expect(link.id == "s-1 " + Self.mcp)
        #expect(link.isValid)
        for host in ["127.0.0.1", "[::1]", "LOCALHOST"] {
            #expect(SignInLinks.callback(of: "https://a.b/x?redirect_uri=http://\(host):1455/auth/callback")?.port == 1455)
        }
    }

    @Test func refusesForeignCallbacksAndOddPages() {
        let refused = [
            // A callback to another host is never forwarded.
            "https://a.b/x?redirect_uri=http://evil.example.com:5000/callback",
            "https://a.b/x?redirect_uri=http://192.168.1.2:5000/callback",
            "https://a.b/x?redirect_uri=https://localhost:5000/callback",
            "https://a.b/x?redirect_uri=http://user@localhost:5000/callback",
            "https://a.b/x?redirect_uri=http://localhost/callback",
            "https://a.b/x?redirect_uri=http://localhost:80/callback",
            "https://a.b/x?redirect_uri=urn:ietf:wg:oauth:2.0:oob",
            "https://a.b/x?redirect_uri=http://u:p@localhost:5000/cb",
            "https://a.b/x?client_id=1",
            "https://a.b/x",
            "http://a.b/x?redirect_uri=http://localhost:5000/cb",
            "https://u:p@a.b/x?redirect_uri=http://localhost:5000/cb",
            "https:///x?redirect_uri=http://localhost:5000/cb",
            "https://a.b/x?redirect_uri=http://localhost:5000/cb&pad=" + String(repeating: "x", count: 5_000),
            "not a url at all ::",
        ]
        for url in refused {
            #expect(SignInLink(sessionId: "s", url: url) == nil, "\(url)")
        }
    }

    @Test func findsDistinctLinksInAScreen() {
        let screen = """
        Please visit this URL to authenticate: \(Self.mcp)
        again: \(Self.mcp)
        docs: https://docs.example.com/oauth
        other https://a.b/x?redirect_uri=http://evil.example.com:5000/cb
        """
        #expect(SignInLinks.find(in: screen, sessionId: "s-1").map(\.port) == [54321])
        let many = (0..<6).map { "https://a.b/\($0)?redirect_uri=http://localhost:\(5000 + $0)/cb" }.joined(separator: "\n")
        #expect(SignInLinks.find(in: many, sessionId: "s").count == SignInLinks.maxPerText)
    }

    @Test func aTamperedLinkIsNotValid() throws {
        let link = try #require(SignInLink(sessionId: "s-1", url: Self.mcp))
        var json = String(decoding: try JSONEncoder().encode(link), as: UTF8.self)
        json = json.replacingOccurrences(of: "54321", with: "22")
        let forged = try JSONDecoder().decode(SignInLink.self, from: Data(json.utf8))
        #expect(!forged.isValid)
    }

    @Test func theMessageRoundTrips() throws {
        let link = try #require(SignInLink(sessionId: "s-1", url: Self.mcp))
        let message = ServerMessage.signInLinks(sessionId: "s-1", links: [link])
        #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(message)) == message)
    }
}

struct ArtifactRootTests {
    @Test func scratchpadItemsCarryTheirRootAndOwnId() throws {
        let date = Date(timeIntervalSince1970: 0)
        let project = ArtifactInfo(
            projectPath: "/p", relativePath: "r.html", kind: .html, sizeBytes: 1, modifiedAt: date, isDirectory: false, origin: .mentioned)
        let scratch = ArtifactInfo(
            projectPath: "/s", relativePath: "r.html", kind: .html, sizeBytes: 1, modifiedAt: date, isDirectory: false,
            origin: .mentioned, root: .scratchpad)
        #expect(project.root == nil && !project.isInScratchpad)
        #expect(scratch.isInScratchpad && scratch.id != project.id)
        #expect(scratch.id == ArtifactInfo.id(for: "r.html", root: .scratchpad))
        // A project item encodes as before (no root); a newer host's root reads as the project.
        #expect(!String(decoding: try JSONEncoder().encode(project), as: UTF8.self).contains("root"))
        #expect(try JSONDecoder().decode(ArtifactRoot.self, from: Data(#""volume""#.utf8)) == .project)
        let decoded = try JSONDecoder().decode(ArtifactInfo.self, from: JSONEncoder().encode(scratch))
        #expect(decoded == scratch)
    }
}
