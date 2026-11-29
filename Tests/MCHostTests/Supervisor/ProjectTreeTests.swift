import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A temporary project with nothing in it, and what reads it.
struct NavProject {
    let project: TempProject
    let files: ProjectFiles

    init(
        name: String = "demo", mountFlags: @escaping @Sendable (String) -> UInt32? = PathGuard.mountFlags,
        resolveLinks: @escaping @Sendable (String) -> String? = ProjectFiles.realPath,
        descriptorFlags: @escaping @Sendable (Int32) -> UInt32? = ProjectFiles.mountFlags(ofDescriptor:)
    ) throws {
        project = try TempProject(name: name)
        try FileManager.default.removeItem(at: project.root.appendingPathComponent("README.md"))
        try FileManager.default.removeItem(at: project.root.appendingPathComponent("src"))
        files = try #require(ProjectFiles(
            root: project.root, mountFlags: mountFlags, resolveLinks: resolveLinks, descriptorFlags: descriptorFlags))
    }

    var root: String { project.root.path }

    func write(_ path: String, _ text: String = "x") throws {
        try project.write(path, text)
    }

    func link(_ name: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: root + "/" + name, withDestinationPath: target)
    }

    /// A folder beside the project, holding one file with `text`.
    func outside(_ text: String = "needle outside\n") throws -> String {
        let folder = project.base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appendingPathComponent("login-secret.txt"))
        return folder.path
    }

    func cleanup() {
        project.cleanup()
    }
}

/// `project_tree`: the shape of a project in one bounded call.
@Suite struct ProjectTreeTests {
    @Test func theTreeIsIndentedBoundedAndSkipsSecretsLinksAndBuildFolders() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("a/b.txt")
        try nav.write("a/c/d.txt")
        try nav.write(".env", "TOKEN=1")
        try nav.write(".git/config", "[remote]")
        try nav.link("link", to: "/etc")
        try nav.link("out", to: try nav.outside())
        try nav.write("node_modules/x")
        #expect(try nav.files.tree(".", depth: 2).get() == "a/\n  b.txt\n  c/ (1)")
        #expect(try nav.files.tree(".", depth: nil).get() == "a/\n  b.txt\n  c/ (1)")
        #expect(try nav.files.tree(".", depth: 1).get() == "a/ (2)")
        #expect(try nav.files.tree(".", depth: 3).get() == "a/\n  b.txt\n  c/\n    d.txt")
        #expect(try nav.files.tree("a/c", depth: 1).get() == "d.txt")
        #expect(try nav.files.tree(nav.root + "/a", depth: 1).get() == "b.txt\nc/ (1)")
        try FileManager.default.createDirectory(atPath: nav.root + "/a/c/none", withIntermediateDirectories: true)
        #expect(try nav.files.tree("a/c/none", depth: 1).get() == ProjectFiles.emptyTree)
        #expect(try nav.files.tree("a/c", depth: 1).get() == "d.txt\nnone/ (0)")
    }

    @Test func depthIsClampedToThreeAndEntriesTo400() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("n/1/2/3/4.txt")
        #expect(try nav.files.tree("n", depth: 9).get() == "1/\n  2/\n    3/ (1)")
        for depth in [0, -3, Int.min] {
            #expect(try nav.files.tree("n", depth: depth).get() == "1/ (1)")
        }
        #expect(try nav.files.tree("n", depth: Int.max).get() == "1/\n  2/\n    3/ (1)")
        for index in 0..<423 {
            try nav.write(String(format: "many/f%03d", index))
        }
        let lines = try nav.files.tree("many", depth: 1).get().split(separator: "\n")
        #expect(lines.count == ProjectFiles.maxTreeEntries + 1)
        #expect(lines.first == "f000")
        #expect(lines[399] == "f399")
        #expect(lines.last == "# … 23 more")
    }

    @Test func entriesPastTheCapAreCountedInOpenedFoldersToo() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        for index in 0..<300 {
            try nav.write(String(format: "wide/x/f%03d", index))
        }
        for index in 0..<200 {
            try nav.write(String(format: "wide/y/f%03d", index))
        }
        try nav.write("wide/y/z/deep.txt")
        // x/ and its 300 files, y/ and 98 of its entries are shown; 102 files and z/ are not.
        let lines = try nav.files.tree("wide", depth: 2).get().split(separator: "\n")
        #expect(lines.count == 401)
        #expect(lines[0] == "x/")
        #expect(lines[301] == "y/")
        #expect(lines[399] == "  f097")
        #expect(lines.last == "# … 103 more")
    }

    @Test func aTreeOutsideTheRootIsRefused() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("a/b.txt")
        try nav.write(".git/config")
        try nav.write("secrets/x.txt")
        try nav.link("out", to: try nav.outside())
        #expect(nav.files.tree("../..", depth: 1) == .failure(.outside))
        #expect(nav.files.tree("/etc", depth: 1) == .failure(.outside))
        #expect(nav.files.tree("out", depth: 1) == .failure(.outside))
        #expect(nav.files.tree("a/../../outside", depth: 1) == .failure(.outside))
        #expect(nav.files.tree(".git", depth: 1) == .failure(.sensitive))
        #expect(nav.files.tree("secrets", depth: 1) == .failure(.sensitive))
        #expect(nav.files.tree("a/b.txt", depth: 1) == .failure(.notADirectory))
        #expect(nav.files.tree("missing", depth: 1) == .failure(.notFound))
        #expect(nav.files.tree("", depth: 1) == .failure(.invalid("bad path")))
        #expect(nav.files.tree("~", depth: 1) == .failure(.invalid("bad path")))
        #expect(nav.files.tree(String(repeating: "a", count: ProjectFiles.maxPathBytes + 1), depth: 1) == .failure(.invalid("bad path")))
    }

    @Test func namesWithHiddenCharactersAreShownAsOneCleanLineEach() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("evil\nname: x.txt")
        try nav.write("\u{202E}txt.exe")
        try nav.write("a\u{200B}b")
        try nav.write("\u{1B}[31mred")
        try nav.write("\u{01}\u{02}")
        try nav.write("tab\there")
        // A file named like a note of the tool is shown as a path, so it cannot pass for one.
        try nav.write("# … 99 more")
        try nav.write("\u{200B}#hidden-start")
        let tree = try nav.files.tree(".", depth: 1).get()
        #expect(Set(tree.split(separator: "\n").map(String.init))
            == ["evil name: x.txt", "txt.exe", "ab", "[31mred", "?", "tab here", "./# … 99 more", "./#hidden-start"])
        #expect(tree.split(separator: "\n").count == 8)
        #expect(try nav.files.findFiles("99", in: nil).get() == "./# … 99 more")
        #expect(ProjectFiles.treeMore(99) == "# … 99 more" && ProjectFiles.treeStopped.hasPrefix("# "))
        #expect(!SupervisorText.hasHiddenScalars(tree))
        // A name is cut to 200 bytes, and the cut is marked.
        try nav.write("long/" + String(repeating: "é", count: 120))
        let long = try nav.files.tree("long", depth: 1).get()
        #expect(long.utf8.count <= ProjectFiles.maxShownNameBytes && long.hasSuffix("…"))
    }

    @Test func pipesLockedFoldersAndOtherKindsAreNeverOpened() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("a.txt")
        try nav.write("locked/inside.txt")
        #expect(mkfifo(nav.root + "/pipe", 0o600) == 0)
        chmod(nav.root + "/locked", 0)
        defer { chmod(nav.root + "/locked", 0o700) }
        // A pipe would block a plain open for ever; it is never listed, opened or read.
        #expect(try nav.files.tree(".", depth: 2).get() == "a.txt\nlocked/")
        #expect(try nav.files.tree(".", depth: 1).get() == "a.txt\nlocked/ (0)")
        #expect(nav.files.tree("locked", depth: 1) == .failure(.notADirectory))
        #expect(nav.files.tree("pipe", depth: 1) == .failure(.notADirectory))
        #expect(try nav.files.findFiles("i", in: nil).get() == ProjectFiles.noFilesFound)
        #expect(nav.files.search("x", in: nil, maxBytes: 1 << 20, maxMatches: 50).matches == ["a.txt:1: x"])
        #expect(nav.files.search("x", in: "pipe", maxBytes: 1 << 20, maxMatches: 50) == SearchResult([], 0, false))
    }

    @Test func theOutputAndTheScanAreBounded() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        for index in 0..<10 {
            try nav.write("d/f\(index)")
        }
        // The root costs one entry; four more are read in d/ before the scan stops.
        #expect(try nav.files.tree(".", depth: 1, scanning: 5).get() == "d/ (4+)\n" + ProjectFiles.treeStopped)
        let cut = try nav.files.tree("d", depth: 1, scanning: 4).get().split(separator: "\n")
        #expect(cut.count == 5 && cut.last.map(String.init) == ProjectFiles.treeStopped)
        #expect(try nav.files.tree("d", depth: 1, scanning: 10).get().split(separator: "\n").count == 10)
        for index in 0..<300 {
            try nav.write("big/" + String(repeating: "n", count: 150) + String(format: "%03d", index))
        }
        let big = try nav.files.tree("big", depth: 1).get()
        #expect(big.utf8.count <= ProjectFiles.maxTreeBytes)
        #expect(big.utf8.count > ProjectFiles.maxTreeBytes - 200)
        #expect(big.hasSuffix("…"))
    }

    @Test func aFolderOnAnotherMachineIsNotReadAndTheOutputSaysSo() throws {
        // The volume is asked of the open folder itself (`fstatfs`), never of a path.
        let nav = try NavProject(descriptorFlags: { descriptor in
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            _ = fcntl(descriptor, F_GETPATH, &buffer)
            return String(cString: buffer).hasSuffix("/remote") ? 0 : UInt32(MNT_LOCAL)
        })
        defer { nav.cleanup() }
        try nav.write("local/needle.txt", "needle\n")
        try nav.write("remote/needle.txt", "needle\n")
        #expect(try nav.files.tree(".", depth: 2).get() == "local/\n  needle.txt\nremote/\n" + ProjectFiles.treeStopped)
        // Only the folder that was skipped has a "+": a count made after it is still exact.
        try nav.write("z-after/one.txt")
        #expect(try nav.files.tree(".", depth: 1).get() == "local/ (1)\nremote/ (0+)\nz-after/ (1)\n" + ProjectFiles.treeStopped)
        try FileManager.default.removeItem(atPath: nav.root + "/z-after")
        #expect(try nav.files.findFiles("needle", in: nil).get() == "local/needle.txt\n" + ProjectFiles.findStopped)
        #expect(nav.files.search("needle", in: nil, maxBytes: 1 << 20, maxMatches: 50) == SearchResult(["local/needle.txt:1: needle"], 7, true))
        #expect(nav.files.tree("remote", depth: 1) == .failure(.network))
        #expect(nav.files.findFiles("needle", in: "remote") == .failure(.network))
        #expect(nav.files.search("needle", in: "remote/needle.txt", maxBytes: 1 << 20, maxMatches: 50) == SearchResult(["remote/needle.txt:1: needle"], 7, false))
        // The real answer for a temporary folder: local. A closed descriptor cannot be asked.
        let root = nav.files.openBelowRoot(nav.root)
        #expect(withExtendedLifetime(root) { PathGuard.isLocal(flags: ProjectFiles.mountFlags(ofDescriptor: root.descriptor)) })
        #expect(ProjectFiles.mountFlags(ofDescriptor: -1) == nil)
    }

    /// A folder that may be passed through but not listed (mode 0311) still leads to what is inside.
    @Test func aFolderThatCanOnlyBePassedThroughStillLeadsInside() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("pass/in/x.txt", "inside\n")
        chmod(nav.root + "/pass", 0o311)
        defer { chmod(nav.root + "/pass", 0o700) }
        #expect(try nav.files.readFile("pass/in/x.txt", offset: nil, limit: nil).get() == "     1\tinside\n     2\t")
        #expect(try nav.files.tree("pass/in", depth: 1).get() == "x.txt")
        #expect(try nav.files.findFiles("x", in: "pass/in").get() == "pass/in/x.txt")
        #expect(nav.files.tree("pass", depth: 1) == .failure(.notADirectory))
        #expect(try nav.files.tree(".", depth: 2).get() == "pass/")
    }

    /// The path is checked, then a link is put in its place: what `realpath` said no longer holds.
    @Test(arguments: ["sub", "sub/inner"])
    func aLinkSwappedInAfterTheCheckIsNotFollowed(_ path: String) throws {
        let swap = SwapOnResolve()
        let nav = try NavProject(resolveLinks: { swap.resolve($0) })
        defer { nav.cleanup() }
        try nav.write("sub/inner/login.txt", "needle\n")
        let outside = try nav.outside()
        try FileManager.default.createDirectory(atPath: outside + "/inner", withIntermediateDirectories: true)
        try Data("needle\n".utf8).write(to: URL(fileURLWithPath: outside + "/inner/login-out.txt"))
        swap.arm(replacing: nav.root + "/sub", with: outside)
        #expect(nav.files.tree(path, depth: 2) == .failure(.notADirectory))
        #expect(swap.swaps == 1)
        // Now the link is there for good: refused by name, before anything is opened.
        #expect(nav.files.tree(path, depth: 2) == .failure(.outside))
        swap.restore(nav.root + "/sub", holding: "inner/login.txt")
        swap.arm(replacing: nav.root + "/sub", with: outside)
        #expect(try nav.files.findFiles("login", in: path).get() == ProjectFiles.noFilesFound)
        swap.restore(nav.root + "/sub", holding: "inner/login.txt")
        swap.arm(replacing: nav.root + "/sub", with: outside)
        #expect(nav.files.search("needle", in: path, maxBytes: 1 << 20, maxMatches: 50) == SearchResult([], 0, false))
        #expect(swap.swaps == 3)
    }

    /// `read_file` and `read_project_file`: a folder in the middle of the path, or the file
    /// itself, becomes a link out after the check.
    @Test(arguments: ["sub", "sub/inner", "sub/inner/login.txt"])
    func aReadDoesNotFollowALinkSwappedInAfterTheCheck(_ swapped: String) throws {
        let swap = SwapOnResolve()
        let nav = try NavProject(resolveLinks: { swap.resolve($0) })
        defer { nav.cleanup() }
        try nav.write("sub/inner/login.txt", "needle\n")
        let outside = try nav.outside()
        try FileManager.default.createDirectory(atPath: outside + "/inner", withIntermediateDirectories: true)
        try Data("outside secret\n".utf8).write(to: URL(fileURLWithPath: outside + "/inner/login.txt"))
        #expect(try nav.files.readFile("sub/inner/login.txt", offset: nil, limit: nil).get() == "     1\tneedle\n     2\t")
        let target = ["sub": outside, "sub/inner": outside + "/inner", "sub/inner/login.txt": outside + "/inner/login.txt"][swapped]
        swap.arm(replacing: nav.root + "/" + swapped, with: try #require(target))
        #expect(nav.files.readFile("sub/inner/login.txt", offset: nil, limit: nil) == .failure(.notFound))
        #expect(swap.swaps == 1)
        // A folder, a pipe and a locked file are not files to read.
        #expect(nav.files.readFile(".", offset: nil, limit: nil) == .failure(.notAFile))
        #expect(mkfifo(nav.root + "/pipe", 0o600) == 0)
        #expect(nav.files.readFile("pipe", offset: nil, limit: nil) == .failure(.notAFile))
        try nav.write("locked.txt")
        chmod(nav.root + "/locked.txt", 0)
        #expect(nav.files.readFile("locked.txt", offset: nil, limit: nil) == .failure(.notFound))
    }
}

/// A bounded search's result, comparable.
struct SearchResult: Equatable {
    let matches: [String]
    let bytesRead: Int
    let stopped: Bool

    init(_ matches: [String], _ bytesRead: Int, _ stopped: Bool) {
        self.matches = matches
        self.bytesRead = bytesRead
        self.stopped = stopped
    }
}

func == (found: (matches: [String], bytesRead: Int, stopped: Bool), expected: SearchResult) -> Bool {
    SearchResult(found.matches, found.bytesRead, found.stopped) == expected
}

/// A `realpath` that, once armed, answers and then swaps a folder for a link to another one:
/// the race between checking a path and opening it, made certain.
final class SwapOnResolve: Sendable {
    private struct State {
        var pending: (folder: String, target: String)?
        var swaps = 0
    }

    private let state = Mutex(State())

    var swaps: Int { state.withLock { $0.swaps } }

    func arm(replacing folder: String, with target: String) {
        state.withLock { $0.pending = (folder, target) }
    }

    func resolve(_ path: String) -> String? {
        let resolved = ProjectFiles.realPath(path)
        let pending: (folder: String, target: String)? = state.withLock { state in
            defer { state.pending = nil }
            if state.pending != nil { state.swaps += 1 }
            return state.pending
        }
        if let pending {
            try? FileManager.default.removeItem(atPath: pending.folder)
            try? FileManager.default.createSymbolicLink(atPath: pending.folder, withDestinationPath: pending.target)
        }
        return resolved
    }

    /// Puts a real folder back where the link is.
    func restore(_ folder: String, holding file: String) {
        try? FileManager.default.removeItem(atPath: folder)
        let url = URL(fileURLWithPath: folder + "/" + file)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("needle\n".utf8).write(to: url)
    }
}
