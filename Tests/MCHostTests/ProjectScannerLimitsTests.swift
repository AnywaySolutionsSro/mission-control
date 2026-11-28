import Foundation
import Testing
@testable import MCHost

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private func makeRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mc-scan-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func readValues(_ url: URL) throws -> URLResourceValues {
    try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
}

@Test func stopsAfterScanningFiveThousandEntries() throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    for index in 0..<(ProjectScanner.maxScanned + 10) {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(String(format: "d%05d", index)), withIntermediateDirectories: false
        )
    }
    let counter = CallCounter()
    let scanner = ProjectScanner(roots: [root]) { url in
        counter.increment()
        return try readValues(url)
    }
    // Every folder is a project now (W4-ROOTS): the list stops at its own cap.
    let found = try scanner.scan()
    #expect(found.count == ProjectScanner.maxProjects)
    #expect(counter.value == ProjectScanner.maxScanned)
}

@Test func skipsChildWhoseAttributesCannotBeRead() throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    for name in ["good", "bad"] {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(name).appendingPathComponent(".git"), withIntermediateDirectories: true
        )
    }
    struct Unreadable: Error {}
    let scanner = ProjectScanner(roots: [root]) { url in
        if url.lastPathComponent == "bad" { throw Unreadable() }
        return try readValues(url)
    }
    #expect(try scanner.scan().map(\.name) == ["good"])
}
