import Foundation
import Testing
@testable import MCProtocol

/// W4-ROOTS: project sources on the wire. New messages round-trip, their optional fields
/// may be missing, and an unknown kind or an out-of-range depth decodes to something safe.
struct ProjectSourcesProtocolTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        #expect(try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)) == value)
    }

    @Test func everyMessageRoundTrips() throws {
        let proof = PresenceProof(signedAt: Date(timeIntervalSince1970: 9), signature: Data([7]))
        let source = ProjectSource(path: "~/code", kind: .folder, depth: 2)
        for message: ClientMessage in [
            .listProjectSources, .previewProjectSource(path: "~/a", kind: .project, depth: 1),
            .browseDirectory(path: "~"),
            .addProjectSource(path: "~", kind: .folder, depth: 2, confirmHome: true, proof: proof),
            .removeProjectSource(path: "~/a", proof: proof),
        ] {
            try roundTrip(message)
        }
        for message: ServerMessage in [
            .projectSources([ProjectSourceStatus(source: source, projectCount: 3, sharedCount: 1, problem: "x")]),
            .projectSourcePreview(ProjectSourcePreview(
                path: "~/a", kind: .project, depth: 1, projectCount: 1, sampleNames: ["a"], needsConfirmation: false,
                refusal: nil)),
            .directoryListing(DirectoryListing(path: "~", names: ["code"], truncated: true, refusal: nil)),
        ] {
            try roundTrip(message)
        }
        #expect(ProjectSourceStatus(source: source, projectCount: 0).id == "~/code")
    }

    @Test func optionalFieldsMayBeMissing() throws {
        let add = Data(#"{"addProjectSource":{"path":"~/x"}}"#.utf8)
        #expect(try JSONDecoder().decode(ClientMessage.self, from: add) == .addProjectSource(path: "~/x"))
        let preview = Data(#"{"previewProjectSource":{"path":"~/x"}}"#.utf8)
        #expect(try JSONDecoder().decode(ClientMessage.self, from: preview) == .previewProjectSource(path: "~/x"))
        let remove = Data(#"{"removeProjectSource":{"path":"~/x"}}"#.utf8)
        #expect(try JSONDecoder().decode(ClientMessage.self, from: remove) == .removeProjectSource(path: "~/x"))
        let bare = Data(#"{"path":"/p"}"#.utf8)
        #expect(try JSONDecoder().decode(ProjectSource.self, from: bare) == ProjectSource(path: "/p"))
    }

    @Test func anUnknownKindOrDepthDecodesSafely() throws {
        let newer = Data(#"{"path":"/p","kind":"monorepo","depth":9}"#.utf8)
        #expect(try JSONDecoder().decode(ProjectSource.self, from: newer) == ProjectSource(path: "/p", kind: .folder, depth: 2))
        let low = Data(#"{"path":"/p","kind":"project","depth":-3}"#.utf8)
        #expect(try JSONDecoder().decode(ProjectSource.self, from: low) == ProjectSource(path: "/p", kind: .project, depth: 1))
        #expect(ProjectSourceLimits.depth(nil) == 1)
    }

    @Test func sourceStatementsSignDistinctBytes() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let statements: [PresenceStatement] = [
            .addSource(path: "~/a", kind: nil, depth: 1), .addSource(path: "~/a", kind: .folder, depth: 1),
            .addSource(path: "~/a", kind: .folder, depth: 2), .addSource(path: "~/b", kind: .folder, depth: 1),
            .addSource(path: "~/a", kind: .project, depth: 1), .removeSource(path: "~/a"), .removeSource(path: "~/b"),
            .start(projectPath: "~/a", mode: .bypass),
        ]
        let messages = statements.map { $0.message(signedAt: at) }
        #expect(Set(messages).count == messages.count)
        #expect(String(decoding: statements[0].message(signedAt: at), as: UTF8.self)
            == "mc-presence-1|source-add|auto|1|\(PresenceStatement.hash("~/a"))|1800000000")
    }
}
