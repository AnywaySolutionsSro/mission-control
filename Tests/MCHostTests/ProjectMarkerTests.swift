import Darwin
import Foundation
import Testing
@testable import MCHost

extension SourceTree {
    /// A linked worktree at `relative`: a `.git` file naming `<repo>/.git/worktrees/<name>`.
    @discardableResult
    func worktree(_ relative: String, of repo: String = "/elsewhere/repo") throws -> URL {
        let url = try folder(relative)
        try text(relative + "/.git", "gitdir: \(repo)/.git/worktrees/\(url.lastPathComponent)\n")
        return url
    }

    func text(_ relative: String, _ content: String) throws {
        try Data(content.utf8).write(to: root.appendingPathComponent(relative))
    }
}

/// P1: the project marker, read on fake trees: repositories, linked worktrees, folders of
/// worktrees, links and files that are not git's.
@Suite struct ProjectMarkerTests {
    @Test func aGitFolderIsARepositoryAndNoGitIsNoMarker() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        #expect(ProjectMarker.of(try tree.folder("repo", git: true).path) == .repository)
        #expect(ProjectMarker.of(try tree.folder("plain").path) == .unmarked)
        #expect(ProjectMarker.of(tree.path + "/missing") == .unmarked)
    }

    @Test func aGitFileIntoWorktreesIsALinkedWorktree() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        #expect(ProjectMarker.of(try tree.worktree("wt").path) == .linkedWorktree)
        // A bare repository's worktrees, and a relative path that climbs out of the folder.
        try tree.folder("bare")
        try tree.text("bare/.git", "gitdir: /src/repo.git/worktrees/bare")
        #expect(ProjectMarker.of(tree.path + "/bare") == .linkedWorktree)
        try tree.folder("relative")
        try tree.text("relative/.git", "gitdir: ../../repo/.git/worktrees/relative/\n")
        #expect(ProjectMarker.of(tree.path + "/relative") == .linkedWorktree)
        // `..` cannot hide it: the path is normalised before it is read.
        try tree.folder("dotted")
        try tree.text("dotted/.git", "gitdir: /src/repo/.git/worktrees/x/../y")
        #expect(ProjectMarker.of(tree.path + "/dotted") == .linkedWorktree)
    }

    @Test func otherGitFilesAreRepositories() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("sub")
        try tree.text("sub/.git", "gitdir: ../.git/modules/sub")
        #expect(ProjectMarker.of(tree.path + "/sub") == .repository)
        try tree.folder("separate")
        try tree.text("separate/.git", "gitdir: /srv/git/separate.git\n")
        #expect(ProjectMarker.of(tree.path + "/separate") == .repository)
    }

    @Test func gitFilesThatAreNotGitsAreNoMarker() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        for (name, content) in [("garbage", "hello"), ("empty", ""), ("blank", "gitdir:   \n"), ("binary", "\u{FFFF}")] {
            try tree.folder(name)
            try tree.text(name + "/.git", content)
            #expect(ProjectMarker.of(tree.path + "/" + name) == .unmarked, "\(name)")
        }
        try tree.folder("huge")
        try tree.text("huge/.git", "gitdir: /x/worktrees/y\n" + String(repeating: "a", count: ProjectMarker.maxGitFileBytes))
        #expect(ProjectMarker.of(tree.path + "/huge") == .unmarked)
        try tree.folder("invalid")
        try Data([0x67, 0xFF, 0xFE]).write(to: tree.root.appendingPathComponent("invalid/.git"))
        #expect(ProjectMarker.of(tree.path + "/invalid") == .unmarked)
        // Unreadable.
        try tree.folder("locked")
        try tree.text("locked/.git", "gitdir: /x/worktrees/y")
        #expect(chmod(tree.path + "/locked/.git", 0) == 0)
        #expect(ProjectMarker.of(tree.path + "/locked") == .unmarked)
    }

    @Test func aLinkedGitIsNeverFollowed() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let real = try tree.folder("real", git: true)
        try tree.folder("linked")
        try tree.link("linked/.git", to: real.path + "/.git")
        #expect(ProjectMarker.of(tree.path + "/linked") == .unmarked)
        try tree.worktree("wt")
        try tree.folder("linkedFile")
        try tree.link("linkedFile/.git", to: tree.path + "/wt/.git")
        #expect(ProjectMarker.of(tree.path + "/linkedFile") == .unmarked)
        // A FIFO is neither file nor folder.
        try tree.folder("fifo")
        #expect(mkfifo(tree.path + "/fifo/.git", 0o600) == 0)
        #expect(ProjectMarker.of(tree.path + "/fifo") == .unmarked)
    }

    @Test func aFolderOfMostlyWorktreesIsAContainer() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.worktree("octopod-wt/P1")
        try tree.worktree("octopod-wt/P2")
        try tree.folder("octopod-wt/notes")
        try tree.file("octopod-wt/README")
        #expect(ProjectMarker.isWorktreeContainer(tree.path + "/octopod-wt"))
        // Half is not most; no children is no container; a link to a worktree is not a child.
        try tree.worktree("half/a")
        try tree.folder("half/b", git: true)
        try tree.link("half/c", to: tree.path + "/octopod-wt/P1")
        #expect(!ProjectMarker.isWorktreeContainer(tree.path + "/half"))
        #expect(!ProjectMarker.isWorktreeContainer(try tree.folder("empty").path))
        #expect(!ProjectMarker.isWorktreeContainer(tree.path + "/missing"))
    }

    /// Files sorted before it never hide a worktree: folders are picked before the bound.
    @Test func aRepositoryWhoseOnlyFolderIsAWorktreeIsAContainer() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("repo", git: true)
        for index in 0..<(ProjectMarker.maxContainerChildren + 6) {
            try tree.file(String(format: "repo/a%03d.txt", index))
        }
        try tree.worktree("repo/zz-feature")
        #expect(ProjectMarker.isWorktreeContainer(tree.path + "/repo"))
        let report = ProjectScanner(sources: folderSources([tree.root])).report()
        #expect(report.suggestions.isEmpty)
    }
}
