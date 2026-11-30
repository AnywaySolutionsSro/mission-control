import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A folder source as the old `roots` were: one level deep.
func folderSources(_ roots: [URL]) -> [(source: ProjectSource, url: URL)] {
    roots.map { (ProjectSource(path: $0.path), $0) }
}

/// P1: folder sources only suggest: repositories, and (PRJ1) plain folders with none inside.
@Suite struct ProjectScannerTests {
    @Test func suggestsFoldersSortedAndSkipsTheRest() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("zeta", git: true)
        try tree.folder("alpha", git: true)
        try tree.folder("no-git")
        try tree.folder(".hidden", git: true)
        try tree.folder("nested/inner", git: true)
        try tree.file("file.txt")
        try tree.worktree("wt")
        let report = ProjectScanner(sources: folderSources([tree.root])).report()
        #expect(report.projects.isEmpty)
        // One level deep: `nested` holds its repository too deep, so it is a project itself.
        #expect(report.suggestions == [
            ProjectInfo(name: "alpha", path: tree.path + "/alpha"),
            ProjectInfo(name: "nested", path: tree.path + "/nested", hasGit: false),
            ProjectInfo(name: "no-git", path: tree.path + "/no-git", hasGit: false),
            ProjectInfo(name: "zeta", path: tree.path + "/zeta"),
        ])
        #expect(report.statuses == [ProjectSourceStatus(
            source: ProjectSource(path: tree.path), projectCount: 4, suggestions: report.suggestions)])
    }

    @Test func doesNotFollowLinksInsideASource() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let elsewhere = try tree.folder("elsewhere/real", git: true)
        try tree.folder("src/kept", git: true)
        try tree.link("src/link", to: elsewhere.path)
        try tree.link("src/escape", to: "../elsewhere/real")
        let report = ProjectScanner(sources: folderSources([tree.root.appendingPathComponent("src")])).report()
        #expect(report.suggestions.map(\.name) == ["kept"])
    }

    @Test func mergesSourcesAndDeduplicates() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let rootA = try tree.folder("a")
        let rootB = try tree.folder("b")
        try tree.folder("a/b", git: true)
        try tree.folder("b/a", git: true)
        try tree.folder("b/b", git: true)
        let report = ProjectScanner(sources: folderSources([rootA, rootB, rootA])).report()
        #expect(report.suggestions.map(\.name) == ["a", "b", "b"])
        #expect(report.statuses.map(\.sharedCount) == [0, 0, 1])
    }

    @Test func noSourcesGiveNothing() {
        let report = ProjectScanner(sources: []).report()
        #expect(report.projects.isEmpty && report.suggestions.isEmpty && report.statuses.isEmpty)
    }

    @Test func suggestionsStopAtTheirCap() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        for index in 0..<(ProjectSourceLimits.maxSuggestions + 5) {
            try tree.folder(String(format: "one/p%04d", index), git: true)
        }
        try tree.folder("two/late", git: true)
        let report = ProjectScanner(sources: folderSources([tree.root.appendingPathComponent("one"), tree.root.appendingPathComponent("two")])).report()
        #expect(report.suggestions.count == ProjectSourceLimits.maxSuggestions)
        #expect(report.suggestions.first?.name == "p0000")
        #expect(report.statuses.map(\.projectCount) == [ProjectSourceLimits.maxSuggestions + 5, 1])
        #expect(report.statuses.map(\.suggestions.count) == [ProjectSourceLimits.maxSuggestions, 0])
    }
}
