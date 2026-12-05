import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// OLD3 review round 1: every fixed error text a host handler sends has a code on purpose.
/// A new or changed `.error("…")` literal fails here until the table (`HostErrors.swift`)
/// gives it a code, or this list says it is a plain refusal.
struct HostErrorTableTests {
    /// Fixed texts that are deliberately `refused`: nothing on a client acts on them.
    static let refusals: Set<String> = [
        "no client channel", "unexpected relay hello", "this agent takes no code", "the idea was dismissed",
        "session is not interrupted", "nothing to change", "not a supervisor message", "not a project source message",
        "not a logo message", "conversation already open", "already subscribed",
        "not a suggestions message", "not a config change", "not a grant message",
    ]

    /// The `.error("…")` literals (without interpolation) in the host's sources.
    static func literalTexts() throws -> [String] {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MCHost")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        let pattern = try NSRegularExpression(pattern: #"\.error\("([^"\\]*)"\)"#)
        var texts: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                texts.append(String(text[Range(match.range(at: 1), in: text)!]))
            }
        }
        return texts
    }

    @Test func everyLiteralHasACodeOrIsAKnownRefusal() throws {
        let texts = try Self.literalTexts()
        #expect(texts.count > 30)
        for text in Set(texts) {
            let coded = HostErrorCode(hostText: text) != .refused
            #expect(coded != Self.refusals.contains(text), "\(text)")
        }
    }

    /// The texts clients act on are never written out by hand: a typo would lose their code.
    @Test func theTextsClientsActOnComeFromTheirConstants() throws {
        let acted = [HostErrorText.unknownSession, HostErrorText.unknownProject, HostErrorText.storeFailure]
        #expect(try Self.literalTexts().filter(acted.contains).isEmpty)
        #expect(HostErrorCode(hostText: HostErrorText.unknownSession) == .unknownSession)
        #expect(HostErrorCode(hostText: HostErrorText.unknownProject) == .unknownProject)
        #expect(HostErrorCode(hostText: HostErrorText.storeFailure) == .storeFailure)
        // REV1 I1: a message that may have landed is neither refused nor failed.
        #expect(HostErrorCode(hostText: HostEngine.mayNotHaveBeenSent) == .outcomeUnknown)
        #expect(HostErrorCode(hostText: "\(HostErrorText.noLogo): /p") == .notFound)
    }

    /// Every table entry is a text some host code can send: none is left over.
    @Test func theTableHasNoStaleEntries() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MCHost")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var all = ""
        for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "HostErrors.swift" {
            all += try String(contentsOf: file, encoding: .utf8)
        }
        // The shared constants live in HostErrors.swift itself; the test above covers them.
        let shared: Set = [HostErrorText.unknownSession, HostErrorText.unknownProject, HostErrorText.storeFailure]
        for text in HostErrorCode.fixedTexts.keys where !shared.contains(text) {
            #expect(all.contains("\"\(text)\""), "\(text)")
        }
    }
}
