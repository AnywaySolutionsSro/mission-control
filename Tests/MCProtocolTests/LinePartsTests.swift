import Foundation
import Testing
@testable import MCProtocol

/// N2: long lines in pieces of at most 32 KiB (`LineParts`), joined by the client.
@Suite struct LinePartsTests {
    static let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private func pieces(_ line: Data) throws -> [(index: Int, last: Bool, text: String)] {
        try #require(LineParts.split(line, id: Self.id)).map { message in
            guard case .linePart(_, let index, let last, let text) = message else { throw CancellationError() }
            return (index, last, text)
        }
    }

    @Test func aShortLineIsNotCutAndAnInvalidOneIsRefused() {
        #expect(LineParts.split(Data(repeating: UInt8(ascii: "a"), count: LineParts.splitAbove), id: Self.id) == nil)
        var invalid = Data(repeating: UInt8(ascii: "a"), count: LineParts.splitAbove)
        invalid.append(0xFF)
        #expect(LineParts.split(invalid, id: Self.id) == nil)
    }

    @Test func aLineWithoutItsNewlineIsCutWhole() throws {
        let text = String(repeating: "b", count: LineParts.splitAbove + 1)
        let cut = try pieces(Data(text.utf8))
        #expect(cut.map(\.text).joined() == text)
        #expect(cut.last?.last == true && cut.dropLast().allSatisfy { !$0.last })
    }

    @Test func piecesNeverSplitACharacterAndJoinToTheLine() throws {
        // Two-, three- and four-byte characters across every boundary.
        let text = String(repeating: "aé€😀\"\\", count: 8_000)
        let line = try LineCodec.encode(ServerMessage.error(text))
        let parts = try pieces(line)
        #expect(parts.count > 2)
        #expect(parts.allSatisfy { $0.text.utf8.count <= LineParts.textBytes })
        #expect(parts.map(\.index) == Array(parts.indices))
        #expect(parts.map(\.last) == parts.indices.map { $0 == parts.count - 1 })
        for part in parts {
            let encoded = try LineCodec.encode(ServerMessage.linePart(id: Self.id, index: part.index, last: part.last, text: part.text))
            #expect(encoded.count <= LineParts.splitAbove)
        }
        var assembler = LineAssembler()
        var joined: Data?
        for part in parts {
            joined = try assembler.take(id: Self.id, index: part.index, last: part.last, text: part.text)
            #expect(assembler.openCount == (part.last ? 0 : 1))
        }
        #expect(joined == line.dropLast())
        #expect(try LineCodec.decode(ServerMessage.self, from: try #require(joined)) == .error(text))
        // A line without its newline is cut the same way.
        #expect(try pieces(line.dropLast()).map(\.text) == parts.map(\.text))
    }

    @Test func piecesOfTwoLinesMayInterleave() throws {
        var assembler = LineAssembler()
        let other = UUID()
        #expect(try assembler.take(id: Self.id, index: 0, last: false, text: "{\"error\":") == nil)
        #expect(try assembler.take(id: other, index: 0, last: false, text: "{\"error\":\"b") == nil)
        #expect(try assembler.take(id: Self.id, index: 1, last: true, text: "\"a\"}") == Data("{\"error\":\"a\"}".utf8))
        #expect(try assembler.take(id: other, index: 1, last: true, text: "\"}") == Data("{\"error\":\"b\"}".utf8))
    }

    @Test func aBrokenStreamOfPiecesIsRefused() {
        var assembler = LineAssembler()
        #expect(throws: LineAssembler.Failure.outOfOrder) { try assembler.take(id: Self.id, index: 1, last: false, text: "x") }
        #expect(throws: LineAssembler.Failure.outOfOrder) {
            _ = try assembler.take(id: Self.id, index: 0, last: false, text: "x")
            _ = try assembler.take(id: Self.id, index: 2, last: false, text: "x")
        }
        var crowded = LineAssembler()
        #expect(throws: LineAssembler.Failure.tooManyOpen) {
            for _ in 0...LineAssembler.maxOpen { _ = try crowded.take(id: UUID(), index: 0, last: false, text: "x") }
        }
        var large = LineAssembler()
        let piece = String(repeating: "x", count: LineCodec.maxLineBytes / 2)
        #expect(throws: LineAssembler.Failure.tooLarge) {
            _ = try large.take(id: Self.id, index: 0, last: false, text: piece)
            _ = try large.take(id: Self.id, index: 1, last: false, text: piece)
        }
    }
}
