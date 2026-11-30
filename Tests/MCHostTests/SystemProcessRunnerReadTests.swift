import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// The pipe readers of `SystemProcessRunner` on the paths a signal or a broken descriptor
/// takes. The system calls are stood in for (`ReadCalls`); the pipe is real, and no
/// process runs.
@Suite(.timeLimit(.minutes(1))) struct SystemProcessRunnerReadTests {
    /// A pipe holding `text`, its writing end closed.
    private func pipe(holding text: String) throws -> Pipe {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try pipe.fileHandleForWriting.close()
        return pipe
    }

    @Test func aSignalDuringAWaitOrAReadIsRetriedAndNothingIsLost() throws {
        let pipe = try pipe(holding: "hello")
        let system = SystemProcessRunner.ReadCalls()
        let calls = Mutex<(polls: Int, reads: Int)>((0, 0))
        var stand = SystemProcessRunner.ReadCalls()
        let pollOnce = Mutex(true), readOnce = Mutex(true)
        stand.poll = { descriptor, timeout in
            calls.withLock { $0.polls += 1 }
            if pollOnce.withLock({ value in defer { value = false }; return value }) {
                errno = EINTR
                return -1
            }
            return system.poll(descriptor, timeout)
        }
        stand.read = { descriptor, buffer in
            calls.withLock { $0.reads += 1 }
            if readOnce.withLock({ value in defer { value = false }; return value }) {
                errno = EINTR
                return -1
            }
            return system.read(descriptor, buffer)
        }
        let box = DataBox()
        SystemProcessRunner.drain(pipe.fileHandleForReading, into: box, limit: 1_024, until: ReaderFlag(), calls: stand) {
            Issue.record("no overflow")
        }
        #expect(String(decoding: box.value, as: UTF8.self) == "hello")
        // Each interrupted call was made again: two waits and two reads before the text,
        // then a wait and a read that find the end.
        #expect(calls.withLock { $0.polls } == 3)
        #expect(calls.withLock { $0.reads } == 3)
    }

    @Test func aWaitThatFailsForAnotherReasonEndsTheReading() throws {
        let pipe = try pipe(holding: "never read")
        var stand = SystemProcessRunner.ReadCalls()
        let reads = Mutex(0)
        stand.poll = { _, _ in
            errno = EBADF
            return -1
        }
        stand.read = { _, _ in
            reads.withLock { $0 += 1 }
            return 0
        }
        let box = DataBox()
        SystemProcessRunner.drain(pipe.fileHandleForReading, into: box, limit: 1_024, until: ReaderFlag(), calls: stand) {
            Issue.record("no overflow")
        }
        #expect(box.value.isEmpty)
        #expect(reads.withLock { $0 } == 0)
    }
}
