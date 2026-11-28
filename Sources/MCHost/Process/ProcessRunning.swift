import Foundation

public struct ProcessResult: Sendable, Equatable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data

    public init(status: Int32, stdout: Data, stderr: Data) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Runs one external process with an argument array, never a shell string.
public protocol ProcessRunning: Sendable {
    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult
}
