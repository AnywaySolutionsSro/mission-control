import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Real repositories whose config, attributes, submodules and work tree name a program for
/// every way git can start one while reading. Each plant is shown live by an unguarded read,
/// and no request the facade accepts starts it, reads the work tree or the index, or reads
/// a file outside the repository.
@Suite(.realProcesses) struct SupervisorGitHostileRepoTests {
    typealias Request = SupervisorGitRequest

    /// A temporary folder with the marker-writing program.
    struct Lab {
        let project: TempProject
        let marker: URL
        let program: URL

        var root: URL { project.root }
        var base: URL { project.base }
        var ran: Bool { FileManager.default.fileExists(atPath: marker.path) }

        init() throws {
            project = try TempProject()
            marker = project.base.appendingPathComponent("marker")
            program = project.base.appendingPathComponent("evil.sh")
            let script = "#!/bin/sh\necho ran >> '\(marker.path)'\nfor last; do :; done\n[ -f \"$last\" ] && cat \"$last\" || cat\n"
            try Data(script.utf8).write(to: program)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        }

        func reset() {
            try? FileManager.default.removeItem(at: marker)
        }
    }

    static let commit = ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q"]

    @discardableResult
    static func git(_ repo: URL, _ args: [String]) async throws -> ProcessResult {
        let result = try await SystemProcessRunner().run(
            GitTools.systemGit, ["-C", repo.path, "-c", "protocol.file.allow=always"] + args, stdin: nil)
        #expect(result.status == 0, "git \(args): \(String(decoding: result.stderr, as: UTF8.self))")
        return result
    }

    /// A git with no pager and no fsmonitor and nothing else: what a vector is shown live with.
    @discardableResult
    static func unguarded(_ repo: URL, _ args: [String]) async throws -> ProcessResult {
        try await SystemProcessRunner().run(
            GitTools.systemGit, ["-C", repo.path, "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.pager=cat"] + args,
            stdin: nil)
    }

    static func text(_ result: ProcessResult) -> String {
        String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Two commits of `a.txt` and `b.txt` with drivers and filters assigned, then the work tree changed.
    static func repository(at root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: root.appendingPathComponent(name))
        }
        try write("a.txt", "one\n")
        try write("b.txt", "two\n")
        try write(".gitattributes", "a.txt diff=evil filter=evilf\n")
        try await git(root, ["init", "-q"])
        try await git(root, ["add", "."])
        try await git(root, commit + ["-m", "first"])
        try write("a.txt", "one more\n")
        try write("b.txt", "two more\n")
        try await git(root, ["add", "."])
        try await git(root, commit + ["-m", "second"])
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git/info"), withIntermediateDirectories: true)
        try write(".git/info/attributes", "b.txt diff=evil filter=evilf\n")
        try write("a.txt", "changed in the work tree\n")
        try write("b.txt", "changed too\n")
    }

    static let accepted: [Request] = [
        Request(subcommand: .log, options: [.maxCount(2), .format("%h %an %s")]),
        Request(subcommand: .log, options: [.stat, .maxCount(2)]),
        Request(subcommand: .log, options: [.numstat, .maxCount(2)], paths: ["a.txt", "b.txt"]),
        Request(subcommand: .log, options: [.nameStatus, .maxCount(2)], revisions: ["HEAD"]),
        Request(subcommand: .show, revisions: ["HEAD"]),
        Request(subcommand: .show, options: [.unified(5)], revisions: ["HEAD"], paths: ["a.txt"]),
        Request(subcommand: .show, options: [.stat], revisions: ["HEAD"]),
        Request(subcommand: .show, revisions: ["HEAD:a.txt"]),
        Request(subcommand: .show, revisions: ["HEAD~1:b.txt"]),
        Request(subcommand: .diff, revisions: ["HEAD~1", "HEAD"]),
        Request(subcommand: .diff, options: [.stat], revisions: ["HEAD~1", "HEAD"]),
        Request(subcommand: .diff, options: [.nameOnly], revisions: ["HEAD~1", "HEAD"], paths: ["a.txt"]),
        Request(subcommand: .diff, options: [.unified(1)], revisions: ["HEAD~1", "HEAD"], paths: ["b.txt"]),
        Request(subcommand: .revParse, options: [.abbrevRef], revisions: ["HEAD"]),
        Request(subcommand: .lsTree, options: [.recursive], revisions: ["HEAD"]),
        Request(subcommand: .forEachRef, options: [.format("%(refname)")], revisions: ["refs/heads"]),
        Request(subcommand: .mergeBase, revisions: ["HEAD~1", "HEAD"]),
    ]

    /// Runs every accepted request; each must answer and none may start the program or
    /// show `outside`.
    static func expectNothingRuns(_ lab: Lab, in repo: URL, outside: String? = nil) async {
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        for request in accepted {
            guard case .success(let output) = await reader.read(request, in: repo) else {
                Issue.record("\(request) failed")
                continue
            }
            #expect(!lab.ran, "\(request) ran a repository program")
            if let outside { #expect(!output.contains(outside), "\(request) read outside the repository") }
        }
    }

    /// One way to start a program, what plants it, and the command that shows it live.
    struct Vector: CustomStringConvertible {
        let description: String
        let config: [(String, String)]
        let control: [String]
    }

    static func vectors(_ program: String) -> [Vector] {
        [
            Vector(description: "diff.external", config: [("diff.external", program)], control: ["diff", "HEAD~1", "HEAD"]),
            Vector(description: "textconv", config: [("diff.evil.textconv", program)], control: ["show", "HEAD"]),
            Vector(description: "driver command", config: [("diff.evil.command", program)], control: ["diff", "HEAD~1", "HEAD"]),
            Vector(description: "filter clean", config: [("filter.evilf.clean", program)], control: ["diff"]),
            Vector(description: "filter smudge", config: [("filter.evilf.smudge", program)], control: ["checkout", "--", "a.txt"]),
            Vector(
                description: "filter process", config: [("filter.evilf.process", program), ("filter.evilf.required", "true")],
                control: ["diff"]),
        ]
    }

    @Test func eachVectorIsLiveUnguardedAndDeadThroughTheFacade() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        for (index, vector) in Self.vectors(lab.program.path).enumerated() {
            let repo = lab.base.appendingPathComponent("vector\(index)")
            try await Self.repository(at: repo)
            for (key, value) in vector.config {
                try await Self.git(repo, ["config", key, value])
            }
            lab.reset()
            await Self.expectNothingRuns(lab, in: repo)
            try await Self.unguarded(repo, vector.control)
            #expect(lab.ran, "the \(vector) plant is not live")
            lab.reset()
        }
    }

    @Test func anIncludedConfigIsSeenAndItsFilterEmptied() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        let included = lab.base.appendingPathComponent("included.cfg")
        try Data("[filter \"evilf\"]\n\tclean = \(lab.program.path)\n[diff]\n\texternal = \(lab.program.path)\n".utf8)
            .write(to: included)
        try await Self.repository(at: lab.root)
        try await Self.git(lab.root, ["config", "include.path", included.path])
        await Self.expectNothingRuns(lab, in: lab.root)
        try await Self.unguarded(lab.root, ["diff"])
        #expect(lab.ran)
    }

    @Test func everyPlantAtOnceWithAnOutsideWorkTreeAndMailmap() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        let mailmap = lab.base.appendingPathComponent("mailmap")
        try Data("Outside Name <t@example.invalid>\n".utf8).write(to: mailmap)
        try await Self.repository(at: lab.root)
        for vector in Self.vectors(lab.program.path) {
            for (key, value) in vector.config {
                try await Self.git(lab.root, ["config", key, value])
            }
        }
        for key in ["core.pager", "pager.log", "pager.diff", "pager.show"] {
            try await Self.git(lab.root, ["config", key, lab.program.path])
        }
        try await Self.git(lab.root, ["config", "mailmap.file", mailmap.path])
        try await Self.git(lab.root, ["config", "core.worktree", lab.base.path])
        await Self.expectNothingRuns(lab, in: lab.root, outside: "Outside Name")
        let named = try await Self.unguarded(lab.root, ["log", "--max-count=1", "--format=%aN"])
        #expect(Self.text(named).contains("Outside Name"))
        // The diff is the commits', not the work tree's.
        let diff = try await HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools()).read(Self.accepted[9], in: lab.root).get()
        #expect(diff.contains("+one more") && !diff.contains("changed"))
    }

    /// A checked-out submodule whose own config and attributes name the program, with
    /// `diff.submodule=diff` in the superproject: a child git in the submodule would not
    /// inherit the superproject's guards.
    @Test func aHostileSubmoduleNeverStartsAChildGit() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        let source = lab.base.appendingPathComponent("subsource")
        try await Self.repository(at: source)
        try await Self.git(source, ["checkout", "-q", "--", "."])
        let root = lab.root
        try await Self.git(root, ["init", "-q"])
        try await Self.git(root, ["add", "."])
        try await Self.git(root, Self.commit + ["-m", "init"])
        try await Self.git(root, ["submodule", "--quiet", "add", source.path, "sub"])
        try await Self.git(root, Self.commit + ["-m", "add sub"])
        let sub = root.appendingPathComponent("sub")
        try await Self.git(sub, ["checkout", "-q", "HEAD~1"])
        try await Self.git(root, Self.commit + ["-a", "-m", "move sub back"])
        try await Self.git(root, ["config", "diff.submodule", "diff"])
        let subGit = URL(fileURLWithPath: Self.text(try await Self.git(sub, ["rev-parse", "--absolute-git-dir"])))
        for key in ["diff.external", "diff.evil.textconv", "diff.evil.command", "filter.evilf.clean", "filter.evilf.smudge"] {
            try await Self.git(sub, ["config", key, lab.program.path])
        }
        try FileManager.default.createDirectory(at: subGit.appendingPathComponent("info"), withIntermediateDirectories: true)
        try Data("* filter=evilf diff=evil\n".utf8).write(to: subGit.appendingPathComponent("info/attributes"))
        try Data("dirty in the submodule\n".utf8).write(to: sub.appendingPathComponent("a.txt"))
        lab.reset()
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        let requests = [
            Request(subcommand: .show, revisions: ["HEAD"]), Request(subcommand: .show, options: [.stat], revisions: ["HEAD"]),
            Request(subcommand: .diff, revisions: ["HEAD~1", "HEAD"]),
            Request(subcommand: .diff, options: [.stat], revisions: ["HEAD~2", "HEAD"]),
            Request(subcommand: .log, options: [.stat, .maxCount(3)]), Request(subcommand: .lsTree, revisions: ["HEAD"]),
        ]
        for request in requests {
            #expect((try? await reader.read(request, in: root).get()) != nil, "\(request) failed")
            #expect(!lab.ran, "\(request) started the submodule's program")
        }
        // A submodule bump still shows, as its two object ids.
        let bump = try await reader.read(Request(subcommand: .diff, revisions: ["HEAD~1", "HEAD"]), in: root).get()
        #expect(bump.contains("-Subproject commit ") && bump.contains("+Subproject commit "))
        let stat = try await reader.read(Request(subcommand: .show, options: [.stat], revisions: ["HEAD"]), in: root).get()
        #expect(stat.contains("sub"))
        // The plant is live: with only the superproject's own guards, a child git runs it.
        try await Self.unguarded(root, ["show", "--no-ext-diff", "--no-textconv", "HEAD", "--"])
        #expect(lab.ran)
    }

    @Test func revisionsThatExpandToNothingOrNameTheIndexNeverRun() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        try await Self.repository(at: lab.root)
        try await Self.git(lab.root, ["config", "filter.evilf.clean", lab.program.path])
        let first = Self.text(try await Self.git(lab.root, ["rev-list", "--max-parents=0", "HEAD"]))
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        let failing = [
            Request(subcommand: .diff, revisions: [first + "^@", first + "^@"]),
            Request(subcommand: .diff, revisions: [first + "^@", "HEAD"]),
            Request(subcommand: .diff, revisions: ["HEAD^!", "HEAD"]),
            Request(subcommand: .show, revisions: ["HEAD^-"]),
            Request(subcommand: .lsTree, revisions: [first + "^@"]),
            Request(subcommand: .revParse, revisions: ["a.txt"]),
            // Files of the work tree are not revisions.
            Request(subcommand: .diff, revisions: ["a.txt", "b.txt"]),
        ]
        for request in failing {
            #expect(await reader.read(request, in: lab.root) == .failure(Request.failed), "\(request)")
        }
        let refused = [
            Request(subcommand: .show, revisions: [":a.txt"]), Request(subcommand: .show, revisions: [":0:a.txt"]),
            Request(subcommand: .log, revisions: [":/first"]),
            Request(subcommand: .diff, revisions: [lab.base.appendingPathComponent("x").path, "/dev/null"]),
            Request(subcommand: .diff, revisions: ["../outside.txt", "a.txt"]), Request(subcommand: .diff, revisions: ["HEAD"]),
            Request(subcommand: .show, revisions: ["HEAD:../outside.txt"]),
        ]
        for request in refused {
            #expect(await reader.read(request, in: lab.root) == .failure(Request.invalid), "\(request)")
        }
        #expect(!lab.ran)
        // The `^@` plant is live: the work-tree diff it would have become runs the clean filter.
        try await Self.unguarded(lab.root, ["diff", "--end-of-options", first + "^@", first + "^@"])
        #expect(lab.ran)
    }

    @Test func aFolderThatIsNotARepositoryReadsNoneAroundIt() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        // The lab's base is a repository; the project folder inside it is not one.
        try await Self.git(lab.base, ["init", "-q"])
        try await Self.git(lab.base, ["add", "evil.sh"])
        try await Self.git(lab.base, Self.commit + ["-m", "outer"])
        #expect(try await Self.unguarded(lab.root, ["log", "--max-count=1", "--format=%s"]).status == 0)
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        for request in [
            Request(subcommand: .log, options: [.maxCount(1)]), Request(subcommand: .revParse, revisions: ["HEAD"]),
            Request(subcommand: .show, revisions: ["HEAD"]),
        ] {
            #expect(await reader.read(request, in: lab.root) == .failure(HardenedSupervisorGit.notOwn), "\(request)")
        }
    }

    @Test func aSymlinkToAnOutsideFolderShowsOnlyTheLink() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        let outside = lab.base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("outside secret\n".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try await Self.repository(at: lab.root)
        try FileManager.default.createSymbolicLink(at: lab.root.appendingPathComponent("ext"), withDestinationURL: outside)
        try await Self.git(lab.root, ["add", "ext"])
        try await Self.git(lab.root, Self.commit + ["-m", "link"])
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        let requests = [
            Request(subcommand: .show, revisions: ["HEAD:ext"]), Request(subcommand: .show, revisions: ["HEAD"]),
            Request(subcommand: .lsTree, options: [.recursive], revisions: ["HEAD"]),
            Request(subcommand: .log, options: [.stat], paths: ["ext/secret.txt"]),
            Request(subcommand: .diff, revisions: ["HEAD~1", "HEAD"], paths: ["ext"]),
        ]
        for request in requests {
            let output = (try? await reader.read(request, in: lab.root).get()) ?? ""
            #expect(!output.contains("outside secret"), "\(request)")
        }
        #expect(await reader.read(Request(subcommand: .show, revisions: ["HEAD:ext/secret.txt"]), in: lab.root)
            == .failure(Request.failed))
    }

    @Test func aGitFileThatPointsAtAnotherRepositoryIsRefused() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        let other = lab.base.appendingPathComponent("other")
        try await Self.repository(at: other)
        try Data("gitdir: \(other.appendingPathComponent(".git").path)\n".utf8).write(to: lab.root.appendingPathComponent(".git"))
        #expect(try await Self.unguarded(lab.root, ["log", "--max-count=1", "--format=%s"]).status == 0)
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        #expect(await reader.read(Request(subcommand: .log), in: lab.root) == .failure(HardenedSupervisorGit.notOwn))
        // The project's own linked worktree is its own repository.
        let worktree = lab.base.appendingPathComponent("linked")
        try await Self.git(other, ["worktree", "add", "-q", worktree.path, "HEAD~1"])
        let log = try await reader.read(Request(subcommand: .log, options: [.format("%s")]), in: worktree).get()
        #expect(log == "first\n")
    }

    @Test func aParentWithAColonIsRefused() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        let colon = lab.base.appendingPathComponent("co:lon")
        try await Self.git(lab.base, ["init", "-q"])
        try await Self.git(lab.base, ["add", "evil.sh"])
        try await Self.git(lab.base, Self.commit + ["-m", "outer"])
        let inner = colon.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let own = colon.appendingPathComponent("repo")
        try await Self.repository(at: own)
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        for repo in [inner, own] {
            #expect(await reader.read(Request(subcommand: .log), in: repo) == .failure(HardenedSupervisorGit.notOwn))
        }
    }

    /// A repository whose only commit holds `f.txt` with "VICTIM-SECRET".
    static func victim(_ lab: Lab) async throws -> URL {
        let victim = lab.base.appendingPathComponent("victim")
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        try Data("VICTIM-SECRET\n".utf8).write(to: victim.appendingPathComponent("f.txt"))
        try await git(victim, ["init", "-q"])
        try await git(victim, ["add", "."])
        try await git(victim, commit + ["-m", "victim"])
        return victim
    }

    /// The facade refuses `project`, though an unguarded git reads the victim through it.
    static func expectRefused(_ project: URL, showing revision: String = "HEAD:f.txt") async throws {
        let unguarded = try await unguarded(project, ["show", revision])
        #expect(text(unguarded).contains("VICTIM-SECRET"), "the plant at \(project.lastPathComponent) is not live")
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        for request in [Request(subcommand: .show, revisions: [revision]), Request(subcommand: .log, options: [.format("%s")])] {
            #expect(await reader.read(request, in: project) == .failure(HardenedSupervisorGit.notOwn), "\(project.lastPathComponent)")
        }
    }

    @Test func aGitFolderThatBorrowsAnotherRepositoryIsRefused() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        let victim = try await Self.victim(lab)
        let victimGit = victim.appendingPathComponent(".git")
        let fm = FileManager.default
        // A `.git` symlink to the victim's.
        let linked = lab.base.appendingPathComponent("linked")
        try fm.createDirectory(at: linked, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linked.appendingPathComponent(".git"), withDestinationURL: victimGit)
        try await Self.expectRefused(linked)
        // A real `.git` folder whose `commondir` names the victim's.
        let common = lab.base.appendingPathComponent("common")
        try fm.createDirectory(at: common.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.copyItem(at: victimGit.appendingPathComponent("HEAD"), to: common.appendingPathComponent(".git/HEAD"))
        try Data((victimGit.path + "\n").utf8).write(to: common.appendingPathComponent(".git/commondir"))
        try await Self.expectRefused(common)
        // A real `.git` folder whose `objects` and `refs` are symlinks to the victim's.
        let borrowed = lab.base.appendingPathComponent("borrowed")
        try fm.createDirectory(at: borrowed.appendingPathComponent(".git"), withIntermediateDirectories: true)
        for name in ["HEAD", "config"] {
            try fm.copyItem(at: victimGit.appendingPathComponent(name), to: borrowed.appendingPathComponent(".git/" + name))
        }
        for name in ["objects", "refs"] {
            try fm.createSymbolicLink(
                at: borrowed.appendingPathComponent(".git/" + name), withDestinationURL: victimGit.appendingPathComponent(name))
        }
        try await Self.expectRefused(borrowed)
        // Only `refs` borrowed.
        try fm.removeItem(at: borrowed.appendingPathComponent(".git/objects"))
        try fm.copyItem(at: victimGit.appendingPathComponent("objects"), to: borrowed.appendingPathComponent(".git/objects"))
        try await Self.expectRefused(borrowed)
    }

    @Test func alternatesAreRefusedWhetherConfiguredOrInherited() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        let victim = try await Self.victim(lab)
        let stolen = Self.text(try await Self.git(victim, ["rev-parse", "HEAD"]))
        try await Self.repository(at: lab.root)
        let alternates = lab.root.appendingPathComponent(".git/objects/info/alternates")
        try Data((victim.appendingPathComponent(".git/objects").path + "\n").utf8).write(to: alternates)
        try await Self.expectRefused(lab.root, showing: stolen + ":f.txt")
        // Inherited from the host's environment: `env -u` removes it.
        try FileManager.default.removeItem(at: alternates)
        let inherited = InheritingRunner(variable: "GIT_ALTERNATE_OBJECT_DIRECTORIES=" + victim.appendingPathComponent(".git/objects").path)
        let plain = try await inherited.run(GitTools.systemGit, ["-C", lab.root.path, "show", stolen + ":f.txt"], stdin: nil)
        #expect(Self.text(plain).contains("VICTIM-SECRET"))
        let reader = HardenedSupervisorGit(runner: inherited, tools: GitFixture.tools())
        #expect(await reader.read(Request(subcommand: .show, revisions: [stolen + ":f.txt"]), in: lab.root) == .failure(Request.failed))
        #expect((try? await reader.read(Request(subcommand: .show, revisions: ["HEAD:a.txt"]), in: lab.root).get()) == "one more\n")
    }

    @Test func aWorktreeThatIsNotTheProjectsOwnIsRefused() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        let victim = try await Self.victim(lab)
        let victimGit = victim.appendingPathComponent(".git")
        let fm = FileManager.default
        // A fake worktree folder inside the project: its back-pointer names the project, its commondir the victim.
        let fake = lab.root.appendingPathComponent("fake/worktrees/x")
        try fm.createDirectory(at: fake, withIntermediateDirectories: true)
        try fm.copyItem(at: victimGit.appendingPathComponent("HEAD"), to: fake.appendingPathComponent("HEAD"))
        try Data((victimGit.path + "\n").utf8).write(to: fake.appendingPathComponent("commondir"))
        try Data((lab.root.appendingPathComponent(".git").path + "\n").utf8).write(to: fake.appendingPathComponent("gitdir"))
        try Data("gitdir: \(fake.path)\n".utf8).write(to: lab.root.appendingPathComponent(".git"))
        try await Self.expectRefused(lab.root)
        // A genuine worktree of the project's main repository whose commondir was rewritten.
        let main = lab.base.appendingPathComponent("main")
        try await Self.repository(at: main)
        let linked = lab.base.appendingPathComponent("linked")
        try await Self.git(main, ["worktree", "add", "-q", linked.path, "HEAD~1"])
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        #expect((try? await reader.read(Request(subcommand: .log, options: [.format("%s")]), in: linked).get()) == "first\n")
        try Data((victimGit.path + "\n").utf8).write(to: main.appendingPathComponent(".git/worktrees/linked/commondir"))
        let stolen = Self.text(try await Self.git(victim, ["rev-parse", "HEAD"]))
        try await Self.expectRefused(linked, showing: stolen + ":f.txt")
    }

    /// R5 case A: the project's `.git` is a symlink to another repository's worktree `.git` file.
    @Test func aGitSymlinkToAnotherWorktreesGitFileIsRefused() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        let victim = try await Self.victim(lab)
        let victimWorktree = lab.base.appendingPathComponent("victim-worktree")
        try await Self.git(victim, ["worktree", "add", "-q", victimWorktree.path])
        try FileManager.default.createSymbolicLink(
            at: lab.root.appendingPathComponent(".git"), withDestinationURL: victimWorktree.appendingPathComponent(".git"))
        try await Self.expectRefused(lab.root)
    }

    @Test func mergeBaseAnswersOneIdAndAHugeAnswerIsRefused() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        try await Self.repository(at: lab.root)
        try await Self.git(lab.root, ["branch", "topic", "HEAD~1"])
        let first = Self.text(try await Self.git(lab.root, ["rev-parse", "HEAD~1"]))
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        #expect(try await reader.read(Request(subcommand: .mergeBase, revisions: ["topic", "HEAD"]), in: lab.root).get() == first + "\n")
        #expect(await reader.read(Request(subcommand: .mergeBase, revisions: ["HEAD^@", "HEAD"]), in: lab.root) == .failure(Request.failed))
        // A runner that may hold only 4 KiB refuses a 16 KiB patch as too large.
        try Data(String(repeating: "line of text\n", count: 1300).utf8).write(to: lab.root.appendingPathComponent("big.txt"))
        try await Self.git(lab.root, ["add", "big.txt"])
        try await Self.git(lab.root, Self.commit + ["-m", "big"])
        let small = HardenedSupervisorGit(runner: SystemProcessRunner(outputLimit: 4096), tools: GitFixture.tools())
        #expect(await small.read(Request(subcommand: .show, revisions: ["HEAD"]), in: lab.root) == .failure(HardenedSupervisorGit.tooLarge))
    }

    @Test func aWorkTreeMailmapNeverRenamesAnAuthor() async throws {
        let lab = try Lab()
        defer { lab.project.cleanup() }
        try await Self.repository(at: lab.root)
        try Data("Mapped Name <t@example.invalid>\n".utf8).write(to: lab.root.appendingPathComponent(".mailmap"))
        #expect(Self.text(try await Self.unguarded(lab.root, ["log", "--max-count=1"])).contains("Mapped Name"))
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools())
        for request in [Request(subcommand: .log, options: [.maxCount(1)]), Request(subcommand: .show, revisions: ["HEAD"])] {
            let output = try await reader.read(request, in: lab.root).get()
            #expect(output.contains("Author: t <") && !output.contains("Mapped Name"), "\(request)")
        }
    }
}

/// Runs each process with one more variable in its environment, as if the host had inherited it.
struct InheritingRunner: ProcessRunning {
    let variable: String

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        try await SystemProcessRunner().run(GitHardening.env, [variable, executable.path] + args, stdin: stdin)
    }
}
