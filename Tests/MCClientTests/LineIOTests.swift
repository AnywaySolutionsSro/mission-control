import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCClient

@Suite struct LineBufferTests {
    @Test func splitsLinesAcrossChunks() throws {
        var buffer = LineBuffer(maxLineBytes: 16)
        #expect(try buffer.append(Data("ab".utf8)) == [])
        #expect(try buffer.append(Data("c\nd\n\nef".utf8)) == [Data("abc".utf8), Data("d".utf8), Data()])
        #expect(try buffer.append(Data("\n".utf8)) == [Data("ef".utf8)])
    }

    @Test func refusesLinesAboveTheCap() throws {
        var complete = LineBuffer(maxLineBytes: 3)
        #expect(throws: LineCodecError.tooLarge) { try complete.append(Data("abcd\n".utf8)) }
        var partial = LineBuffer(maxLineBytes: 3)
        #expect(try partial.append(Data("abc".utf8)) == [])
        #expect(throws: LineCodecError.tooLarge) { try partial.append(Data("d".utf8)) }
    }
}

@Suite struct DescriptorIOTests {
    @Test func retriesInterruptedCalls() {
        var calls = 0
        let result = retryingOnInterrupt {
            calls += 1
            if calls < 3 {
                errno = EINTR
                return -1
            }
            return 7
        }
        #expect(result == 7)
        #expect(calls == 3)
    }

    @Test func returnsOtherFailures() {
        let result = retryingOnInterrupt {
            errno = EBADF
            return -1
        }
        #expect(result == -1)
        #expect(errno == EBADF)
    }

    @Test func checkThrowsSystemErrors() throws {
        #expect(try check(3) == 3)
        errno = ENOENT
        #expect(throws: ChannelError.system(ENOENT)) { try check(-1) }
    }

    @Test func writeAllHandlesPartialWrites() throws {
        var written = Data()
        try writeAll(Data("hello".utf8)) { bytes in
            let count = min(2, bytes.count)
            written.append(contentsOf: bytes.prefix(count))
            return count
        }
        #expect(written == Data("hello".utf8))
    }

    @Test func writeAllThrowsOnFailure() {
        #expect(throws: ChannelError.system(EPIPE)) {
            try writeAll(Data("x".utf8)) { _ in
                errno = EPIPE
                return -1
            }
        }
    }

    @Test func pumpYieldsLinesUntilEndOfFile() {
        var chunks = [Data("a\nb".utf8), Data("c\n".utf8)]
        var lines: [Data] = []
        let error = LinePump.run(maxLineBytes: 8, read: { buffer in
            guard !chunks.isEmpty else { return 0 }
            let chunk = chunks.removeFirst()
            chunk.copyBytes(to: buffer)
            return chunk.count
        }, yield: { lines.append($0) })
        #expect(error == nil)
        #expect(lines == [Data("a".utf8), Data("bc".utf8)])
    }

    @Test func pumpReportsReadErrors() {
        let error = LinePump.run(maxLineBytes: 8, read: { _ in
            errno = EIO
            return -1
        }, yield: { _ in })
        #expect(error as? ChannelError == .system(EIO))
    }

    @Test func pumpReportsOversizedLines() {
        let error = LinePump.run(maxLineBytes: 2, read: { buffer in
            Data("abc".utf8).copyBytes(to: buffer)
            return 3
        }, yield: { _ in })
        #expect(error as? LineCodecError == .tooLarge)
    }
}
