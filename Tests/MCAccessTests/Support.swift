import Darwin
import Foundation
import MCHost
import Synchronization
@testable import MCAccess

/// A private temporary folder, removed by `cleanUp()`. Nothing here touches `~/.ssh`.
struct TempDir {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mc-access-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    var keyPaths: AppKeyPaths { AppKeyPaths(appDirectory: url.appendingPathComponent("AI Mission Control")) }

    func mode(_ path: String) -> mode_t {
        var info = stat()
        lstat(path, &info)
        return info.st_mode & 0o7777
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Answers each run from a closure and records the calls.
final class FakeRunner: ProcessRunning {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
    }

    private let recorded = Mutex<[Call]>([])
    private let respond: @Sendable (Call) throws -> ProcessResult

    init(_ respond: @escaping @Sendable (Call) throws -> ProcessResult) {
        self.respond = respond
    }

    var calls: [Call] { recorded.withLock { $0 } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        let call = Call(executable: executable.path, arguments: args)
        recorded.withLock { $0.append(call) }
        return try respond(call)
    }

    static func output(_ text: String, status: Int32 = 0) -> ProcessResult {
        ProcessResult(status: status, stdout: Data(text.utf8), stderr: Data())
    }
}

struct Refused: Error {}

enum Keys {
    /// A well-formed Ed25519 public key whose 32 key bytes are all `byte`.
    static func key(_ byte: UInt8 = 1) -> SSHPublicKey {
        SSHPublicKey(blob: SSHPublicKey.blobPrefix + Data(repeating: byte, count: 32))!
    }
}
