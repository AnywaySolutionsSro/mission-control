import Foundation
import Testing
@testable import MCProtocol

/// The review contract: round trips over the line codec, forward-compatible enums, helpers.
@Suite struct ReviewProtocolTests {
    static let file = ChangedFile(path: "new\nname.swift", oldPath: "old.swift", status: .renamed, added: 3, removed: 1)
    static let hunk = DiffHunk(
        oldStart: 1, oldCount: 2, newStart: 1, newCount: 3, section: "func main()",
        lines: [.init(kind: .context, text: "a"), .init(kind: .removed, text: "b"), .init(kind: .added, text: "B"),
                .init(kind: .added, text: "c"), .init(kind: .noNewline, text: " No newline at end of file")]
    )

    func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        #expect(try LineCodec.decode(T.self, from: LineCodec.encode(value)) == value)
    }

    @Test func clientMessagesRoundTrip() throws {
        let messages: [ClientMessage] = [
            .listChanges(sessionId: "s-1", base: .head),
            .listChanges(sessionId: "s-1", base: .sessionStart),
            .fileDiff(sessionId: "s-1", path: "a/\u{1B}b", base: .upstream),
            .readFile(sessionId: "s-1", path: "README.md", startLine: 4001),
        ]
        for message in messages { try roundTrip(message) }
    }

    @Test func serverMessagesRoundTrip() throws {
        let messages: [ServerMessage] = [
            .changes(ChangeList(sessionId: "s-1", base: .head, baseCommit: "1a2b3c4d5e6f", files: [
                Self.file, ChangedFile(path: "b.bin", status: .modified, binary: true),
                ChangedFile(path: "huge.json", status: .added, added: 90_000, removed: 0, tooLarge: true),
                ChangedFile(path: "u.txt", status: .untracked),
            ], totalFiles: 812)),
            .changes(ChangeList(sessionId: "s-1", base: .upstream, baseCommit: nil, files: [], totalFiles: 0, error: "no upstream")),
            .fileDiff(FileDiff(sessionId: "s-1", path: "a", base: .head, hunks: [Self.hunk])),
            .fileDiff(FileDiff(sessionId: "s-1", path: "a", base: .head, hunks: [], binary: true, tooLarge: true, refusal: "sensitive file")),
            .fileChunk(FileChunk(sessionId: "s-1", path: "a", startLine: 1, lines: ["x", ""], totalLines: 2, byteSize: 3)),
            .fileChunk(FileChunk(sessionId: "s-1", path: "a", startLine: 1, lines: [], totalLines: 0, byteSize: 9, refusal: "binary file")),
        ]
        for message in messages { try roundTrip(message) }
    }

    @Test func unknownValuesFromANewerPeerDegrade() throws {
        #expect(try JSONDecoder().decode(ReviewBase.self, from: Data(#""sinceLunch""#.utf8)) == .head)
        #expect(try JSONDecoder().decode(ChangeStatus.self, from: Data(#""ignored""#.utf8)) == .unknown)
        for base in ReviewBase.allCases { try roundTrip(base) }
    }

    @Test func helpers() {
        #expect(Self.hunk.header == "@@ -1,2 +1,3 @@ func main()")
        #expect(DiffHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, section: "", lines: []).header == "@@ -0,0 +1,1 @@")
        #expect(ChangeList(sessionId: "s", base: .head, baseCommit: nil, files: [Self.file], totalFiles: 2).truncated)
        #expect(!ChangeList(sessionId: "s", base: .head, baseCommit: nil, files: [Self.file], totalFiles: 1).truncated)
        #expect(Self.file.id == Self.file.path)
        let statuses: [ChangeStatus] = [.added, .modified, .deleted, .renamed, .copied, .typeChanged, .unmerged, .untracked, .unknown]
        #expect(statuses.map(\.letter) == ["A", "M", "D", "R", "C", "T", "U", "?", "·"])
        #expect(FileChunk(sessionId: "s", path: "p", startLine: 1, lines: ["a"], totalLines: 2, byteSize: 1).isLast == false)
        #expect(FileChunk(sessionId: "s", path: "p", startLine: 2, lines: ["b"], totalLines: 2, byteSize: 1).isLast)
        #expect(FileChunk(sessionId: "s", path: "p", startLine: 1, lines: [], totalLines: 0, byteSize: 0, refusal: "x").isLast)
        #expect(ReviewLimits.maxAnswerBytes < LineCodec.maxLineBytes)
        #expect(ReviewLimits.chunkBytes * 2 < ReviewLimits.maxAnswerBytes)
    }

    @Test func linesAreSanitized() {
        #expect(ReviewText.line("\tx") == "    x")
        #expect(ReviewText.line("ab\tx") == "ab  x")
        #expect(ReviewText.line("\u{1B}[31mred") == "␛[31mred")
        #expect(ReviewText.line("a\u{202E}b") == "a\\u{202E}b")
        #expect(ReviewText.line(String(repeating: "x", count: 50), maxCharacters: 10).count == 10)
        #expect(ReviewText.line("") == "")
    }
}
