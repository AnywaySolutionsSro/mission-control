import Foundation

/// `ProcessRunning` backed by `Foundation.Process`. Arguments are passed as an array.
public struct SystemProcessRunner: ProcessRunning {
    public init() {}

    public func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try Self.runBlocking(executable, args, stdin: stdin) })
            }
        }
    }

    private static func runBlocking(_ executable: URL, _ args: [String], stdin: Data?) throws -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe

        try process.run()

        let group = DispatchGroup()
        let outBox = DataBox()
        let errBox = DataBox()
        for (pipe, box) in [(outPipe, outBox), (errPipe, errBox)] {
            group.enter()
            DispatchQueue.global().async {
                box.set(pipe.fileHandleForReading.readDataToEndOfFile())
                group.leave()
            }
        }
        // A child that exits without reading stdin closes the pipe. Suppress SIGPIPE for this
        // descriptor and ignore the resulting write error.
        let writer = inPipe.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? writer.write(contentsOf: stdin ?? Data())
        try? writer.close()

        process.waitUntilExit()
        group.wait()
        return ProcessResult(status: process.terminationStatus, stdout: outBox.value, stderr: errBox.value)
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }

    func set(_ newValue: Data) {
        lock.lock()
        data = newValue
        lock.unlock()
    }
}
