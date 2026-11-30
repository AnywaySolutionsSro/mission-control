import Foundation
import Testing
@testable import MCProtocol

/// CDX1: the wire of Codex folder trust (read it, ask Codex to record it) and of a start's
/// outcome (`sessionStarted`, a failure's coded reason).
@Suite struct FolderTrustProtocolTests {
    static let path = "/Users/someone/work/demo"
    static let proof = PresenceProof(signedAt: Date(timeIntervalSince1970: 1_000), signature: Data([1]))

    @Test func theTrustMessagesRoundTripAndNeedTheFeature() throws {
        let messages: [ClientMessage] = [
            .readFolderTrust(agent: .codex, projectPath: Self.path), .trustFolder(agent: .codex, projectPath: Self.path),
            .trustFolder(agent: .codex, projectPath: Self.path, proof: Self.proof),
        ]
        for message in messages {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
            #expect(message.requiredFeature == .folderTrust)
            #expect(!message.isServed(by: [.mcpServers]) && message.isServed(by: [.folderTrust]))
            #expect(message.errorSubject.path == Self.path && message.errorSubject.itemId == "codex")
        }
        #expect(messages[0].requestName == RequestName.readFolderTrust)
        #expect(messages[1].requestName == RequestName.trustFolder)
        #expect(HostFeature.current.isSuperset(of: [.folderTrust, .startOutcomes]))
    }

    @Test func theAnswersRoundTrip() throws {
        let answers: [ServerMessage] = [
            .folderTrust(FolderTrust(agent: .codex, projectPath: Self.path, shownPath: "~/work/demo", state: .untrusted)),
            .folderTrust(FolderTrust(agent: .codex, projectPath: Self.path, shownPath: Self.path, state: .unknown, failure: "no")),
            .sessionStarted(sessionId: "s1", projectPath: Self.path),
        ]
        for answer in answers {
            #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(answer)) == answer)
        }
    }

    @Test func anUnknownStateOrReasonFromANewerHostFailsClosed() throws {
        let line = #"{"agent":"codex","projectPath":"/a","shownPath":"/a","state":"halfTrusted"}"#
        let trust = try JSONDecoder().decode(FolderTrust.self, from: Data(line.utf8))
        #expect(trust.state == .unknown && !trust.isTrusted)
        #expect(try JSONDecoder().decode(StartFailureReason.self, from: Data(#""newKind""#.utf8)) == .unknown)
    }

    @Test func theShownPathIsUsedOnlyWhenItNamesTheSameFolder() {
        func shown(_ shownPath: String, _ path: String = Self.path) -> String {
            FolderTrust(agent: .codex, projectPath: path, shownPath: shownPath, state: .trusted).displayPath
        }
        #expect(shown("~/work/demo") == "~/work/demo")
        #expect(shown(Self.path) == Self.path)
        // Another folder, a bare "~", a shorter tail, or hidden characters: the full path.
        // ... or a tail that would make `~` stand for something other than a home folder.
        for bad in ["~/work/other", "~", "~/demo/", "~/demo", "~/work/de\u{202E}mo", "", "/elsewhere", "~/../x", "~/someone/work/demo"] {
            #expect(shown(bad) == Self.path, "\(bad)")
        }
        #expect(shown("~/x", "/var/root/x") == "~/x")
        #expect(shown("~/x", "/Volumes/a/x") == "/Volumes/a/x")
        #expect(shown("~/x", "/a\u{7}/x") == "/a/x")
    }

    @Test func theHostShortensItsOwnHomeOnly() {
        #expect(FolderTrust.shown(Self.path, home: "/Users/someone") == "~/work/demo")
        #expect(FolderTrust.shown(Self.path, home: "/Users/someone/") == "~/work/demo")
        #expect(FolderTrust.shown("/Users/someone", home: "/Users/someone") == "~")
        #expect(FolderTrust.shown("/Users/someoneelse/x", home: "/Users/someone") == "/Users/someoneelse/x")
        #expect(FolderTrust.shown(Self.path, home: "") == Self.path)
        #expect(FolderTrust.shown(Self.path, home: "/") == Self.path)
    }

    @Test func theConfirmationNamesTheFolderAndTheProofBindsIt() {
        let trust = FolderTrust(agent: .codex, projectPath: Self.path, shownPath: "~/work/demo", state: .untrusted)
        #expect(trust.confirmation == "Codex will record that it trusts ~/work/demo.")
        // What trusting lets Codex do, said plainly: its MCP servers run now and later.
        #expect(FolderTrust.disclosure == "Codex will load this folder's own settings, including any MCP servers it defines, "
            + "now and in every later session. Every later Codex session in this folder may then run without asking. "
            + "Trust only folders you trust.")
        let statement = PresenceStatement.trustFolder(agent: .codex, path: Self.path)
        let at = Date(timeIntervalSince1970: 1_000)
        #expect(statement.message(signedAt: at) != PresenceStatement.trustFolder(agent: .codex, path: Self.path + "x").message(signedAt: at))
        #expect(statement.message(signedAt: at) != PresenceStatement.trustFolder(agent: .claude, path: Self.path).message(signedAt: at))
        #expect(statement.message(signedAt: at) != PresenceStatement.start(projectPath: Self.path, mode: .bypass).message(signedAt: at))
        #expect(String(decoding: statement.message(signedAt: at), as: UTF8.self).hasPrefix("mc-presence-1|folder-trust|codex|"))
    }

    @Test func aFailureCarriesItsReasonAndAnOlderOneHasNone() throws {
        let error = HostError(.failed, message: "Codex doesn't trust ~/x.", subject: HostErrorSubject(request: "startSession"), reason: .untrustedFolder)
        let decoded = try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(ServerMessage.failure(error)))
        #expect(decoded == .failure(error))
        guard case .failure(let read) = decoded else { return #expect(Bool(false)) }
        #expect(read.reason == .untrustedFolder)
        let old = try JSONDecoder().decode(HostError.self, from: Data(#"{"code":"failed","message":"m"}"#.utf8))
        #expect(old.reason == nil)
        let odd = try JSONDecoder().decode(HostError.self, from: Data(#"{"code":"failed","message":"m","reason":7}"#.utf8))
        #expect(odd.reason == nil && odd.message == "m")
        // A subject added later keeps the reason.
        #expect(error.with(subject: HostErrorSubject(request: "resumeConversation")).reason == .untrustedFolder)
    }
}
