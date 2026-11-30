import Foundation
import Testing
@testable import MCHost

/// GH1: the one hardened way the host starts git, piece by piece.
@Suite(.realProcesses) struct HardenedGitTests {
    static let git = URL(fileURLWithPath: "/usr/bin/git")

    func hardened(_ respond: @escaping @Sendable ([String]) throws -> ProcessResult) -> (HardenedGit, RecordingRunner) {
        let runner = RecordingRunner(respond: respond)
        return (HardenedGit(runner: runner, git: Self.git, installs: GitFixture.installs), runner)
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
        #expect(try files(#"GitHardening\.(arguments|toolPrefix|pushArguments|sandboxed|sandbox)\b"#) == ["MCHost/Git/HardenedGit.swift"])
        #expect(try files(#"GitHardening\.env\b"#) == ["MCHost/Git/HardenedGit.swift", "MCHost/Git/GitInstall.swift"])
        #expect(try files(#"GitHardening\.(options|configuration)\b"#).isEmpty)
        #expect(try files(#"GitHardening\.prefix\b"#) == ["MCHost/Git/GitInstall.swift"])
        #expect(try files(#"sandbox-exec"#) == ["MCHost/Git/GitHardening.swift"])
        // Nobody else hands a git executable, or a literal "git", to a process runner.
        #expect(try files(#"\.run\(\s*[^,\n]*\b[gG]it\b[^,\n]*,"#).subtracting(["MCHost/Git/HardenedGit.swift"]).isEmpty)
        #expect(try files(#"(arguments|args)\s*[:=]\s*\[\s*"git""#).isEmpty)
        // The ones that do run git all hold a HardenedGit (directly, or through GitRunner).
        let callers = try files(#"\bHardenedGit\("#)
        #expect(callers == [
            "MCHost/Git/GitTools.swift", "MCHost/Review/ChangeReview.swift", "MCHost/Artifacts/ArtifactLister.swift",
            "MCHost/Supervisor/ProjectContext.swift", "MCHost/Supervisor/HardenedSupervisorGit.swift",
            "MCHost/Supervisor/SupervisorService+Scheduled.swift",
            // A14: a briefing reads the followed goals' commits since the last one (fixed argv).
            "MCHost/Supervisor/Briefing/SupervisorService+Briefing.swift",
        ])
    }

    // MARK: - The command

    @Test func onlyTheSubcommandsTheHostRunsAreAccepted() {
        #expect(refusal([]) == "not a git command the host runs")
        for command in [["config", "--list"], ["difftool"], ["my-alias"], ["-c", "x=y", "status"], ["commit"], ["fetch"],
                        ["push", "origin", "a:b"], ["init"]] {
            #expect(refusal(command) == "not a git command the host runs", "\(command)")
        }
        for subcommand in GitHardening.subcommands {
            #expect(refusal([subcommand]) == nil, "\(subcommand)")
        }
    }

    static let id = String(String(repeating: "0123456789abcdef", count: 3).prefix(40))
    static let other = String(repeating: "f", count: 64)

    @Test func eachSubcommandGetsTheOptionsThatKeepProgramsOut() throws {
        let diffing = ["--no-ext-diff", "--no-textconv", "--submodule=short", "--ignore-submodules=dirty"]
        #expect(GitHardening.diffingOptions == diffing)
        #expect(try GitHardening.shaped(["status", "--porcelain=v2"]) == ["status", "--ignore-submodules=dirty", "--porcelain=v2"])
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
            "--exec=/x", "--upload-pack=/x", "--receive-pack=/x", "--receive=/x", "--ignore-submodules=none", "--ignore-submodules", "--submodule=diff",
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

    // MARK: - The argument vector

    @Test func theWholeVectorOverridesPinsAndEmptiesFilters() throws {
        let checkout = GitHardening.Checkout(gitDirectory: "/r/.git", workTree: "/r")
        let reading = GitHardening.arguments(
            git: Self.git, directory: "/r/sub", checkout: checkout,
            settings: GitHardening.emptied(filters: ["a=b c", "lfs"]), command: ["status"])
        let unset = GitHardening.unsetArguments
        #expect(Array(reading.prefix(2)) == ["-C", "/r/sub"])
        #expect(Array(reading[2..<(2 + unset.count)]) == unset)
        let git = try #require(reading.firstIndex(of: "/usr/bin/git"))
        #expect(Array(reading[(2 + unset.count)..<git]) == GitHardening.environment + [
            "GIT_CONFIG_COUNT=8",
            "GIT_CONFIG_KEY_0=filter.a=b c.clean", "GIT_CONFIG_VALUE_0=",
            "GIT_CONFIG_KEY_1=filter.a=b c.smudge", "GIT_CONFIG_VALUE_1=",
            "GIT_CONFIG_KEY_2=filter.a=b c.process", "GIT_CONFIG_VALUE_2=",
            "GIT_CONFIG_KEY_3=filter.a=b c.required", "GIT_CONFIG_VALUE_3=false",
            "GIT_CONFIG_KEY_4=filter.lfs.clean", "GIT_CONFIG_VALUE_4=",
            "GIT_CONFIG_KEY_5=filter.lfs.smudge", "GIT_CONFIG_VALUE_5=",
            "GIT_CONFIG_KEY_6=filter.lfs.process", "GIT_CONFIG_VALUE_6=",
            "GIT_CONFIG_KEY_7=filter.lfs.required", "GIT_CONFIG_VALUE_7=false",
        ])
        #expect(Array(reading[(git + 1)...]) == GitHardening.options(for: "status") + ["--git-dir=/r/.git", "--work-tree=/r", "status"])
        for override in [
            "core.hooksPath=/dev/null", "core.fsmonitor=false", "core.pager=cat", "diff.external=", "core.sshCommand=false",
            "core.askPass=", "core.editor=/usr/bin/false", "gpg.ssh.defaultKeyCommand=", "submodule.recurse=false",
            "core.untrackedCache=false", "core.attributesFile=/dev/null", "color.diff=false", "diff.srcPrefix=a/",
            "diff.dstPrefix=b/", "diff.mnemonicPrefix=false", "diff.context=3", "column.ui=never",
        ] {
            #expect(reading.contains(override), "\(override)")
        }
        #expect(reading.contains("i18n.logOutputEncoding=UTF-8"))
        // An empty alternate-refs command only makes git complain: it is not overridden.
        #expect(!reading.contains { $0.hasPrefix("core.alternateRefsCommand") })
        #expect(GitHardening.environment.contains("GIT_NO_REPLACE_OBJECTS=1"))

        // Finding the checkout has no pins yet.
        let finding = GitHardening.arguments(git: Self.git, directory: "/r", checkout: nil, settings: [], command: HardenedGit.discovery)
        #expect(!finding.contains { $0.hasPrefix("--git-dir") || $0.hasPrefix("--work-tree") })
        #expect(Array(finding.suffix(2)) == HardenedGit.discovery)
        #expect(GitHardening.sandboxed(["-C", "/r"], profile: "(p)") == ["-p", "(p)", "/usr/bin/env", "-C", "/r"])
    }

    /// Review round 1 (8): no git variable of the host's own environment reaches a git the
    /// host starts.
    @Test func everyGitVariableOfTheHostsEnvironmentIsRemoved() {
        let unset = GitHardening.unsetting(inherited: [
            "PATH", "HOME", "GIT_TRACE_PACKET", "GIT_TRACE2_EVENT", "GIT_SSH_COMMAND", "GIT_ASKPASS", "GIT_AUTHOR_NAME",
            "GIT_TRACE_PACKET", "NOT_GIT_X", "git_lowercase",
        ])
        let names = stride(from: 1, to: unset.count, by: 2).map { unset[$0] }
        #expect(stride(from: 0, to: unset.count, by: 2).allSatisfy { unset[$0] == "-u" })
        #expect(names == GitHardening.unset + ["GIT_AUTHOR_NAME", "GIT_TRACE2_EVENT", "GIT_TRACE_PACKET"])
        for name in [
            "GIT_SSH_COMMAND", "GIT_SSH", "GIT_EXEC_PATH", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_TRACE", "GIT_GLOB_PATHSPECS",
            "GIT_ICASE_PATHSPECS", "GIT_DIR", "GIT_EXTERNAL_DIFF",
        ] {
            #expect(names.contains(name), "\(name)")
        }
        #expect(!names.contains("GIT_ASKPASS") && !names.contains("PATH"))
        #expect(GitHardening.unsetArguments.count >= 2 * GitHardening.unset.count)
    }

    @Test func aToolThatStartsGitInheritsTheHardening() throws {
        let prefix = GitHardening.toolPrefix(
            git: URL(fileURLWithPath: "/opt/homebrew/bin/git"), directory: "/r",
            checkout: GitHardening.Checkout(gitDirectory: "/r/.git", workTree: "/r"),
            settings: [GitHardening.Setting(key: "filter.x.clean", value: "")])
        #expect(Array(prefix.prefix(2)) == ["-C", "/r"])
        #expect(prefix.contains("GIT_DIR=/r/.git") && prefix.contains("GIT_WORK_TREE=/r") && prefix.contains("GIT_PAGER=cat"))
        // The tool's own gits are the located git: its folder is first on PATH.
        #expect(prefix.contains("PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"))
        let count = GitHardening.overrides.count + 2
        #expect(prefix.contains("GIT_CONFIG_COUNT=\(count)"))
        #expect(prefix.contains("GIT_CONFIG_KEY_1=core.hooksPath") && prefix.contains("GIT_CONFIG_VALUE_1=/dev/null"))
        // An empty value stays empty, and a value keeps its own `=`.
        let external = try #require(GitHardening.overrides.firstIndex(of: "diff.external="))
        #expect(prefix.contains("GIT_CONFIG_KEY_\(external)=diff.external") && prefix.contains("GIT_CONFIG_VALUE_\(external)="))
        #expect(prefix.contains("GIT_CONFIG_KEY_\(count - 2)=core.sshCommand") && prefix.contains("GIT_CONFIG_VALUE_\(count - 2)=ssh"))
        #expect(Array(prefix.suffix(2)) == ["GIT_CONFIG_KEY_\(count - 1)=filter.x.clean", "GIT_CONFIG_VALUE_\(count - 1)="])
    }

    // MARK: - Push

    /// Review round 1 (2, 3): a push runs from a git directory of the host's own, to the
    /// literal previewed address, over that address's transport only.
    @Test func aPushRunsFromTheHostsOwnDirectoryToTheLiteralAddress() throws {
        let remote = GitHardening.pushArguments(
            git: Self.git, hostDirectory: "/host/push.git", objects: "/r/.git/objects", url: "https://example.com/o/r.git",
            commit: Self.id, branch: "mc/a")
        #expect(Array(remote.prefix(2)) == ["-C", "/host/push.git"])
        // Set after the host's own value was removed.
        let borrowed = try #require(remote.firstIndex(of: "GIT_ALTERNATE_OBJECT_DIRECTORIES=/r/.git/objects"))
        #expect(try #require(remote.lastIndex(of: "GIT_ALTERNATE_OBJECT_DIRECTORIES")) < borrowed)
        #expect(remote.contains("GIT_ALLOW_PROTOCOL=https:ssh") && remote.contains("GIT_CONFIG_COUNT=0"))
        #expect(remote.contains("core.sshCommand=ssh") && !remote.contains("core.sshCommand=false"))
        #expect(Array(remote.suffix(5)) == [
            "--git-dir=/host/push.git", "push", "--receive-pack=git-receive-pack", "https://example.com/o/r.git",
            Self.id + ":refs/heads/mc/a",
        ])
        // Never the repository, its work tree or the name of a remote.
        #expect(!remote.contains { $0.hasPrefix("--work-tree") || $0 == "origin" || $0.hasPrefix("--git-dir=/r") })

        let local = GitHardening.pushArguments(
            git: Self.git, hostDirectory: "/host/push.git", objects: "/r/.git/objects", url: "/srv/o.git", commit: Self.id,
            branch: "mc/a")
        #expect(local.contains("GIT_ALLOW_PROTOCOL=file"))
        let receiver = local[local.count - 3]
        #expect(receiver == GitHardening.receivePack(git: Self.git, local: true))
        #expect(GitHardening.receivePack(git: Self.git, local: false) == "--receive-pack=git-receive-pack")
        for setting in [
            "core.hooksPath=/dev/null", "receive.denyCurrentBranch=refuse", "receive.denyDeleteCurrent=refuse",
            "core.alternateRefsCommand=true", "gc.auto=0", "receive.autogc=false",
        ] {
            #expect(receiver.contains("-c " + setting + " "), "\(setting)")
        }
        // The git the host runs, by its full path, quoted for the shell git hands it to.
        #expect(receiver.hasPrefix("--receive-pack='/usr/bin/git' -c ") && receiver.hasSuffix(" receive-pack"))
        #expect(PushDestination.isLocal("/a/b.git") && PushDestination.isLocal("FILE:///a/b.git"))
        #expect(!PushDestination.isLocal("https://example.com/a.git") && !PushDestination.isLocal("git@example.com:a.git"))
    }

    @Test func onlyOnePushAddressIsADestination() {
        #expect(PushDestination.single("https://example.com/o/r.git\n") == "https://example.com/o/r.git")
        #expect(PushDestination.single("/srv/o.git") == "/srv/o.git")
        for output in ["", "\n", "https://example.com/a.git\n/srv/evil.git\n", "http://example.com/a.git\n", "ext::sh -c x\n"] {
            #expect(PushDestination.single(output) == nil, "\(output)")
        }
    }

    // MARK: - The git itself

    /// Review round 1 (9): a git older than the May 2024 security releases ignores
    /// `GIT_NO_LAZY_FETCH`.
    @Test func onlyAGitWithTheSecurityFixesIsUsed() {
        typealias Version = GitInstall.Version
        #expect(Version.parse("git version 2.54.0 (Apple Git-157)\n") == Version(major: 2, minor: 54, patch: 0))
        #expect(Version.parse("git version 2.39.5") == Version(major: 2, minor: 39, patch: 5))
        #expect(Version.parse("git version 2.45.1.windows.1") == Version(major: 2, minor: 45, patch: 1))
        for bad in ["", "git", "git version", "version 2.1.0", "git version 2.1", "git version a.b.c", "hg version 2.50.0", "git version 2.-1.0"] {
            #expect(Version.parse(bad) == nil, "\(bad)")
        }
        for (text, safe) in [
            ("2.39.3", false), ("2.39.4", true), ("2.39.5", true), ("2.40.1", false), ("2.40.2", true), ("2.43.3", false),
            ("2.43.4", true), ("2.44.0", false), ("2.44.1", true), ("2.45.0", false), ("2.45.1", true), ("2.46.0", true),
            ("2.54.0", true), ("3.0.0", true), ("2.38.9", false), ("1.9.9", false), ("2.30.0", false),
        ] {
            #expect(Version.parse("git version " + text)?.isSafe == safe, "\(text)")
        }
    }

    @Test func theSandboxLetsGitStartOnlyItsOwnPrograms() {
        let install = GitInstall(
            git: Self.git, binary: URL(fileURLWithPath: "/dev/usr/bin/git"), version: .init(major: 2, minor: 54, patch: 0),
            programs: ["/dev/usr/bin/git", "/real/usr/bin/git"], folders: ["/dev/usr/libexec/git-core"])
        let exec = "(version 1)(allow default)(deny lsopen)(deny process-exec*)(allow process-exec* "
            + "(literal \"/usr/bin/env\") (literal \"/dev/usr/bin/git\") (literal \"/real/usr/bin/git\") "
            + "(subpath \"/dev/usr/libexec/git-core\"))"
        #expect(install.profile() == exec)
        #expect(install.profile(also: ["/bin/sh"]).contains("(literal \"/real/usr/bin/git\") (literal \"/bin/sh\") (subpath"))
        // A local push may also write nothing but the destination, the host's folder and /dev/null.
        #expect(install.profile(writable: ["/srv/o.git", "/host/git-push"]) == exec
            + "(deny file-write*)(allow file-write* (literal \"/dev/null\") (subpath \"/srv/o.git\") (subpath \"/host/git-push\"))")
        #expect(install.profile(writable: []).hasSuffix("(deny file-write*)(allow file-write* (literal \"/dev/null\"))"))
        #expect(GitInstalls.path("/a/b c\n") == "/a/b c")
        for bad in ["", "relative", "/a\"b", "/a\\b", "/a'b", "/a\nb\n", "/" + String(repeating: "x", count: GitInstalls.maxPathBytes)] {
            #expect(GitInstalls.path(bad) == nil, "\(bad)")
        }
        // As given and as resolved, once each; what cannot be written into a profile is left out.
        #expect(GitInstalls.forms(of: ["/tmp", "/tmp", "/nowhere-mc", "/a\"b"]) == ["/tmp", "/private/tmp", "/nowhere-mc"])
        #expect(PushDestination.localPath("/srv/o.git") == "/srv/o.git")
        #expect(PushDestination.localPath("file:///srv/o.git") == "/srv/o.git")
        #expect(PushDestination.localPath("FILE://localhost/srv/o.git") == "/srv/o.git")
        #expect(PushDestination.localPath("file://") == "")
    }

    /// Review round 2 (2): the host starts the real git, never the `/usr/bin/git` shim, which
    /// cannot always find its git from inside the sandbox.
    @Test func aGitIsLookedAtOnceAndRefusedWhenItCannotBeUsed() async throws {
        func installs(_ answer: @escaping @Sendable ([String]) -> ProcessResult) -> (GitInstalls, RecordingRunner) {
            let runner = RecordingRunner(respond: answer)
            return (GitInstalls(runner: runner), runner)
        }
        @Sendable func standard(_ args: [String]) -> ProcessResult {
            if args.contains("--version") { return .ok("git version 2.50.1\n") }
            if args.contains("--exec-path") { return .ok("/opt/git/libexec/git-core\n") }
            return .ok("/dev/tools/usr/bin/git\n")
        }
        // The system's git stands for the developer tools' own, which xcrun names: that one
        // is asked, and that one is run. Each question is asked without the host's git variables.
        let (system, systemRunner) = installs(standard)
        let found = try await system.install(of: GitTools.systemGit)
        #expect(found.version == .init(major: 2, minor: 50, patch: 1))
        #expect(found.git == GitTools.systemGit && found.binary.path == "/dev/tools/usr/bin/git")
        #expect(found.programs == ["/dev/tools/usr/bin/git"] && found.folders == ["/opt/git/libexec/git-core"])
        let prefix = GitHardening.prefix(directory: "/")
        #expect(prefix.contains("GIT_EXEC_PATH") && prefix.contains("GIT_DIR"))
        #expect(systemRunner.calls == [
            prefix + ["/usr/bin/xcrun", "-f", "git"], prefix + ["/dev/tools/usr/bin/git", "--version"],
            prefix + ["/dev/tools/usr/bin/git", "--exec-path"],
        ])
        #expect(!found.profile().contains("\"/usr/bin/git\""))
        #expect(try await system.install(of: GitTools.systemGit) == found)
        #expect(systemRunner.calls.count == 3)

        // Any other git is its own binary.
        let (brew, brewRunner) = installs(standard)
        let other = try await brew.install(of: URL(fileURLWithPath: "/opt/mc-none/bin/git"))
        #expect(other.programs == ["/opt/mc-none/bin/git"] && other.binary.path == "/opt/mc-none/bin/git")
        #expect(brewRunner.calls.count == 2)
        // One whose own path no profile can hold is not used.
        await #expect(throws: GitToolError.gitMissing) { try await brew.install(of: URL(fileURLWithPath: "/opt/it's/git")) }

        // Too old, silent, failing, or naming a path no profile can hold: nothing is remembered.
        let (old, oldRunner) = installs { _ in .ok("git version 2.39.3\n") }
        await #expect(throws: GitToolError.gitTooOld) { try await old.install(of: other.git) }
        await #expect(throws: GitToolError.gitTooOld) { try await old.install(of: other.git) }
        #expect(oldRunner.calls.count == 2)
        let (failing, _) = installs { _ in .fail() }
        await #expect(throws: GitToolError.gitMissing) { try await failing.install(of: other.git) }
        let (binary, _) = installs { _ in ProcessResult(status: 0, stdout: Data([0xFF]), stderr: Data()) }
        await #expect(throws: GitToolError.gitMissing) { try await binary.install(of: other.git) }
        let (noTools, _) = installs { args in args.contains("-f") ? .fail() : standard(args) }
        await #expect(throws: GitToolError.gitMissing) { try await noTools.install(of: GitTools.systemGit) }
        let (odd, _) = installs { args in args.contains("--exec-path") ? .ok("relative\n") : standard(args) }
        await #expect(throws: GitToolError.gitMissing) { try await odd.install(of: other.git) }
        let throwing = GitInstalls(runner: FailingRunner())
        await #expect(throws: GitToolError.gitMissing) { try await throwing.install(of: other.git) }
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
            ("unknown", "credential.helper\nosxkeychain-bundled"),
            ("local", "filter.clean\nnot-a-filter"),
            ("local", "filters.x.clean\nnot-a-filter"),
            ("local", "diff.x.textconv\n/z"),
        ]))
        #expect(facts.filters == ["We=ird. Name", "bare", "lfs", "wt"])
        #expect(facts.helpers == [
            GitHardening.Setting(key: "credential.helper", value: "osxkeychain"),
            GitHardening.Setting(key: "credential.https://example.com.helper", value: "!gh auth git-credential"),
            // Apple's git carries its keychain helper in a config of its own, whose scope it calls unknown.
            GitHardening.Setting(key: "credential.helper", value: "osxkeychain-bundled"),
        ])
        #expect(HardenedGit.untrustedScopes == ["local", "worktree", "command"])
        #expect(try HardenedGit.facts(Data()) == HardenedGit.Facts())
        // The object format names the empty tree a history read takes its attributes from.
        #expect(!facts.sha256 && facts.emptyTree == GitHardening.emptyTreeSHA1)
        for (entry, sha256) in [("extensions.objectformat\nsha256", true), ("extensions.objectformat\nsha1", false), ("extensions.objectformat", false)] {
            #expect(try HardenedGit.facts(Self.listing([("local", entry)])).sha256 == sha256, "\(entry)")
        }
        #expect(HardenedGit.Facts(sha256: true).emptyTree == GitHardening.emptyTreeSHA256)
        #expect(HardenedGit.Facts(sha256: true).merging(HardenedGit.Facts()).sha256)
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
        #expect(try await broken.invocation(["status"], in: "/r") == .stopped(.fail("fatal: bad config", status: 128)))
        #expect(brokenRunner.calls.map { GitPreflight.command($0) }
            == Array(repeating: [HardenedGit.discovery, HardenedGit.listing], count: 3).flatMap { $0 })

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
        #expect(call.contains("GIT_CONFIG_KEY_0=filter.main.clean") && call.contains("GIT_CONFIG_KEY_4=filter.tree.clean"))
        // The pins are the directory's own, and a command that stays here gets no helper.
        #expect(call.contains("--git-dir=/r/.git") && call.contains("--work-tree=/r"))
        #expect(!call.contains { $0.hasSuffix("=store") })
        // Every git that stays on this Mac ran in the sandbox.
        #expect(runner.executables.allSatisfy { $0 == GitHardening.sandbox.path })
        #expect(runner.calls.allSatisfy { $0[0] == "-p" && $0[1].contains("(deny process-exec*)") && $0[2] == GitHardening.env.path })

        _ = try await git.tool(URL(fileURLWithPath: "/opt/gh"), ["pr", "view"], environment: ["A=b"], programs: ["/usr/bin/security"], in: "/r")
        let tool = try #require(runner.calls.last)
        #expect(Array(tool.suffix(4)) == ["A=b", "/opt/gh", "pr", "view"])
        // The helper list is emptied, then the user's own come back.
        let emptied = try #require(tool.firstIndex { $0.hasSuffix("=credential.helper") })
        #expect(tool[emptied + 1].hasSuffix("=") && tool[emptied + 2].hasSuffix("=credential.helper") && tool[emptied + 3].hasSuffix("=store"))
        #expect(tool.contains { $0.hasSuffix("=filter.main.clean") })
        // Review round 2 (1): the tool runs in git's sandbox, which lets it start itself and
        // the keychain's tool besides git; every git it starts inherits that sandbox.
        #expect(runner.executables.last == GitHardening.sandbox.path)
        #expect(tool[0] == "-p" && tool[1].contains("(literal \"/opt/gh\") (literal \"/usr/bin/security\")") && tool[2] == GitHardening.env.path)
        #expect(!tool[1].contains("/bin/sh"))

        // A prepared call for a streamed read is the sandboxed call `run` would make.
        let prepared = try await git.invocation(["ls-files", "-v", "-z"], in: "/r")
        guard case .ready(let call) = prepared else { Issue.record("not prepared"); return }
        #expect(call.executable == GitHardening.sandbox && call.arguments[0] == "-p" && call.arguments[2] == GitHardening.env.path)
        #expect(Array(call.arguments.suffix(3)) == ["ls-files", "-v", "-z"] && call.arguments.contains("--work-tree=/r"))
        #expect(call.arguments.contains { $0.hasSuffix("=filter.main.clean") })
        await #expect(throws: GitToolError.refused("not a git command the host runs")) { try await git.invocation(["gc"], in: "/r") }
        await #expect(throws: GitToolError.invalidDirectory) { try await git.invocation(["status"], in: "r") }
        await #expect(throws: GitToolError.gitMissing) { try await HardenedGit(runner: runner, tools: .none).invocation(["status"], in: "/r") }
    }

    @Test func aPushAsksTheRepositoryOnlyForItsObjects() async throws {
        let scratch = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-push-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: scratch) }
        let (git, runner) = hardened { GitPreflight.answer($0) ?? .ok("pushed") }
        let pushed = try await git.push(
            commit: Self.id, branch: "mc/a", to: "https://example.com/o/r.git", from: "/r", scratch: scratch)
        #expect(pushed.stdoutText == "pushed")
        #expect(runner.calls.prefix(4).map { GitPreflight.command($0) }.prefix(3) == [HardenedGit.discovery, HardenedGit.listing, HardenedGit.objects])
        let made = GitPreflight.command(runner.calls[3])
        #expect(Array(made.prefix(5)) == ["init", "--quiet", "--bare", "--template=", "--object-format=sha1"])
        #expect(made[5].hasPrefix(scratch.path + "/push-"))
        // Everything in the sandbox but the push to another machine.
        #expect(runner.executables == Array(repeating: GitHardening.sandbox.path, count: 4) + [GitHardening.env.path])
        let push = runner.calls[4]
        #expect(Array(push.prefix(2)) == ["-C", made[5]] && push.contains("GIT_ALTERNATE_OBJECT_DIRECTORIES=/r/.git/objects"))
        // The real git is started, never the shim that only finds it.
        #expect(!runner.calls.contains { $0.contains("/usr/bin/git") })
        #expect(Array(push.suffix(2)) == ["https://example.com/o/r.git", Self.id + ":refs/heads/mc/a"])
        // The host's directory is gone again; its folder is the user's alone.
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        #expect(try FileManager.default.attributesOfItem(atPath: scratch.path)[.posixPermissions] as? Int == 0o700)

        // A push to a repository on this Mac stays in the sandbox, which also lets the shell start.
        _ = try await git.push(commit: Self.id, branch: "mc/a", to: "/srv/o.git", from: "/r", scratch: scratch)
        #expect(runner.executables.last == GitHardening.sandbox.path)
        let local = try #require(runner.calls.last)
        #expect(local[1].contains("(literal \"/bin/sh\")") && !runner.calls[0][1].contains("/bin/sh"))
        // It may write only the destination and the host's own folder.
        #expect(local[1].contains("(deny file-write*)(allow file-write* (literal \"/dev/null\") (subpath \"/srv/o.git\") (subpath \"" + scratch.path + "\")"))
        #expect(!runner.calls[0][1].contains("file-write"))

        // What is not a push the host makes asks git nothing.
        let before = runner.calls.count
        for (commit, branch, url) in [("HEAD", "mc/a", "/srv/o.git"), (Self.id, "+mc/a", "/srv/o.git"), (Self.id, "mc/a", "ext::sh -c x")] {
            await #expect(throws: GitToolError.refused("not a push the host makes")) {
                try await git.push(commit: commit, branch: branch, to: url, from: "/r", scratch: scratch)
            }
        }
        await #expect(throws: GitToolError.invalidDirectory) {
            try await git.push(commit: Self.id, branch: "mc/a", to: "/srv/o.git", from: "r", scratch: scratch)
        }
        await #expect(throws: GitToolError.gitMissing) {
            try await HardenedGit(runner: runner, tools: .none).push(commit: Self.id, branch: "mc/a", to: "/srv/o.git", from: "/r", scratch: scratch)
        }
        #expect(runner.calls.count == before)
    }

    @Test func aPushStopsAtTheFirstStepThatFails() async throws {
        let scratch = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-push-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: scratch) }
        func push(_ respond: @escaping @Sendable ([String]) -> ProcessResult?) async throws -> (ProcessResult, Int) {
            let (git, runner) = hardened { respond($0) ?? GitPreflight.answer($0) ?? .ok("pushed") }
            let result = try await git.push(commit: Self.id, branch: "mc/a", to: "/srv/o.git", from: "/r", scratch: scratch)
            return (result, runner.calls.count)
        }
        // Not a checkout; objects that cannot be named; a directory git cannot make.
        var (result, calls) = try await push { GitPreflight.command($0) == HardenedGit.discovery ? .fail("fatal: no", status: 128) : nil }
        #expect(result.status == 128 && calls == 1)
        (result, calls) = try await push { GitPreflight.command($0) == HardenedGit.objects ? .fail("fatal: objects", status: 128) : nil }
        #expect(result.stderrText == "fatal: objects" && calls == 3)
        (result, calls) = try await push { GitPreflight.command($0) == HardenedGit.objects ? .ok("relative/objects\n") : nil }
        #expect(result == HardenedGit.notACheckout && calls == 3)
        (result, calls) = try await push { GitPreflight.command($0).first == "init" ? .fail("fatal: init", status: 128) : nil }
        #expect(result.stderrText == "fatal: init" && calls == 4)
    }
}
