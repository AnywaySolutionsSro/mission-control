import Foundation
@testable import MCHost

/// A throwaway git repository in a resolved temporary directory, driven by the real git.
struct GitRepo {
    let url: URL
    var path: String { url.path(percentEncoded: false) }

    /// A new repository with an identity and no global or system config.
    init(at url: URL? = nil) throws {
        self.url = url ?? URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-git-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: self.url, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.email", "test@example.com")
        try git("config", "user.name", "Test")
        try git("config", "commit.gpgsign", "false")
    }

    /// A repository that is already there (a submodule's checkout).
    static func existing(_ url: URL) -> GitRepo {
        GitRepo(existing: url)
    }

    private init(existing url: URL) {
        self.url = url
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    @discardableResult
    func git(_ args: String...) throws -> String {
        try git(args)
    }

    @discardableResult
    func git(_ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", path] + args
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw GitFailure(args: args) }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct GitFailure: Error {
        let args: [String]
    }

    func write(_ name: String, _ text: String) throws {
        try write(name, Data(text.utf8))
    }

    func write(_ name: String, _ data: Data) throws {
        let file = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    func commitAll(_ message: String = "commit") throws {
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
    }

    var head: String {
        (try? git("rev-parse", "HEAD")) ?? ""
    }
}

/// A process runner that answers every call from a closure, for git's failure paths.
struct FakeGit: ProcessRunning {
    let respond: @Sendable ([String]) throws -> ProcessResult

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        try respond(args)
    }

    /// The command after the global options (`ChangeReview.globalOptions`).
    static func command(_ args: [String]) -> [String] {
        Array(args.drop { $0 != "-C" }.dropFirst(2))
    }

    static func ok(_ text: String) -> ProcessResult {
        ProcessResult(status: 0, stdout: Data(text.utf8), stderr: Data())
    }
}
