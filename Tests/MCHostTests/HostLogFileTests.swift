import Foundation
import Testing
@testable import MCHost

/// The rotating host log (review V2): bounded, redacted, in a private folder.
@Suite struct HostLogFileTests {
    private struct Folder {
        let base = URL(fileURLWithPath: realTemporaryDirectory())
            .appendingPathComponent("mc-log-" + UUID().uuidString.prefix(8))
        var logs: URL { base.appendingPathComponent("logs") }

        init() {
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }

        func cleanup() { try? FileManager.default.removeItem(at: base) }

        func text(_ url: URL) -> String {
            (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        }
    }

    private static let fixed: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) }

    // MARK: Redaction

    @Test(arguments: [
        ("token=abc123", "token=[redacted]"),
        ("ntfy topic: mc-secret-topic", "ntfy topic: [redacted]"),
        (#"{"api_key": "k-1"}"#, #"{"api_key": "[redacted]"}"#),
        ("x_access_token=zz&ok=1", "x_access_token=[redacted]&ok=1"),
        ("Authorization: Bearer abc.def", "Authorization: Bearer [redacted]"),
        ("sent with bearer xyz", "sent with bearer [redacted]"),
        ("key sk-ant-api03-abcdefgh1234 leaked", "key [redacted] leaked"),
        ("ghp_abcdefghijklmnop1234", "[redacted]"),
        ("github_pat_abcdefghijklmnop_1234", "[redacted]"),
        ("xoxb-12345678-abc", "[redacted]"),
        ("id AKIAABCDEFGHIJKLMNOP end", "id [redacted] end"),
        ("jwt eyJhbGciOiJ.eyJzdWIiOiIx.SflKxwRJSMeKKF2Q", "jwt [redacted]"),
        ("blob 0123456789abcdef0123456789abcdef01 end", "blob [redacted] end"),
    ])
    func secretsAreRedacted(_ input: String, _ expected: String) {
        #expect(LogRedaction.redact(input) == expected)
        #expect(!LogRedaction.redact(input).contains("abc123"))
    }

    @Test func whatADiagnosisNeedsStaysReadable() {
        let line = "host: session 0f8e2c1a-6b1d-4c4e-9a37-5d2f1e8b7c90 (mc-demo-0f8e2c) failed: /Users/me/code/demo/a.swift"
        #expect(LogRedaction.redact(line) == line)
        #expect(LogRedaction.redact("unknown key in config") == "unknown key in config")
    }

    // MARK: The file

    @Test func linesAreStampedRedactedAndKeptOnOneLine() throws {
        let folder = Folder()
        defer { folder.cleanup() }
        let file = RotatingLogFile(directory: folder.logs, clock: Self.fixed, onFailure: { _ in })
        file.write("first\nline token=abc")
        file.write("second")
        let lines = folder.text(file.url()).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix(" first line token=[redacted]"))
        #expect(lines[0].hasPrefix("2027-01-15T08:00:00.000"))
        #expect(lines[1].hasSuffix(" second"))
        // Private: the folder 0700, the file 0600.
        let folderMode = try FileManager.default.attributesOfItem(atPath: folder.logs.path)[.posixPermissions] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: file.url().path)[.posixPermissions] as? Int
        #expect(folderMode == 0o700)
        #expect(fileMode == 0o600)
    }

    @Test func longMessagesAreCut() {
        let ascii = RotatingLogFile.clean(String(repeating: "a ", count: 5_000))
        #expect(ascii.utf8.count <= RotatingLogFile.maxMessageBytes + RotatingLogFile.truncationMark.utf8.count)
        #expect(ascii.hasSuffix(RotatingLogFile.truncationMark))
        let wide = RotatingLogFile.clean(String(repeating: "é", count: 10_000))
        #expect(wide.utf8.count <= RotatingLogFile.maxMessageBytes + RotatingLogFile.truncationMark.utf8.count)
    }

    @Test func theLogRotatesAndKeepsAtMostItsFiles() {
        let folder = Folder()
        defer { folder.cleanup() }
        let file = RotatingLogFile(directory: folder.logs, maxBytes: 1, files: 2, clock: Self.fixed, onFailure: { _ in })
        let chunk = String(repeating: "x ", count: 1_500)
        for index in 0..<10 { file.write("\(index) \(chunk)") }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.logs.path))?.sorted()
        #expect(names == ["host.1.log", "host.log"])
        // Never more than the bound (8 KiB here: the bound is at least two full lines).
        for index in 0..<2 {
            let size = (try? FileManager.default.attributesOfItem(atPath: file.url(index).path)[.size] as? Int) ?? 0
            #expect(size <= 2 * RotatingLogFile.maxMessageBytes)
        }
        #expect(folder.text(file.url()).contains(" 9 x"))
        #expect(!folder.text(file.url(1)).contains(" 0 x"))
    }

    @Test func aMissingMiddleFileIsSkippedWhenRotating() {
        let folder = Folder()
        defer { folder.cleanup() }
        let file = RotatingLogFile(directory: folder.logs, maxBytes: 1, files: 3, clock: Self.fixed, onFailure: { _ in })
        let chunk = String(repeating: "y ", count: 1_500)
        for index in 0..<3 { file.write("\(index) \(chunk)") }
        try? FileManager.default.removeItem(at: file.url(1))
        for index in 3..<7 { file.write("\(index) \(chunk)") }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.logs.path))?.sorted()
        #expect(names == ["host.1.log", "host.2.log", "host.log"])
    }

    @Test func aFailureIsReportedOnceAndNeverThroughALink() throws {
        let folder = Folder()
        defer { folder.cleanup() }
        let reports = LogRecorder()
        let file = RotatingLogFile(directory: folder.logs, onFailure: reports.record)
        file.write("creates the folder")
        try FileManager.default.removeItem(at: file.url())
        let elsewhere = folder.base.appendingPathComponent("elsewhere.log")
        try FileManager.default.createSymbolicLink(at: file.url(), withDestinationURL: elsewhere)
        file.write("one")
        file.write("two")
        #expect(reports.all.count == 1)
        #expect(!FileManager.default.fileExists(atPath: elsewhere.path))
        // Once writing works again, the next failure is reported again.
        try FileManager.default.removeItem(at: file.url())
        file.write("three")
        try FileManager.default.removeItem(at: file.url())
        try FileManager.default.createSymbolicLink(at: file.url(), withDestinationURL: elsewhere)
        file.write("four")
        #expect(reports.all.count == 2)
        #expect(reports.all.first?.contains("host log: writing") == true)
    }

    @Test func anInsecureFolderIsRefused() throws {
        let folder = Folder()
        defer { folder.cleanup() }
        FileManager.default.createFile(atPath: folder.logs.path, contents: Data())
        let reports = LogRecorder()
        RotatingLogFile(directory: folder.logs, files: 0, onFailure: reports.record).write("x")
        #expect(reports.all.count == 1)
    }

    @Test func aSingleFileLogStartsOver() {
        let folder = Folder()
        defer { folder.cleanup() }
        let file = RotatingLogFile(directory: folder.logs, maxBytes: 1, files: 1, clock: Self.fixed, onFailure: { _ in })
        let chunk = String(repeating: "z ", count: 1_500)
        for index in 0..<4 { file.write("\(index) \(chunk)") }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.logs.path))?.sorted()
        #expect(names == ["host.log"])
        #expect(folder.text(file.url()).contains(" 3 z"))
    }

    @Test func theHostLogLivesInTheAppsOwnFolder() {
        let paths = HostPaths(root: URL(fileURLWithPath: "/tmp/mc-root"))
        #expect(paths.logsDir.path == "/tmp/mc-root/logs")
    }
}
