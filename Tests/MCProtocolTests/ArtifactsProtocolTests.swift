import Foundation
import Testing
@testable import MCProtocol

/// A1: artifact messages round-trip, decode tolerantly, and a full chunk fits one line.
struct ArtifactsProtocolTests {
    static let artifact = ArtifactInfo(
        projectPath: "/Users/me/code/app", relativePath: "build/App.app", kind: .appBundle, sizeBytes: 1_234,
        modifiedAt: Date(timeIntervalSince1970: 1_800_000_000), isDirectory: true, origin: .buildOutput)

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try LineCodec.encode(value)
        #expect(try LineCodec.decode(T.self, from: data.dropLast()) == value)
    }

    @Test func everyArtifactMessageRoundTrips() throws {
        let download = UUID()
        for message in [
            ClientMessage.listArtifacts(sessionId: "s"),
            .pinArtifact(sessionId: "s", relativePath: "a/b.txt"),
            .unpinArtifact(sessionId: "s", relativePath: "a/b.txt"),
            .readArtifactChunk(sessionId: "s", artifactId: "id", offset: 7, length: 512),
            .prepareArtifactDownload(sessionId: "s", artifactId: "id"),
            .readDownloadChunk(downloadId: download, offset: 0, length: 1),
            .releaseArtifactDownload(downloadId: download),
        ] {
            try roundTrip(message)
        }
        for message in [
            ServerMessage.artifacts(sessionId: "s", items: [Self.artifact]),
            .artifactChunk(id: "id", offset: 3, data: Data([0, 1, 255]), eof: true),
            .artifactPrepared(PreparedDownload(artifactId: "id", downloadId: download, sizeBytes: 9, sha256: "ab")),
            .artifactError(id: "id", code: .rateLimited, message: "slow down"),
        ] {
            try roundTrip(message)
        }
    }

    @Test func aFullChunkFitsOneLine() throws {
        let data = Data(repeating: 0xFF, count: ArtifactLimits.maxChunkBytes)
        let line = try LineCodec.encode(ServerMessage.artifactChunk(id: String(repeating: "f", count: 36), offset: .max, data: data, eof: false))
        #expect(line.count < LineCodec.maxLineBytes)
    }

    @Test func chunkDataTravelsAsBase64() throws {
        let line = String(decoding: try LineCodec.encode(ServerMessage.artifactChunk(id: "i", offset: 0, data: Data("hi".utf8), eof: true)), as: UTF8.self)
        #expect(line.contains(#""data":"aGk=""#))
    }

    @Test func unknownEnumValuesDecodeTolerantly() throws {
        let json = #"""
            {"id":"x","projectPath":"/p","relativePath":"a.weird","kind":"hologram","sizeBytes":1,
             "modifiedAt":"2027-01-15T08:00:00Z","isDirectory":false,"origin":"teleported","extra":true}
            """#
        let info = try LineCodec.decode(ArtifactInfo.self, from: Data(json.replacingOccurrences(of: "\n", with: "").utf8))
        #expect(info.kind == .other)
        #expect(info.origin == .buildOutput)
        let error = try LineCodec.decode(ServerMessage.self, from: Data(#"{"artifactError":{"id":"i","code":"meltdown","message":"m"}}"#.utf8))
        #expect(error == .artifactError(id: "i", code: .failed, message: "m"))
    }

    @Test func idsAreStableHashesOfTheRelativePath() {
        #expect(ArtifactInfo.id(for: "build/App.app") == Self.artifact.id)
        #expect(Self.artifact.id.count == 32)
        #expect(ArtifactInfo.id(for: "a") != ArtifactInfo.id(for: "b"))
        #expect(Self.artifact.name == "App.app")
    }

    @Test func kindsAreClassifiedByExtension() {
        #expect(ArtifactKind.classify("report.HTML", isDirectory: false) == .html)
        #expect(ArtifactKind.classify("a.pdf", isDirectory: false) == .pdf)
        #expect(ArtifactKind.classify("a.png", isDirectory: false) == .image)
        #expect(ArtifactKind.classify("README.md", isDirectory: false) == .markdown)
        #expect(ArtifactKind.classify("log.txt", isDirectory: false) == .text)
        #expect(ArtifactKind.classify("a.zip", isDirectory: false) == .archive)
        #expect(ArtifactKind.classify("a.dmg", isDirectory: false) == .diskImage)
        #expect(ArtifactKind.classify("a.pkg", isDirectory: false) == .package)
        #expect(ArtifactKind.classify("Makefile", isDirectory: false) == .other)
        // A file named like a bundle is not one; a folder is a bundle only by extension.
        #expect(ArtifactKind.classify("fake.app", isDirectory: false) == .other)
        #expect(ArtifactKind.classify("A.app", isDirectory: true) == .appBundle)
        #expect(ArtifactKind.classify("A.xcarchive", isDirectory: true) == .archive)
        #expect(ArtifactKind.classify("folder", isDirectory: true) == .other)
        #expect(ArtifactKind.classify("x.pdf", isDirectory: true) == .other)
        #expect(ArtifactKind.isBundleDirectory("/x/A.framework"))
        #expect(ArtifactKind.isBundleDirectory("A.xcarchive"))
        #expect(!ArtifactKind.isBundleDirectory("folder"))
    }

    @Test func onlyRateLimitsAndBusyAreTransient() {
        #expect(ArtifactErrorCode.allCases.filter(\.isTransient) == [.rateLimited, .busy])
    }
}
