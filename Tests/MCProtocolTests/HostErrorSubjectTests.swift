import Foundation
import Testing
@testable import MCProtocol

/// OLD3: what a request names becomes the subject of an error answering it.
struct HostErrorSubjectTests {
    private let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    @Test func theRequestNameIsTheWireCaseName() throws {
        let messages: [ClientMessage] = [
            .listAgents, .setSessionMode(sessionId: "s", mode: .plan), .hello(cursor: nil), .watchHealth,
        ]
        for message in messages {
            let json = try JSONSerialization.jsonObject(with: LineCodec.encode(message)) as? [String: Any]
            #expect(json?.keys.first == message.requestName)
        }
    }

    @Test func everyRoutedNameIsARealRequest() {
        let pairs: [(String, ClientMessage)] = [
            (RequestName.setSessionMode, .setSessionMode(sessionId: "s", mode: .plan)),
            (RequestName.watchTimeline, .watchTimeline(sessionId: "s", after: nil)),
            (RequestName.unwatchTimeline, .unwatchTimeline(sessionId: "s")),
            (RequestName.runCommand, .runCommand(sessionId: "s", command: .context)),
            (RequestName.openInTerminal, .openInTerminal(sessionId: "s", interrupt: false)),
            (RequestName.returnFromTerminal, .returnFromTerminal(sessionId: "s")),
            (RequestName.setSessionModel, .setSessionModel(sessionId: "s", model: nil, effort: nil)),
            (RequestName.restartSession, .restartSession(sessionId: "s")),
            (RequestName.listConversations, .listConversations(projectPath: "/p")),
            (RequestName.beginLogin, .beginLogin(agent: .claude)),
            (RequestName.submitLoginCode, .submitLoginCode(agent: .claude, code: "c")),
            (RequestName.sendSupervisorMessage, .sendSupervisorMessage(text: "t", context: nil)),
            (RequestName.searchFiles, .searchFiles(sessionId: "s", query: "q", requestId: id)),
            (RequestName.fetchProjectLogo, .fetchProjectLogo(projectPath: "/p")),
            (RequestName.addProjectSource, .addProjectSource(path: "/p")),
            (RequestName.removeProjectSource, .removeProjectSource(path: "/p")),
        ]
        for (name, message) in pairs {
            #expect(message.requestName == name)
        }
    }

    @Test func sessionRequestsNameTheirSession() {
        let messages: [ClientMessage] = [
            .setSessionMode(sessionId: "s-1", mode: .plan), .unwatchTimeline(sessionId: "s-1"),
            .gitStatus(target: .session(id: "s-1")), .beginAttachment(uploadId: id, sessionId: "s-1", name: "a", sizeBytes: 1, sha256: "h"),
        ]
        for message in messages {
            #expect(message.errorSubject.sessionId == "s-1")
            #expect(message.errorSubject.path == nil)
        }
    }

    @Test func projectAndSourceRequestsNameTheirPath() {
        let messages: [ClientMessage] = [
            .fetchProjectLogo(projectPath: "/p"), .gitStatus(target: .project(path: "/p")),
            .addProjectSource(path: "/p"), .startSession(projectPath: "/p", prompt: nil),
        ]
        for message in messages {
            #expect(message.errorSubject.path == "/p")
            #expect(message.errorSubject.sessionId == nil)
        }
    }

    @Test func itemRequestsNameTheirItem() {
        #expect(ClientMessage.decide(id: id, verdict: .allow, message: nil).errorSubject.itemId == id.uuidString)
        #expect(ClientMessage.prepareArtifactDownload(sessionId: "s", artifactId: "a-1").errorSubject.itemId == "a-1")
        #expect(ClientMessage.runCommand(sessionId: "s", command: .context).errorSubject.itemId == "context")
        #expect(ClientMessage.beginLogin(agent: .codex).errorSubject.itemId == "codex")
        // A message names its client id; one sent without one names nothing.
        #expect(ClientMessage.sendText(sessionId: "s", text: "hi", clientId: id).errorSubject
            == HostErrorSubject(request: "sendText", sessionId: "s", itemId: id.uuidString))
        #expect(ClientMessage.sendText(sessionId: "s", text: "hi").errorSubject.itemId == nil)
        #expect(ClientMessage.searchFiles(sessionId: "s", query: "q", requestId: id).errorSubject
            == HostErrorSubject(request: "searchFiles", sessionId: "s", itemId: id.uuidString))
    }

    @Test func aRequestThatNamesNothingHasOnlyItsName() {
        #expect(ClientMessage.listAgents.errorSubject == HostErrorSubject(request: "listAgents"))
        #expect(ClientMessage.ping(nonce: 1).errorSubject == HostErrorSubject(request: "ping"))
    }

    @Test func aHostileSessionIdTargetsNothing() {
        let long = String(repeating: "s", count: HostErrorSubject.maxIdBytes + 1)
        #expect(ClientMessage.interrupt(sessionId: long).errorSubject.sessionId == nil)
        #expect(ClientMessage.interrupt(sessionId: "").errorSubject.sessionId == nil)
    }

    // MARK: U12: the request id

    @Test func aCommandsErrorCarriesItsRequestId() {
        let subject = ClientMessage.runCommand(sessionId: "s", command: .stopTask(id: "t"), requestId: id).errorSubject
        #expect(subject.requestId == id)
        #expect(subject.itemId == "stopTask")
        #expect(ClientMessage.runCommand(sessionId: "s", command: .context).errorSubject.requestId == nil)
        #expect(ClientMessage.interrupt(sessionId: "s").errorSubject.requestId == nil)
    }

    @Test func theRequestIdRoundTripsAndIsOmittedWhenNone() throws {
        let subject = HostErrorSubject(request: "runCommand", sessionId: "s", itemId: "stopTask", requestId: id)
        let data = try LineCodec.encode(subject)
        #expect(try LineCodec.decode(HostErrorSubject.self, from: data.dropLast()) == subject)
        #expect(String(decoding: data, as: UTF8.self).contains(#""requestId":"00000000-0000-0000-0000-000000000001""#))
        let bare = String(decoding: try LineCodec.encode(HostErrorSubject(request: "ping")), as: UTF8.self)
        #expect(!bare.contains("requestId"))
    }

    @Test func aRequestIdThatIsNotAUUIDTargetsNothing() throws {
        for raw in [#""nope""#, "7", #""""#, #""\#(String(repeating: "a", count: 300))""#] {
            let json = #"{"request":"runCommand","sessionId":"s","requestId":"# + raw + "}"
            let subject = try LineCodec.decode(HostErrorSubject.self, from: Data(json.utf8))
            #expect(subject.requestId == nil)
            #expect(subject.sessionId == "s")
        }
    }
}
