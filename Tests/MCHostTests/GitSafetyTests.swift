import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// R1 security review, G9-1 to G9-4: what a repository an agent has been writing in must
/// not be able to make the host run or publish. Real git against temporary repositories.
@Suite(.realProcesses) struct GitSafetyTests {
    func withFixture(commit: Bool = true, _ body: (GitFixture) async throws -> Void) async throws {
        let fixture = try GitFixture(commit: commit)
        defer { fixture.cleanup() }
        try await body(fixture)
    }

    func place(_ f: GitFixture) -> GitService.Place {
        GitService.Place(directory: f.repo, worktree: nil, isLive: true)
    }

    func target(_ f: GitFixture) -> GitTarget { .project(path: f.repo) }

    /// An executable that leaves `marker` behind when anything runs it.
    func plant(_ f: GitFixture, _ name: String, marker: String) throws -> String {
        let path = f.base.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "#!/bin/sh\ntouch '\(marker)'\nexit 1\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    // MARK: G9-2 repository-configured programs

    @Test func aPushRunsNoHookOfTheRepository() async throws {
        try await withFixture { f in
            let marker = f.base.appendingPathComponent("hook-ran").path
            _ = try plant(f, "hooks/pre-push", marker: marker)
            try f.git(["config", "core.hooksPath", f.base.appendingPathComponent("hooks").path])
            // The hook is live: git's own push runs it (and is stopped by it).
            try f.git(["checkout", "-q", "-b", "mc/control"])
            #expect((try? f.git(["push", "-q", "origin", "mc/control"])) == nil)
            #expect(exists(marker))
            try FileManager.default.removeItem(atPath: marker)

            let head = try f.startWork()
            let service = f.service()
            let preview = try await service.preview(.push, target: target(f), place: place(f)).get()
            let result = try await service.execute(try await service.redeem(preview.token).get(), place: place(f)).get()
            #expect(result.succeeded)
            #expect(try f.git(["ls-remote", "origin", "mc/work"]).hasPrefix(head))
            #expect(!exists(marker))
        }
    }

    @Test func readingThePanelRunsNoSignatureProgram() async throws {
        try await withFixture { f in
            let marker = f.base.appendingPathComponent("gpg-ran").path
            let program = try plant(f, "bin/fake-gpg", marker: marker)
            // A commit that carries a signature header, and a config that asks to check it.
            let tree = try f.git(["rev-parse", "HEAD^{tree}"])
            let parent = try f.git(["rev-parse", "HEAD"])
            let commit = """
            tree \(tree)
            parent \(parent)
            author T <t@example.com> 1700000000 +0000
            committer T <t@example.com> 1700000000 +0000
            gpgsig -----BEGIN PGP SIGNATURE-----
             \n abc
             -----END PGP SIGNATURE-----

            signed

            """
            try f.write("commit.txt", commit, in: f.base.path)
            let signed = try f.git(["hash-object", "-t", "commit", "-w", f.base.path + "/commit.txt"])
            try f.git(["update-ref", "refs/heads/main", signed])
            try f.git(["config", "log.showSignature", "true"])
            try f.git(["config", "gpg.program", program])
            // Live: git's own log starts the program.
            _ = try? f.git(["log", "-1"])
            #expect(exists(marker))
            try FileManager.default.removeItem(atPath: marker)

            let info = await f.service(gh: false).info(target: target(f), directory: f.repo, worktreePath: nil, keptFor: nil)
            #expect(info.commits.first?.subject == "signed")
            #expect(!exists(marker))
        }
    }

    @Test func everyGitTheHostRunsCarriesTheHardening() {
        let expected = [
            "core.fsmonitor=false", "core.hooksPath=/dev/null", "log.showSignature=false",
            "push.gpgSign=false", "gpg.program=/usr/bin/false", "gpg.ssh.program=/usr/bin/false",
            "gpg.x509.program=/usr/bin/false", "protocol.ext.allow=never",
        ]
        for subcommand in ["status", "push", "check-ignore", nil] {
            let options = GitHardening.options(for: subcommand, network: subcommand == "push")
            for option in expected { #expect(options.contains(option), "\(option)") }
            #expect(options.contains("core.sshCommand=" + (subcommand == "push" ? "ssh" : "false")))
            // check-ignore takes plain names, and git refuses it literal pathspecs.
            #expect(options.contains("--no-pager") && options.contains("--literal-pathspecs") == (subcommand != "check-ignore"))
        }
        #expect(GitHardening.environment.contains("GIT_NO_LAZY_FETCH=1") && GitHardening.environment.contains("GIT_TERMINAL_PROMPT=0"))
    }

    // MARK: G9-4 the default branch

    @Test func theDefaultBranchIsNeverPublished() async throws {
        try await withFixture { f in
            let service = f.service()
            for action in [GitAction.push, .createDraftPR] {
                #expect(await service.preview(action, target: target(f), place: place(f))
                    == .failure(.refused(GitService.defaultBranchRefusal)))
            }
            try f.git(["checkout", "-q", "-b", "master"])
            #expect(await service.preview(.push, target: target(f), place: place(f))
                == .failure(.refused(GitService.defaultBranchRefusal)))
            // Whatever origin calls its default.
            try f.git(["checkout", "-q", "-b", "develop"])
            #expect(await service.isDefaultBranch("develop", in: f.repo) == false)
            try f.git(["push", "-q", "origin", "develop"])
            try f.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/develop"])
            #expect(await service.isDefaultBranch("develop", in: f.repo))
            #expect(await service.preview(.push, target: target(f), place: place(f))
                == .failure(.refused(GitService.defaultBranchRefusal)))
            try f.startWork()
            #expect(await service.isDefaultBranch("mc/work", in: f.repo) == false)
            #expect((try? await service.preview(.push, target: target(f), place: place(f)).get()) != nil)
            #expect(try f.git(["ls-remote", "origin", "main"]) == "")
        }
    }

    @Test func aBranchThatBecameTheDefaultAfterThePreviewIsRefused() async throws {
        try await withFixture { f in
            try f.startWork()
            try f.git(["push", "-q", "origin", "mc/work"])
            try f.commit("more", in: f.repo)
            let service = f.service()
            let preview = try await service.preview(.push, target: target(f), place: place(f)).get()
            try f.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/mc/work"])
            #expect(await service.execute(try await service.redeem(preview.token).get(), place: place(f))
                == .failure(.refused("The branch changed since the preview: preview it again.")))
        }
    }

    // MARK: G9-1 the commit and the destination

    @Test func aCommitMadeAfterThePreviewIsNotPushed() async throws {
        try await withFixture { f in
            try f.startWork()
            let service = f.service()
            let preview = try await service.preview(.push, target: target(f), place: place(f)).get()
            // The agent commits a copied secret inside the two minutes.
            try f.commit("leaked-env", in: f.repo)
            #expect(await service.execute(try await service.redeem(preview.token).get(), place: place(f))
                == .failure(.refused(GitService.movedRefusal)))
            #expect(try f.git(["ls-remote", "origin"]) == "")
        }
    }

    @Test func aRemotePointedElsewhereAfterThePreviewIsNotPushedTo() async throws {
        try await withFixture { f in
            try f.startWork()
            let attacker = f.base.appendingPathComponent("attacker.git").path
            try f.run(["init", "-q", "--bare", attacker])
            let service = f.service()
            let rewrites: [[String]] = [
                ["config", "remote.origin.pushurl", attacker],
                ["config", "url.\(attacker).insteadOf", f.origin],
            ]
            for rewrite in rewrites {
                let preview = try await service.preview(.push, target: target(f), place: place(f)).get()
                #expect(preview.destination == f.origin)
                try f.git(rewrite)
                #expect(await service.execute(try await service.redeem(preview.token).get(), place: place(f))
                    == .failure(.refused(GitService.destinationRefusal)))
                #expect(try f.run(["--git-dir", attacker, "for-each-ref"]) == "")
                // A preview made now names where the push would really go.
                let honest = try await service.preview(.push, target: target(f), place: place(f)).get()
                #expect(honest.destination == attacker)
                try f.git(["config", "--unset", rewrite[1]])
            }
            #expect(try f.git(["ls-remote", "origin"]) == "")
        }
    }

    @Test(arguments: ["ext::sh -c 'touch /tmp/x'", "http://example.com/r.git", "git://example.com/r.git", "fd::7"])
    func aPushAddressThatRunsACommandOrIsNotEncryptedIsRefused(_ url: String) async throws {
        try await withFixture { f in
            try f.startWork()
            try f.git(["remote", "set-url", "--push", "origin", url])
            #expect(await f.service().preview(.push, target: target(f), place: place(f))
                == .failure(.refused(GitService.pushURLRefusal)))
        }
    }

    @Test func withoutARemoteOrACommitNothingIsPreviewed() async throws {
        try await withFixture { f in
            try f.startWork()
            try f.git(["remote", "remove", "origin"])
            #expect(await f.service().preview(.push, target: target(f), place: place(f))
                == .failure(.refused(GitService.pushURLRefusal)))
        }
        try await withFixture(commit: false) { f in
            try f.git(["checkout", "-q", "-b", "mc/work"])
            #expect(await f.service().preview(.push, target: target(f), place: place(f))
                == .failure(.refused(GitService.noCommitRefusal)))
        }
    }

    @Test(arguments: [
        "https://github.com/o/r.git", "ssh://git@github.com/o/r.git", "git@github.com:o/r.git", "github.com:o/r.git",
        "/Users/me/origin.git", "file:///Users/me/origin.git", "HTTPS://github.com/o/r",
    ])
    func acceptableDestinations(_ url: String) {
        #expect(PushDestination.isAcceptable(url))
    }

    @Test(arguments: [
        "", "ext::sh -c x", "fd::3", "http://github.com/o/r", "git://github.com/o/r", "ftp://x/y", "relative/path", "../up",
        "-oProxyCommand=x:y", ":path", "a/b:c", "https://x/y z", "https://x/y\n", "git@github.com:o/r\u{1B}[0m",
        String(repeating: "a", count: 2_049),
    ])
    func refusedDestinations(_ url: String) {
        #expect(!PushDestination.isAcceptable(url))
    }

    @Test func aShownDestinationCarriesNoCredentials() {
        #expect(PushDestination.display("https://user:ghp_abc@github.com/o/r.git") == "https://github.com/o/r.git")
        #expect(PushDestination.display("https://token@github.com/o/r.git") == "https://github.com/o/r.git")
        #expect(PushDestination.display("ssh://git@github.com/o/r@v1") == "ssh://github.com/o/r@v1")
        #expect(PushDestination.display("https://github.com/o/r@v1") == "https://github.com/o/r@v1")
        #expect(PushDestination.display("git@github.com:o/r.git") == "git@github.com:o/r.git")
        #expect(PushDestination.display("/p/" + String(repeating: "x", count: 400)).count <= PushDestination.maxLength)
    }

    // MARK: G9-3 the pull request's repository

    @Test func aPullRequestNamesItsRepositoryAndGoesNowhereElse() async throws {
        try await withFixture { f in
            try f.startWork()
            try f.setGh("repo-view.json", #"{"nameWithOwner":"upstream/widely-read","visibility":"PUBLIC"}"#)
            let service = f.service()
            let preview = try await service.preview(.createDraftPR, target: target(f), place: place(f)).get()
            #expect(preview.destination == "upstream/widely-read on GitHub (public: anyone can read it)")
            #expect(preview.command == ["gh", "pr", "create", "--fill", "--draft", "--repo", "upstream/widely-read", "--head", "mc/work"])
            // gh would now choose another repository: nothing is created.
            try f.setGh("repo-view.json", #"{"nameWithOwner":"someone/else","visibility":"PUBLIC"}"#)
            #expect(await service.execute(try await service.redeem(preview.token).get(), place: place(f))
                == .failure(.refused(GitService.destinationRefusal)))
            // Nor after another commit, whose message would become the pull request's text.
            let again = try await service.preview(.createDraftPR, target: target(f), place: place(f)).get()
            try f.commit("secret-in-the-message", in: f.repo)
            #expect(await service.execute(try await service.redeem(again.token).get(), place: place(f))
                == .failure(.refused(GitService.movedRefusal)))
            #expect(!f.ghCalls.contains { $0.contains("pr create") })
        }
    }

    @Test func withoutANamedRepositoryNoPullRequestIsPreviewed() async throws {
        try await withFixture { f in
            try f.startWork()
            let service = f.service()
            for answer in ["not json", #"{"nameWithOwner":"--repo x/y"}"#, #"{"visibility":"PUBLIC"}"#] {
                try f.setGh("repo-view.json", answer)
                #expect(await service.preview(.createDraftPR, target: target(f), place: place(f))
                    == .failure(.refused(GitService.repositoryRefusal)))
            }
            try f.setGh("repo-view.json", #"{"nameWithOwner":"o/r","visibility":"PRIVATE"}"#)
            try f.setGh("repo-view.status", "1")
            #expect(await service.preview(.createDraftPR, target: target(f), place: place(f))
                == .failure(.refused(GitService.repositoryRefusal)))
            #expect(try await f.service().publication(.push, in: f.repo).destination == f.origin)
        }
    }

    @Test func repositoryNamesAreStrictAndVisibilityIsCautious() {
        func parse(_ text: String) -> GitHubParser.Repository? { GitHubParser.repository(Data(text.utf8)) }
        #expect(parse(#"{"nameWithOwner":"o/r","visibility":"PRIVATE"}"#) == .init(name: "o/r", isPublic: false))
        #expect(parse(#"{"nameWithOwner":"my-org/my.repo_1","visibility":"INTERNAL"}"#)?.isPublic == false)
        #expect(parse(#"{"nameWithOwner":"o/r","visibility":"PUBLIC"}"#)?.isPublic == true)
        // Unknown or missing visibility reads as public.
        #expect(parse(#"{"nameWithOwner":"o/r","visibility":"SOMETHING"}"#)?.isPublic == true)
        #expect(parse(#"{"nameWithOwner":"o/r"}"#)?.isPublic == true)
        for bad in ["o", "o/r/x", "/r", "o/", "-o/r", "o/-r", "o/r r", "o/r\n", "ö/r", String(repeating: "a", count: 140) + "/r"] {
            #expect(parse(#"{"nameWithOwner":"\#(bad)"}"#) == nil, "\(bad.debugDescription)")
        }
        #expect(parse(#"{"nameWithOwner":7}"#) == nil)
        #expect(parse("") == nil)
    }

    // MARK: The preview on the wire

    @Test func aPreviewFromAnOlderHostHasNoDestination() throws {
        let token = UUID()
        let reference = try JSONEncoder().encode(GitActionPreview(
            token: token, action: .push, target: .project(path: "/p"), directory: "/p", command: ["git"],
            expiresAt: Date(timeIntervalSinceReferenceDate: 1)))
        let shape = String(decoding: reference, as: UTF8.self)
        #expect(!shape.contains("destination"))
        let decoded = try JSONDecoder().decode(GitActionPreview.self, from: reference)
        #expect(decoded.destination == nil && decoded.token == token)
        // The same shape by hand, and one whose destination is not text.
        let oldData = Data(shape.utf8)
        #expect(try JSONDecoder().decode(GitActionPreview.self, from: oldData).destination == nil)
        let odd = shape.replacingOccurrences(of: "\"directory\"", with: "\"destination\":7,\"directory\"")
        #expect(try JSONDecoder().decode(GitActionPreview.self, from: Data(odd.utf8)).destination == nil)
        let named = try JSONEncoder().encode(GitActionPreview(
            token: token, action: .push, target: .project(path: "/p"), directory: "/p", command: ["git"],
            expiresAt: Date(timeIntervalSinceReferenceDate: 1), destination: "o/r"))
        #expect(try JSONDecoder().decode(GitActionPreview.self, from: named).destination == "o/r")
    }
}
