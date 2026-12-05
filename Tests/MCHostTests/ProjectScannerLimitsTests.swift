import Foundation
import MCProtocol
import Testing
@testable import MCHost

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

@Suite struct ProjectScannerLimitsTests {
    @Test func stopsAfterScanningFiveThousandEntries() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        for index in 0..<(ProjectScanner.maxScanned + 10) {
            try FileManager.default.createDirectory(
                at: tree.root.appendingPathComponent(String(format: "d%05d", index)), withIntermediateDirectories: false)
        }
        let counter = CallCounter()
        let scanner = ProjectScanner(sources: folderSources([tree.root])) { url in
            counter.increment()
            return try ProjectScanner.readAttributes(url)
        }
        // Each is a plain folder: suggested up to the cap, and the budget still holds.
        let report = scanner.report()
        #expect(report.suggestions.count == ProjectSourceLimits.maxSuggestions)
        #expect(report.statuses.map(\.projectCount) == [ProjectScanner.maxScanned])
        #expect(counter.value == ProjectScanner.maxScanned)
    }

    @Test func skipsChildWhoseAttributesCannotBeRead() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("good", git: true)
        try tree.folder("bad", git: true)
        struct Unreadable: Error {}
        let scanner = ProjectScanner(sources: folderSources([tree.root])) { url in
            if url.lastPathComponent == "bad" { throw Unreadable() }
            return try ProjectScanner.readAttributes(url)
        }
        #expect(scanner.report().suggestions.map(\.name) == ["good"])
    }

    @Test func explicitProjectsStopAtTheirCap() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let entries = try (0..<(ProjectScanner.maxProjects + 2)).map { index in
            let url = try tree.folder(String(format: "p%04d", index))
            return (source: ProjectSource(path: url.path, kind: ProjectSourceKind.project), url: url)
        }
        #expect(ProjectScanner(sources: entries).report().projects.count == ProjectScanner.maxProjects)
    }
}
