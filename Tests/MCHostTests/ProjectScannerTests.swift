import Foundation
import MCProtocol
import Testing
@testable import MCHost

private func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mc-scan-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    // `resolvingSymlinksInPath` strips `/private`; the scanner reports the real path.
    return URL(fileURLWithPath: String(cString: realpath(url.path, nil)))
}

private func makeDir(_ url: URL, git: Bool) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    if git {
        try FileManager.default.createDirectory(at: url.appendingPathComponent(".git"), withIntermediateDirectories: true)
    }
}

@Test func findsEveryChildFolderSortedAndSkipsTheRest() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    try makeDir(root.appendingPathComponent("zeta"), git: true)
    try makeDir(root.appendingPathComponent("alpha"), git: true)
    try makeDir(root.appendingPathComponent("no-git"), git: false)
    try makeDir(root.appendingPathComponent(".hidden"), git: true)
    try makeDir(root.appendingPathComponent("nested/inner"), git: true)
    try "x".write(to: root.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
    // A worktree has a `.git` file rather than a directory.
    let worktree = root.appendingPathComponent("wt")
    try makeDir(worktree, git: false)
    try "gitdir: /x".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

    let projects = try ProjectScanner(roots: [root]).scan()
    // Folders without git are projects too (W4-ROOTS), marked so.
    #expect(projects == [
        ProjectInfo(name: "alpha", path: root.appendingPathComponent("alpha").path),
        ProjectInfo(name: "nested", path: root.appendingPathComponent("nested").path, hasGit: false),
        ProjectInfo(name: "no-git", path: root.appendingPathComponent("no-git").path, hasGit: false),
        ProjectInfo(name: "wt", path: worktree.path),
        ProjectInfo(name: "zeta", path: root.appendingPathComponent("zeta").path),
    ])
}

@Test func doesNotFollowSymlinks() throws {
    let root = try makeTempDir()
    let elsewhere = try makeTempDir()
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: elsewhere)
    }
    try makeDir(elsewhere.appendingPathComponent("real"), git: true)
    try makeDir(root.appendingPathComponent("kept"), git: true)
    try FileManager.default.createSymbolicLink(
        at: root.appendingPathComponent("link"), withDestinationURL: elsewhere.appendingPathComponent("real")
    )

    #expect(try ProjectScanner(roots: [root]).scan().map(\.name) == ["kept"])
}

@Test func mergesRootsAndDeduplicates() throws {
    let rootA = try makeTempDir()
    let rootB = try makeTempDir()
    defer {
        try? FileManager.default.removeItem(at: rootA)
        try? FileManager.default.removeItem(at: rootB)
    }
    try makeDir(rootA.appendingPathComponent("b"), git: true)
    try makeDir(rootB.appendingPathComponent("a"), git: true)
    try makeDir(rootB.appendingPathComponent("b"), git: true)

    let projects = try ProjectScanner(roots: [rootA, rootB, rootA]).scan()
    #expect(projects.map(\.name) == ["a", "b", "b"])
    #expect(Set(projects.dropFirst().map(\.path)) == [rootA.appendingPathComponent("b").path, rootB.appendingPathComponent("b").path])
}

@Test func missingRootThrows() {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent("mc-missing-\(UUID().uuidString)")
    #expect(throws: ProjectScannerError.unreadableRoot(missing.path)) {
        try ProjectScanner(roots: [missing]).scan()
    }
}

@Test func emptyRootsGiveNoProjects() throws {
    #expect(try ProjectScanner(roots: []).scan().isEmpty)
}

@Test func capsAtOneThousandProjects() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    for index in 0..<(ProjectScanner.maxProjects + 5) {
        try makeDir(root.appendingPathComponent(String(format: "p%04d", index)), git: true)
    }
    let projects = try ProjectScanner(roots: [root]).scan()
    #expect(projects.count == 1000)
    #expect(projects.first?.name == "p0000")
    #expect(projects.last?.name == "p0999")
}
