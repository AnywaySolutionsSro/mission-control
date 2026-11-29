import Foundation
import Testing
@testable import MCHost

/// GH1: the one hardened way the host starts git, piece by piece.
struct HardenedGitTests {
    static let git = URL(fileURLWithPath: "/usr/bin/git")

    func hardened(_ respond: @escaping @Sendable ([String]) throws -> ProcessResult) -> (HardenedGit, RecordingRunner) {
        let runner = RecordingRunner(respond: respond)
        return (HardenedGit(runner: runner, git: Self.git), runner)
    }

    func refusal(_ command: [String]) -> String? {
        do {
            _ = try GitHardening.shaped(command)
            return nil
        } catch .refused(let why) {
            return why
        } catch {
            return "\(error)"
        }
    }

    // MARK: - No other way to start git

    /// Every Swift file under Sources/, with its path relative to it.
    static func sources() throws -> [(path: String, text: String)] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        return try files.filter { $0.pathExtension == "swift" }.map {
            (String($0.path.dropFirst(root.path.count + 1)), try String(contentsOf: $0, encoding: .utf8))
        }
    }

    @Test func onlyHardenedGitStartsGit() throws {
        let sources = try Self.sources()
        #expect(sources.count > 100)
        func files(_ pattern: String) throws -> Set<String> {
            let regex = try Regex(pattern)
            return Set(sources.filter { $0.text.contains(regex) }.map(\.path))
        }
        // The executable is named in one place, and one file builds its argument vector.
        #expect(try files(#""[^"\s]*/bin/git""#) == ["MCHost/Git/GitTools.swift"])
        #expect(try files(#"GitHardening\.(arguments|toolPrefix|env)\b"#) == ["MCHost/Git/HardenedGit.swift"])
        #expect(try files(#"GitHardening\.(options|configuration|prefix)\b"#).isEmpty)
        // Nobody else hands a git executable, or a literal "git", to a process runner.
        #expect(try files(#"\.run\(\s*[^,\n]*\b[gG]it\b[^,\n]*,"#).subtracting(["MCHost/Git/HardenedGit.swift"]).isEmpty)
        #expect(try files(#"(arguments|args)\s*[:=]\s*\[\s*"git""#).isEmpty)
        // The ones that do run git all hold a HardenedGit (directly, or through GitRunner).
        let callers = try files(#"\bHardenedGit\("#)
        #expect(callers == [
            "MCHost/Git/GitTools.swift", "MCHost/Review/ChangeReview.swift", "MCHost/Artifacts/ArtifactLister.swift",
            "MCHost/Supervisor/ProjectContext.swift",
        ])
    }

    // MARK: - The command

    @Test func onlyTheSubcommandsTheHostRunsAreAccepted() {
        #expect(refusal([]) == "not a git command the host runs")
        for command in [["config", "--list"], ["difftool"], ["my-alias"], ["-c", "x=y", "status"], ["commit"], ["fetch"]] {
            #expect(refusal(command) == "not a git command the host runs", "\(command)")
        }
        for subcommand in GitHardening.subcommands where subcommand != "push" {
            #expect(refusal([subcommand]) == nil, "\(subcommand)")
        }
    }

    static let id = String(String(repeating: "0123456789abcdef", count: 3).prefix(40))
    static let other = String(repeating: "f", count: 64)

    @Test func eachSubcommandGetsTheOptionsThatKeepProgramsOut() throws {
        let diffing = ["--no-ext-diff", "--no-textconv", "--submodule=short", "--ignore-submodules=all"]
        #expect(GitHardening.diffingOptions == diffing)
        #expect(try GitHardening.shaped(["status", "--porcelain=v2"]) == ["status", "--ignore-submodules=all", "--porcelain=v2"])
        #expect(try GitHardening.shaped(["diff", "--raw", Self.id, "--", "a b.txt"]) == ["diff"] + diffing + ["--raw", Self.id, "--", "a b.txt"])
        // A `--` is always there, so two words are never two paths.
        #expect(try GitHardening.shaped(["diff", Self.id, Self.other]) == ["diff"] + diffing + [Self.id, Self.other, "--"])
        #expect(try GitHardening.shaped(["diff"]) == ["diff"] + diffing + ["--"])
        #expect(try GitHardening.shaped(["log", "-n", "1"]) == ["log"] + diffing + ["-n", "1", "--"])
        #expect(try GitHardening.shaped(["show", "HEAD"]) == ["show"] + diffing + ["HEAD", "--"])
        #expect(try GitHardening.shaped(["rev-list", "--count", "HEAD..refs/heads/x"]) == ["rev-list", "--count", "HEAD..refs/heads/x", "--"])
        #expect(try GitHardening.shaped(["rev-parse", "--verify", "HEAD"]) == ["rev-parse", "--verify", "HEAD"])
        #expect(try GitHardening.shaped(["worktree", "remove", "/abs/tree"]) == ["worktree", "remove", "/abs/tree"])
        #expect(try GitHardening.shaped(["ls-files", "--"]) == ["ls-files", "--"])
    }

    @Test func optionsThatLeaveTheRepositoryOrNameAProgramAreRefused() {
        let option = "an option the host never passes to git"
        for argument in [
            "--no-index", "--no-ind", "--output=/x", "--output", "--outp=/x", "--ext-diff", "--textconv", "--text",
            "--exec=/x", "--upload-pack=/x", "--ignore-submodules=none", "--ignore-submodules", "--submodule=diff",
            "--submodule", "--recurse-submodules", "--no",
        ] {
            #expect(refusal(["diff", argument, Self.id]) == option, "\(argument)")
            #expect(refusal(["log", argument]) == option, "\(argument)")
        }
        // What merely looks alike is passed on; so is anything after `--` that is a path.
        for argument in ["--no-color", "--oneline", "--no-ext-diff", "--no-textconv", "--", "-o", "--stat", "-"] {
            #expect(refusal(["log", argument]) == nil, "\(argument)")
        }
        #expect(refusal(["ls-files", "--", "--no-index"]) == nil)
    }

    @Test func pathsStayInTheCheckout() {
        let path = "a path outside the checkout"
        for outside in ["/etc/hosts", "..", "../x", "a/../../x", "a/..", ""] {
            #expect(refusal(["diff", Self.id, "--", outside]) == path, "\(outside)")
            #expect(refusal(["ls-files", "--", "ok.txt", outside]) == path, "\(outside)")
        }
        for inside in ["a.txt", "a/b c.txt", "..a", "a..b", "-x", ".hidden/...", "é.txt"] {
            #expect(refusal(["diff", Self.id, "--", inside]) == nil, "\(inside)")
        }
        #expect(refusal(["worktree", "add", "-b", "mc/x", "/abs/tree", "HEAD"]) == nil)
    }

    /// S0 re-review: a name that expands to nothing (`<root>^@`) turns a diff of two commits
    /// into one of the work tree, and a path where a revision belongs compares files.
    @Test func aDiffComparesOnlyFullObjectIds() {
        let ids = "a diff takes full object ids, resolved first"
        for word in [
            "HEAD", Self.id + "^@", Self.id + "^!", Self.id + "..", "HEAD~1..HEAD", "@{upstream}", "/etc/hosts", "../x", "./x",
            ".", "a.txt", String(Self.id.dropLast()), Self.id.uppercased(), Self.id + "0", ":/fix", "",
        ] {
            #expect(refusal(["diff", word, Self.id]) == ids, "\(word)")
            #expect(refusal(["diff", "--stat", Self.id, word, "--", "a.txt"]) == ids, "\(word)")
        }
        #expect(refusal(["diff", Self.id, Self.other]) == nil)
        #expect(refusal(["diff", ChangeReview.emptyTree, "--"]) == nil)
        #expect(refusal(["diff", "--cached"]) == nil)
    }

    /// S0 re-review: without `--verify`, `rev-parse <name>` also says whether a file of that
    /// name exists in the work tree.
    @Test func aNameIsOnlyResolvedWithVerify() {
        let unverified = "a revision that is not verified"
        for command in [["rev-parse", "HEAD"], ["rev-parse", "--abbrev-ref", "a.txt"], ["rev-parse", "--verif", "HEAD"],
                        ["rev-parse", "--quiet", "--end-of-options", "x^{commit}"]] {
            #expect(refusal(command) == unverified, "\(command)")
        }
        for command in [
            ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], ["rev-parse", "--is-inside-work-tree"],
            ["rev-parse", "--show-toplevel"], ["rev-parse", "--verify", "--abbrev-ref", "HEAD"], ["rev-parse"],
        ] {
            #expect(refusal(command) == nil, "\(command)")
        }
    }

    @Test func aPushNamesItsReceivingSideAndNothingElseDoes() {
        let receiver = "a push names its receiving side, and nothing else does"
        #expect(GitHardening.receivePack(local: false) == "--receive-pack=git-receive-pack")
        #expect(GitHardening.receivePack(local: true).hasPrefix("--receive-pack=git -c core.hooksPath=/dev/null "))
        #expect(GitHardening.receivePack(local: true).hasSuffix(" receive-pack"))
        for local in [true, false] {
            #expect(refusal(["push", GitHardening.receivePack(local: local), "origin", "a:b"]) == nil)
        }
        #expect(refusal(["push", "origin", "a:b"]) == receiver)
        #expect(refusal(["push", "--receive-pack=/x", "origin"]) == receiver)
        #expect(refusal(["push", "--receive=/x", "origin"]) == receiver)
        #expect(refusal(["push", "--rece=/x", GitHardening.receivePack(local: false), "origin"]) == receiver)
        #expect(refusal(["push", GitHardening.receivePack(local: false), GitHardening.receivePack(local: true)]) == receiver)
        #expect(refusal(["log", GitHardening.receivePack(local: false)]) == receiver)
        #expect(refusal(["push", GitHardening.receivePack(local: false), "--exec=/x"]) == "an option the host never passes to git")
        #expect(!GitHardening.namesReceiver("--rec") && !GitHardening.namesReceiver("--receive-packs") && !GitHardening.namesReceiver("--recurse"))
        #expect(PushDestination.isLocal("/a/b.git") && PushDestination.isLocal("FILE:///a/b.git"))
        #expect(!PushDestination.isLocal("https://example.com/a.git") && !PushDestination.isLocal("git@example.com:a.git"))
    }

    // MARK: - The argument vector

    @Test func theWholeVectorOverridesPinsAndEmptiesFilters() throws {
        let checkout = GitHardening.Checkout(gitDirectory: "/r/.git", workTree: "/r")
        let helper = GitHardening.Setting(key: "credential.helper", value: "osxkeychain")
        let reading = GitHardening.arguments(
            git: Self.git, directory: "/r/sub", checkout: checkout,
            settings: GitHardening.settings(filters: ["a=b c", "lfs"], helpers: [helper], shaped: ["status"]),
            command: ["status"])
        #expect(Array(reading.prefix(2)) == ["-C", "/r/sub"])
        #expect(Array(reading[2..<(2 + 2 * GitHardening.unset.count)]) == GitHardening.unset.flatMap { ["-u", $0] })
        let git = try #require(reading.firstIndex(of: "/usr/bin/git"))
        #expect(Array(reading[(2 + 2 * GitHardening.unset.count)..<git]) == GitHardening.environment + [
            "GIT_CONFIG_COUNT=9",
            "GIT_CONFIG_KEY_0=credential.helper", "GIT_CONFIG_VALUE_0=",
            "GIT_CONFIG_KEY_1=filter.a=b c.clean", "GIT_CONFIG_VALUE_1=",
            "GIT_CONFIG_KEY_2=filter.a=b c.smudge", "GIT_CONFIG_VALUE_2=",
            "GIT_CONFIG_KEY_3=filter.a=b c.process", "GIT_CONFIG_VALUE_3=",
            "GIT_CONFIG_KEY_4=filter.a=b c.required", "GIT_CONFIG_VALUE_4=false",
            "GIT_CONFIG_KEY_5=filter.lfs.clean", "GIT_CONFIG_VALUE_5=",
            "GIT_CONFIG_KEY_6=filter.lfs.smudge", "GIT_CONFIG_VALUE_6=",
            "GIT_CONFIG_KEY_7=filter.lfs.process", "GIT_CONFIG_VALUE_7=",
            "GIT_CONFIG_KEY_8=filter.lfs.required", "GIT_CONFIG_VALUE_8=false",
        ])
        #expect(Array(reading[(git + 1)...]) == GitHardening.options(for: "status") + ["--git-dir=/r/.git", "--work-tree=/r", "status"])
        for override in [
            "core.hooksPath=/dev/null", "core.fsmonitor=false", "core.pager=cat", "diff.external=", "core.sshCommand=false",
            "core.askPass=", "core.editor=/usr/bin/false", "core.alternateRefsCommand=", "gpg.ssh.defaultKeyCommand=",
            "submodule.recurse=false",
        ] {
            #expect(reading.contains(override), "\(override)")
        }
        for name in GitHardening.unset + ["GIT_CONFIG_COUNT"] { #expect(name.hasPrefix("GIT_")) }

        // A push gets the system's ssh and the user's own helpers, after the list is emptied.
        let push = ["push", GitHardening.receivePack(local: false), "origin", "a:b"]
        let writing = GitHardening.arguments(
            git: Self.git, directory: "/r", checkout: checkout,
            settings: GitHardening.settings(filters: [], helpers: [helper], shaped: push), command: push)
        #expect(writing.contains("core.sshCommand=ssh") && !writing.contains("core.sshCommand=false"))
        #expect(writing.contains("GIT_CONFIG_COUNT=2"))
        #expect(writing.contains("GIT_CONFIG_KEY_1=credential.helper") && writing.contains("GIT_CONFIG_VALUE_1=osxkeychain"))
        #expect(!GitHardening.reachesNetwork([]) && GitHardening.reachesNetwork(["push"]) && !GitHardening.reachesNetwork(["log"]))

        // Finding the checkout has no pins yet.
        let finding = GitHardening.arguments(git: Self.git, directory: "/r", checkout: nil, settings: [], command: HardenedGit.discovery)
        #expect(!finding.contains { $0.hasPrefix("--git-dir") || $0.hasPrefix("--work-tree") })
        #expect(Array(finding.suffix(2)) == HardenedGit.discovery)
    }

    @Test func aToolThatStartsGitInheritsTheHardening() throws {
        let prefix = GitHardening.toolPrefix(
            directory: "/r", checkout: GitHardening.Checkout(gitDirectory: "/r/.git", workTree: "/r"),
            settings: [GitHardening.Setting(key: "filter.x.clean", value: "")])
        #expect(Array(prefix.prefix(2)) == ["-C", "/r"])
        #expect(prefix.contains("GIT_DIR=/r/.git") && prefix.contains("GIT_WORK_TREE=/r") && prefix.contains("GIT_PAGER=cat"))
        let count = GitHardening.overrides.count + 2
        #expect(prefix.contains("GIT_CONFIG_COUNT=\(count)"))
        #expect(prefix.contains("GIT_CONFIG_KEY_1=core.hooksPath") && prefix.contains("GIT_CONFIG_VALUE_1=/dev/null"))
        // An empty value stays empty, and a value keeps its own `=`.
        let external = try #require(GitHardening.overrides.firstIndex(of: "diff.external="))
        #expect(prefix.contains("GIT_CONFIG_KEY_\(external)=diff.external") && prefix.contains("GIT_CONFIG_VALUE_\(external)="))
        #expect(prefix.contains("GIT_CONFIG_KEY_\(count - 2)=core.sshCommand") && prefix.contains("GIT_CONFIG_VALUE_\(count - 2)=ssh"))
        #expect(Array(prefix.suffix(2)) == ["GIT_CONFIG_KEY_\(count - 1)=filter.x.clean", "GIT_CONFIG_VALUE_\(count - 1)="])
    }

    // MARK: - What the config names

    static func listing(_ entries: [(scope: String, entry: String)]) -> Data {
        Data(entries.flatMap { Array($0.scope.utf8) + [0] + Array($0.entry.utf8) + [0] })
    }

    @Test func filtersOfEveryScopeAndOnlyTheUsersOwnHelpersAreRead() throws {
        let facts = try HardenedGit.facts(Self.listing([
            ("system", "credential.helper\nosxkeychain"),
            ("global", "user.name\nSomeone"),
            ("global", "credential.https://example.com.helper\n!gh auth git-credential"),
            ("global", "filter.lfs.clean\ngit-lfs clean -- %f"),
            ("local", "filter.lfs.required\ntrue"),
            ("local", "filter.We=ird. Name.smudge\n/x"),
            ("local", "filter.bare.process"),
            ("worktree", "filter.wt.clean\n/y\nsecond line"),
            ("local", "credential.helper\n/evil"),
            ("local", "credential.https://example.com.helper\n/evil"),
            ("command", "credential.helper\n"),
            ("local", "filter.clean\nnot-a-filter"),
            ("local", "filters.x.clean\nnot-a-filter"),
            ("local", "diff.x.textconv\n/z"),
        ]))
        #expect(facts.filters == ["We=ird. Name", "bare", "lfs", "wt"])
        #expect(facts.helpers == [
            GitHardening.Setting(key: "credential.helper", value: "osxkeychain"),
            GitHardening.Setting(key: "credential.https://example.com.helper", value: "!gh auth git-credential"),
        ])
        #expect(try HardenedGit.facts(Data()) == HardenedGit.Facts())
        #expect(HardenedGit.subsection(of: "filter.a.b.clean", in: "filter") == "a.b")
        #expect(HardenedGit.subsection(of: "filter..clean", in: "filter") == "")
        let merged = HardenedGit.Facts(filters: ["b", "a"], helpers: facts.helpers).merging(HardenedGit.Facts(filters: ["c", "a"]))
        #expect(merged == HardenedGit.Facts(filters: ["a", "b", "c"], helpers: facts.helpers))
    }

    @Test func aConfigThatCannotBeAnsweredInFullRunsNothing() throws {
        // Not scope-then-entry pairs.
        #expect(throws: GitToolError.unsafeConfiguration) { try HardenedGit.facts(Data("local".utf8)) }
        // A filter whose name is not UTF-8 could not be named on the command line.
        let invalid = Data([Array("local".utf8), [0], Array("filter.".utf8), [0xFF], Array(".clean\n/x".utf8), [0]].joined())
        #expect(throws: GitToolError.unsafeConfiguration) { try HardenedGit.facts(invalid) }
        // Any other such key is none of ours, and a helper with such a value is not kept.
        let other = Data([
            Array("local".utf8), [0], Array("url.".utf8), [0xFF], Array(".insteadof\nx".utf8), [0],
            Array("global".utf8), [0], Array("credential.helper\n".utf8), [0xFF], [0],
        ].joined())
        #expect(try HardenedGit.facts(other) == HardenedGit.Facts())
        // More filters than the cap.
        let many = (0...HardenedGit.maxFilters).map { (scope: "local", entry: "filter.f\($0).clean\nx") }
        #expect(throws: GitToolError.unsafeConfiguration) { try HardenedGit.facts(Self.listing(many)) }
        #expect(try HardenedGit.facts(Self.listing(Array(many.dropLast()))).filters.count == HardenedGit.maxFilters)
        let helpers = (0..<40).map { (scope: "global", entry: "credential.helper\nh\($0)") }
        #expect(try HardenedGit.facts(Self.listing(helpers)).helpers.count == HardenedGit.maxHelpers)
    }

    // MARK: - Where the checkout is

    @Test func gitsAnswerMustBeOneAbsolutePath() {
        #expect(HardenedGit.path(Data("/a/b c/.git\n".utf8)) == "/a/b c/.git")
        #expect(HardenedGit.path(Data("/a/.git".utf8)) == "/a/.git")
        for bad in ["", "\n", "relative/.git\n", "/a/.git\n/b/.git\n", "/a\u{1B}[31m/.git\n", "/" + String(repeating: "x", count: HardenedGit.maxPathBytes)] {
            #expect(HardenedGit.path(Data(bad.utf8)) == nil, "\(bad.prefix(20))")
        }
        #expect(HardenedGit.path(Data([0x2F, 0xFF])) == nil)
    }

    @Test func theWorkTreeIsTheFolderTheHostFindsNotTheOneTheConfigClaims() throws {
        let base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-co-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        try fm.createDirectory(at: base.appendingPathComponent("repo/.git/worktrees/w"), withIntermediateDirectories: true)
        try fm.createDirectory(at: base.appendingPathComponent("repo/sub/deep"), withIntermediateDirectories: true)
        try fm.createDirectory(at: base.appendingPathComponent("tree/inner"), withIntermediateDirectories: true)
        try fm.createDirectory(at: base.appendingPathComponent("bare.git/objects"), withIntermediateDirectories: true)
        try fm.createDirectory(at: base.appendingPathComponent("other"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: base.appendingPathComponent("link"), withDestinationURL: base.appendingPathComponent("repo/sub"))
        let (repo, gitDir) = (base.path + "/repo", base.path + "/repo/.git")
        let linked = gitDir + "/worktrees/w"
        try Data("gitdir: \(linked)\n".utf8).write(to: base.appendingPathComponent("tree/.git"))

        let main = GitHardening.Checkout(gitDirectory: gitDir, workTree: repo)
        #expect(HardenedGit.checkout(directory: repo, gitDirectory: gitDir) == main)
        #expect(HardenedGit.checkout(directory: repo + "/sub/deep", gitDirectory: gitDir) == main)
        // Through a symlink the real folder counts.
        #expect(HardenedGit.checkout(directory: base.path + "/link/deep", gitDirectory: gitDir) == main)
        // A `.git` that is not the one above the directory (a redirected one) is no checkout.
        #expect(HardenedGit.checkout(directory: base.path + "/other", gitDirectory: gitDir) == nil)
        #expect(HardenedGit.checkout(directory: repo + "-sibling", gitDirectory: gitDir) == nil)
        // A linked worktree: the nearest folder with a `.git` file.
        let tree = GitHardening.Checkout(gitDirectory: linked, workTree: base.path + "/tree")
        #expect(HardenedGit.checkout(directory: base.path + "/tree", gitDirectory: linked) == tree)
        #expect(HardenedGit.checkout(directory: base.path + "/tree/inner", gitDirectory: linked) == tree)
        // A git directory of another name found from a folder under a `.git` directory, and
        // a bare repository: no checkout.
        #expect(HardenedGit.checkout(directory: repo + "/sub", gitDirectory: linked) == nil)
        #expect(HardenedGit.checkout(directory: base.path + "/bare.git", gitDirectory: base.path + "/bare.git") == nil)
        // A directory that is not there is taken as written.
        #expect(HardenedGit.checkout(directory: "/nowhere-mc/x", gitDirectory: "/nowhere-mc/.git")
            == GitHardening.Checkout(gitDirectory: "/nowhere-mc/.git", workTree: "/nowhere-mc"))
        #expect(HardenedGit.checkout(directory: "/nowhere-mc/x", gitDirectory: "/nowhere-mc/gitdir") == nil)
    }

    // MARK: - Running

    @Test func eachStepThatFailsStopsBeforeTheCommand() async throws {
        // Not a repository: git's own failure comes back, and nothing else is asked.
        let (outside, outsideRunner) = hardened { _ in .fail("fatal: not a git repository", status: 128) }
        #expect(try await outside.run(["status"], in: "/r") == .fail("fatal: not a git repository", status: 128))
        #expect(outsideRunner.calls.map { GitPreflight.command($0) } == [HardenedGit.discovery])

        // An answer that is no path, and a bare repository.
        for answer in ["garbage\n", "/r\n"] {
            let (odd, oddRunner) = hardened { _ in .ok(answer) }
            #expect(try await odd.run(["status"], in: "/r") == HardenedGit.notACheckout)
            #expect(oddRunner.calls.count == 1)
        }

        // A config git cannot list.
        let (broken, brokenRunner) = hardened { args in
            GitPreflight.command(args) == HardenedGit.discovery ? GitPreflight.answer(args)! : .fail("fatal: bad config", status: 128)
        }
        #expect(try await broken.run(["status"], in: "/r") == .fail("fatal: bad config", status: 128))
        #expect(try await broken.tool(URL(fileURLWithPath: "/gh"), ["x"], environment: [], in: "/r").status == 128)
        #expect(brokenRunner.calls.map { GitPreflight.command($0) }
            == [HardenedGit.discovery, HardenedGit.listing, HardenedGit.discovery, HardenedGit.listing])

        // A listing that cannot be answered, and one that is too large to read.
        let (unsafe, _) = hardened { args in
            GitPreflight.command(args) == HardenedGit.discovery ? GitPreflight.answer(args)! : .ok("local")
        }
        await #expect(throws: GitToolError.unsafeConfiguration) { try await unsafe.run(["status"], in: "/r") }
        let (huge, _) = hardened { args in
            if GitPreflight.command(args) == HardenedGit.listing { throw ProcessRunnerError.outputTooLarge }
            return GitPreflight.answer(args)!
        }
        await #expect(throws: ProcessRunnerError.outputTooLarge) { try await huge.run(["status"], in: "/r") }

        // The other checkout a command touches is asked too, and stops it the same way.
        let (touching, touchingRunner) = hardened { args in
            GitPreflight.directory(args) == "/gone" ? .fail("fatal: gone", status: 128) : GitPreflight.answer(args) ?? .ok("ran")
        }
        #expect(try await touching.run(["worktree", "remove", "/gone"], in: "/r", touching: ["/gone"]).status == 128)
        #expect(touchingRunner.calls.count == 3)

        // A refused command asks git nothing.
        let (refusing, refusingRunner) = hardened { _ in .ok() }
        await #expect(throws: GitToolError.refused("not a git command the host runs")) { try await refusing.run(["gc"], in: "/r") }
        #expect(refusingRunner.calls.isEmpty)
    }

    @Test func theFiltersOfEveryCheckoutTouchedAreEmptied() async throws {
        let (git, runner) = hardened { args in
            switch GitPreflight.command(args) {
            case HardenedGit.listing:
                let name = GitPreflight.directory(args) == "/r" ? "main" : "tree"
                return ProcessResult(
                    status: 0, stdout: Self.listing([("local", "filter.\(name).clean\n/x"), ("global", "credential.helper\nstore")]),
                    stderr: Data())
            default:
                return GitPreflight.answer(args) ?? .ok("ran")
            }
        }
        #expect(try await git.run(["worktree", "remove", "/w"], in: "/r", touching: ["/w"]).stdoutText == "ran")
        let call = try #require(runner.calls.last)
        #expect(call.contains("GIT_CONFIG_KEY_1=filter.main.clean") && call.contains("GIT_CONFIG_KEY_5=filter.tree.clean"))
        // The pins are the directory's own, and a command that stays here gets no helper.
        #expect(call.contains("--git-dir=/r/.git") && call.contains("--work-tree=/r"))
        #expect(!call.contains { $0.hasSuffix("=store") })

        _ = try await git.tool(URL(fileURLWithPath: "/opt/gh"), ["pr", "view"], environment: ["A=b"], in: "/r")
        let tool = try #require(runner.calls.last)
        #expect(Array(tool.suffix(4)) == ["A=b", "/opt/gh", "pr", "view"])
        #expect(tool.contains { $0.hasSuffix("=filter.main.clean") } && tool.contains { $0.hasSuffix("=store") })
        #expect(runner.executables.allSatisfy { $0 == GitHardening.env.path })
    }
}
