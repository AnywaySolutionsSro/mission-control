import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// W4-ROOTS: every refusal of a path a client asks to add or browse, the detected kind,
/// and the browse listing (names only, bounded).
@Suite struct ProjectSourceGuardTests {
    typealias Refusal = ProjectSourceGuard.Refusal

    private func refusal(_ checks: ProjectSourceGuard, _ path: String) -> Refusal? {
        if case .failure(let refusal) = checks.check(path) { return refusal }
        return nil
    }

    @Test func pathsOfTheWrongShapeOrPlaceAreRefused() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let checks = ProjectSourceGuard(home: tree.path)
        let cases: [(String, Refusal)] = [
            ("code", .notAbsolute), ("~user/code", .notAbsolute), ("/a\nb", .notAbsolute),
            ("/" + String(repeating: "a", count: ProjectSourceLimits.maxPathBytes), .notAbsolute),
            ("/a/../b", .notPlain), ("/a//b", .notPlain), ("/a/./b", .notPlain),
            ("~/.ssh", .hidden), ("/", .wholeDisk), ("/System", .system), ("/usr/local/src", .system),
            ("/Users", .system), ("/tmp", .system), ("~/Library/Mobile Documents", .system), ("~/Applications", .system),
        ]
        for (path, expected) in cases {
            #expect(refusal(checks, path) == expected, "\(path)")
        }
    }

    @Test func whatIsOnDiskIsChecked() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let target = try tree.folder("real")
        try tree.link("link", to: target.path)
        try tree.file("file")
        let checks = ProjectSourceGuard(home: tree.path)
        #expect(refusal(checks, "~/gone") == .missing)
        #expect(refusal(checks, "~/link") == .link)
        #expect(refusal(checks, "~/file") == .notDirectory)
        #expect(refusal(ProjectSourceGuard(home: tree.path, uid: getuid() + 1), "~/real") == .notOwned)
        #expect(refusal(ProjectSourceGuard(home: tree.path, mountFlags: { _ in 0 }), "~/real") == .network)
        #expect(refusal(ProjectSourceGuard(home: tree.path, mountFlags: { _ in nil }), "~/real") == .network)
        // Through a linked folder into a system folder (root-owned, so checked as root would be).
        try tree.link("sys", to: "/usr")
        #expect(refusal(ProjectSourceGuard(home: tree.path, uid: 0), "~/sys/bin") == .system)
        #expect(try checks.check(" ~/real/ ").get() == .init(stored: "~/real", expanded: target.path, isHome: false))
        #expect(try checks.check("~").get().isHome)
        #expect(checks.stored("/elsewhere") == "/elsewhere")
    }

    @Test func aSourceIsDetectedLimitedAndNeverTwice() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("code/app", git: true)
        try tree.folder("cad/followme")
        try tree.folder("repo", git: true)
        try tree.folder("repo/src")
        try FileManager.default.createDirectory(atPath: tree.path + "/.git", withIntermediateDirectories: true)
        let checks = ProjectSourceGuard(home: tree.path)
        func source(_ path: String, _ kind: ProjectSourceKind? = nil, depth: Int? = nil, existing: [ProjectSource] = [])
            -> Result<(source: ProjectSource, needsConfirmation: Bool), Refusal> {
            checks.checkSource(path, kind: kind, depth: depth, existing: existing)
        }
        let sources = [ProjectSource(path: "~/code"), ProjectSource(path: "~/cad", depth: 2), ProjectSource(path: "~/repo")]
        #expect(try source("~/code").get().source == ProjectSource(path: "~/code"))
        #expect(try source("~/cad", .folder, depth: 2).get().source == ProjectSource(path: "~/cad", depth: 2))
        // P1: a project (detected or asked for) is added only from inside a folder source.
        #expect(throws: Refusal.outsideSources) { try source("~/repo", depth: 2).get() }
        #expect(throws: Refusal.outsideSources) { try source("~/cad/followme").get() }
        #expect(try source("~/cad/followme", existing: sources).get().source == ProjectSource(path: "~/cad/followme", kind: .project))
        #expect(try source("~/code/app", existing: sources).get().source == ProjectSource(path: "~/code/app", kind: .project))
        #expect(try source("~/repo/src", .project, existing: sources).get().source.kind == .project)
        // Not the source itself, nor a sibling whose name starts like it.
        try tree.folder("code-old/x", git: true)
        #expect(throws: Refusal.duplicate) { try source("~/code", .project, existing: sources).get() }
        #expect(throws: Refusal.outsideSources) { try source("~/code-old/x", existing: sources).get() }
        // An explicit project counts as no source to add into.
        let onlyProject = [ProjectSource(path: "~/code", kind: .project)]
        #expect(throws: Refusal.outsideSources) { try source("~/code/app", existing: onlyProject).get() }
        // Inside a source through a linked parent is still inside.
        try tree.link("alias", to: tree.path + "/code")
        #expect(try source("~/alias/app", existing: sources).get().source.kind == .project)
        // A linked worktree is never a project.
        try tree.worktree("code/wt")
        #expect(throws: Refusal.worktree) { try source("~/code/wt", existing: sources).get() }
        #expect(throws: Refusal.alreadyProject) {
            try source("~/code/app", existing: sources + [ProjectSource(path: "~/code/app", kind: .project)]).get()
        }
        // Home: a folder only, and only once confirmed (even though it is a repository here).
        let home = try source("~").get()
        #expect(home.source == ProjectSource(path: "~") && home.needsConfirmation)
        #expect(throws: Refusal.homeAsProject) { try source("~", .project).get() }
        #expect(throws: Refusal.depth) { try source("~/code", depth: 0).get() }
        #expect(throws: Refusal.depth) { try source("~/code", depth: 3).get() }
        #expect(throws: Refusal.duplicate) { try source(tree.path + "/code", existing: [ProjectSource(path: "~/code")]).get() }
        let full = (0..<ProjectSourceLimits.maxSources).map { ProjectSource(path: "/s/\($0)") }
        #expect(throws: Refusal.tooMany) { try source("~/code", existing: full).get() }
        // Projects have their own limit: a full list of them leaves room for folders.
        let projects = (0..<ProjectSourceLimits.maxProjects).map { ProjectSource(path: "/p/\($0)", kind: .project) }
        #expect(throws: Refusal.tooManyProjects) { try source("~/code/app", existing: sources + projects).get() }
        #expect(try source("~/code", existing: full.dropLast() + projects).get().source.kind == .folder)
        #expect(throws: Refusal.missing) { try source("~/nothing").get() }
        for refusal in [Refusal.notAbsolute, .notPlain, .hidden, .wholeDisk, .system, .missing, .link, .notDirectory,
                        .notOwned, .network, .homeAsProject, .duplicate, .tooMany, .depth, .unconfirmedHome,
                        .outsideSources, .worktree, .alreadyProject, .tooManyProjects] {
            #expect(!refusal.message.isEmpty)
        }
    }

    /// PRJ1: Detect takes a folder without git for one project when it holds no repository
    /// within 2 levels, whatever depth is chosen, probed as a folder source would be.
    @Test func detectTakesAFolderWithNoRepositoryWithinTheDepthForOneProject() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("cad/followme/drawings")
        try tree.folder("cad/followme/exports")
        try tree.folder("cad/holder/sub/repo", git: true)
        try tree.folder("cad/direct/repo", git: true)
        try tree.folder("cad/direct/node_modules/pkg", git: true)
        try tree.folder("cad/tooled/node_modules/pkg", git: true)
        // `~/code/<org>/<repo>`: an organisation's folder is a folder of projects.
        try tree.folder("cad/org/team/repo", git: true)
        // A `.git` that is no marker fails closed, as in the scanner: never one project.
        try tree.folder("cad/linked-git")
        try tree.link("cad/linked-git/.git", to: tree.path + "/cad/direct/repo/.git")
        try tree.worktree("cad/wt", of: tree.path + "/cad/direct/repo")
        let checks = ProjectSourceGuard(home: tree.path)
        let sources = [ProjectSource(path: "~/cad")]
        func detected(_ path: String, depth: Int? = nil) throws -> ProjectSourceKind {
            try checks.checkSource(path, kind: nil, depth: depth, existing: sources).get().source.kind
        }
        for depth in [nil, 1, 2] {
            #expect(try detected("~/cad/followme", depth: depth) == .project)
            #expect(try detected("~/cad/direct", depth: depth) == .folder)
            // A repository inside a tool folder is not one a source would find.
            #expect(try detected("~/cad/tooled", depth: depth) == .project)
        }
        for depth in [nil, 1, 2] {
            #expect(try detected("~/cad/holder", depth: depth) == .folder)
            #expect(try detected("~/cad/org", depth: depth) == .folder)
            #expect(try detected("~/cad/linked-git", depth: depth) == .folder)
            // A linked worktree is still taken for a project, so the add says why it can't be.
            #expect(throws: Refusal.worktree) { try detected("~/cad/wt", depth: depth) }
        }
        #expect(try checks.checkSource("~/cad/org", kind: nil, depth: nil, existing: sources).get().source.depth == 1)
        // A folder that can't be looked through stays a folder of projects.
        let locked = try tree.folder("cad/locked")
        #expect(chmod(locked.path, 0) == 0)
        defer { _ = chmod(locked.path, 0o755) }
        #expect(try detected("~/cad/locked") == .folder)
        #expect(ProjectScanner(sources: []).holdsRepository(tree.root.appendingPathComponent("nowhere"), levels: 1) == nil)
        // Browsing still lists every visible folder.
        #expect(checks.browse("~/cad/direct").names == ["node_modules", "repo"])
    }

    @Test func browsingListsFolderNamesOnly() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        for name in ["b", "a", "Library", ".hidden", "A10", "A9"] {
            try tree.folder(name)
        }
        try tree.file("file")
        try tree.link("link", to: tree.path + "/a")
        try tree.folder("many")
        for index in 0...ProjectSourceLimits.maxListed {
            try tree.folder("many/d\(index)")
        }
        let checks = ProjectSourceGuard(home: tree.path)
        #expect(checks.browse("~") == DirectoryListing(path: "~", names: ["a", "A9", "A10", "b", "many"]))
        let many = checks.browse("~/many")
        #expect(many.names.count == ProjectSourceLimits.maxListed && many.truncated)
        #expect(checks.browse("~/.hidden") == DirectoryListing(path: "~/.hidden", names: [], refusal: Refusal.hidden.message))
        let locked = try tree.folder("locked")
        #expect(chmod(locked.path, 0) == 0)
        defer { _ = chmod(locked.path, 0o755) }
        #expect(checks.browse("~/locked").names.isEmpty)
        #expect(ProjectSourceGuard(home: "/nowhere", uid: 0).browse("/").refusal == Refusal.wholeDisk.message)
        #expect(ProjectSourceGuard.trimmed("/") == "/" && ProjectSourceGuard.trimmed(" /a// ") == "/a")
    }
}
