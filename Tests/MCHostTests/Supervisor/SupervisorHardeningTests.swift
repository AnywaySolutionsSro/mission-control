import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// R1 security review, supervisor findings S1-1, S1-2 and S1-3: what a prompt-injected
/// model must not be able to read, spend or keep the host busy with.
@Suite struct SupervisorHardeningTests {
    private func link(_ project: TempProject, _ name: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: project.root.path + "/" + name, withDestinationPath: target)
    }

    // MARK: S1-1 the secret denylist

    @Test(arguments: [
        "prod.env", "trello.env", "local.ENV", ".git-credentials", ".git-credentials.bak", "Release.xcconfig",
        "AuthKey_ABC123.p8", "cert.p12", "cert.pfx", "upload.keystore", "id_ecdsa_sk", "id_ed25519_sk.pub", "id_dsa",
        "id_whatever", ".netrc", ".pgpass", "putty.ppk", "terraform.tfstate.backup", ".yarnrc.yml", "auth.json",
        ".dockercfg", ".vault-token", ".s3cfg", ".boto", "GoogleService-Info.plist", "google-services.json", "app.sqlite",
        "cache.db",
    ])
    func namesThatHoldSecretsAreNeverServed(_ name: String) throws {
        #expect(ProjectFiles.isSensitive(name))
        let project = try TempProject()
        defer { project.cleanup() }
        try project.write("config/" + name, "password=hunter2\n")
        let files = try #require(ProjectFiles(root: project.root))
        #expect(files.readFile("config/" + name, offset: nil, limit: nil) == .failure(.sensitive))
        // Neither listed nor searched.
        #expect(try files.listDirectory("config").get() == "(empty)")
        #expect(try files.search("hunter2", in: nil).get() == "(no matches)")
    }

    @Test func ordinarySourceFilesStayReadable() {
        for name in ["environment.swift", "envoy.yaml", "identity.swift", "valid_ids.txt", "database.md", "main.p8.md"] {
            #expect(!ProjectFiles.isSensitive(name), "\(name)")
        }
    }

    // MARK: S1-3 links out of the project, network volumes, unbounded work

    @Test func aLinkLeavingTheProjectIsRefusedBeforeAnythingIsResolved() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        // Nothing exists there: only a walk that reads the link itself can tell it leaves.
        try link(project, "docs", to: "/nonexistent-volume-\(UUID().uuidString)/x")
        try link(project, "up", to: "../../..")
        try link(project, "src/climb", to: "../../elsewhere")
        try link(project, "loop-a", to: "loop-b")
        try link(project, "loop-b", to: "loop-a")
        let files = try #require(ProjectFiles(root: project.root))
        for path in ["docs", "docs/notes.md", "up", "up/etc/hosts", "src/climb", "src/climb/x", "loop-a", "loop-a/x"] {
            #expect(files.readFile(path, offset: nil, limit: nil) == .failure(.outside), "\(path)")
            #expect(files.listDirectory(path) == .failure(.outside), "\(path)")
            #expect(files.search("x", in: path) == .failure(.outside), "\(path)")
        }
    }

    @Test func linksThatStayInsideStillResolve() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        try link(project, "absolute", to: project.root.path + "/src")
        try link(project, "src/back", to: "../README.md")
        try link(project, "chain", to: "absolute/./main.swift")
        let files = try #require(ProjectFiles(root: project.root))
        #expect(try files.readFile("absolute/main.swift", offset: 1, limit: 1).get() == "     1\tlet answer = 42")
        #expect(try files.readFile("src/back", offset: 1, limit: 1).get() == "     1\t# Demo")
        #expect(try files.readFile("chain", offset: 1, limit: 1).get() == "     1\tlet answer = 42")
        #expect(try files.readFile("src/../README.md", offset: 1, limit: 1).get() == "     1\t# Demo")
    }

    /// A link swapped in between the walk and the kernel's own resolution is still caught.
    @Test func aPathThatResolvesOutsideAfterTheWalkIsRefused() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let swapped = ProjectFiles(root: project.root, resolveLinks: { _ in "/etc/hosts" })
        let files = try #require(swapped)
        #expect(files.readFile("README.md", offset: nil, limit: nil) == .failure(.outside))
        #expect(files.search("x", in: "src") == .failure(.outside))
    }

    @Test func aFileThatCannotBeOpenedIsSkippedBySearch() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        try project.write("docs/locked.txt", "needle\n")
        try project.write("docs/open.txt", "needle\n")
        let locked = project.root.appendingPathComponent("docs/locked.txt").path
        chmod(locked, 0)
        defer { chmod(locked, 0o600) }
        let files = try #require(ProjectFiles(root: project.root))
        #expect(try files.search("needle", in: "docs").get() == "docs/open.txt:1: needle")
    }

    @Test func nothingIsReadFromANetworkVolume() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        // No MNT_LOCAL flag (an NFS or SMB mount), and a volume that cannot be asked.
        for flags: UInt32? in [0, UInt32(MNT_RDONLY), nil] {
            let made = ProjectFiles(root: project.root, mountFlags: { _ in flags })
            let files = try #require(made)
            #expect(files.readFile("README.md", offset: nil, limit: nil) == .failure(.network))
            #expect(files.listDirectory(".") == .failure(.network))
            #expect(files.search("answer", in: nil) == .failure(.network))
        }
        #expect(ProjectFiles.Failure.network.message == "refused: the path is on a network volume")
        #expect(PathGuard.isLocal(flags: UInt32(MNT_LOCAL) | UInt32(MNT_JOURNALED)))
        // The project's own volume is local, read through the real `statfs`.
        #expect(PathGuard.isLocal(flags: PathGuard.mountFlags(of: project.root.path)))
        #expect(PathGuard.mountFlags(of: "/nonexistent-\(UUID().uuidString)") == nil)
    }

    @Test func oneSearchReadsABoundedNumberOfBytes() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        for name in ["a", "b", "c", "d"] {
            try project.write("big/\(name).txt", String(repeating: "filler line\n", count: 100))
        }
        try project.write("big/z.txt", "needle\n")
        let bounded = try #require(ProjectFiles(root: project.root, maxSearchBytes: 2_000))
        // Two files of 1200 bytes pass the limit; the needle in the last file is never reached.
        #expect(try bounded.search("needle", in: "big").get() == ProjectFiles.searchStopped)
        let unbounded = try #require(ProjectFiles(root: project.root))
        #expect(try unbounded.search("needle", in: "big").get() == "big/z.txt:1: needle")
    }

    @Test func oneReplyRunsAtMostEightToolCalls() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let calls = (1...11).map { index -> JSONValue in
            .object([
                "type": .string("tool_use"), "id": .string("t\(index)"), "name": .string("search"),
                "input": .object(["pattern": .string("no-such-text-\(index)")]),
            ])
        }
        let http = FakeHTTP([.reply(Responses.message(calls, stop: "tool_use")), .reply(Responses.text("Done."))])
        let agent = SupervisorAgent(client: AnthropicClient(http: http), keys: FakeKeys())
        let task = SupervisorTask(
            kind: .summary, system: "s", user: "u", files: ProjectFiles(root: project.root)!,
            fence: UntrustedFence(nonce: "fixednonce"))
        #expect(await agent.run(task, gate: RecordingGate().gate) == .success(.text("Done.")))
        guard case .array(let messages)? = http.requests[1].json["messages"], case .array(let results)? = messages[2]["content"]
        else {
            Issue.record("no tool results")
            return
        }
        #expect(results.count == 11)
        let texts = results.map { $0["content"]?.stringValue ?? "" }
        #expect(texts.prefix(8).allSatisfy { $0.contains("(no matches)") })
        #expect(texts.suffix(3).allSatisfy { $0.contains(SupervisorTools.tooManyCalls) && !$0.contains("(no matches)") })
        #expect(results.suffix(3).allSatisfy { $0["is_error"] == .bool(true) })
        #expect(results.map { $0["tool_use_id"]?.stringValue } == (1...11).map { "t\($0)" })
    }

    // MARK: S1-2 the user's switch and limits

    @Test func switchedOffNoRunMessageSpendsAnything() async throws {
        let off = SupervisorBudgetConfig(
            SupervisorConfig(enabled: false, monthlyCapUSD: 200, warnUSD: 160, hardStopUSD: 190, billingDay: 1))
        try await withService(budget: off) { h in
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.openProject(projectPath: h.path), client: recorder.outbox)
            let idea = try h.idea()
            let runs: [ClientMessage] = [
                .refreshProjectSummary(projectPath: h.path),
                .requestIdeas(projectPath: h.path),
                .sendThreadMessage(projectPath: h.path, text: "Tell me more", ideaId: idea.id),
            ]
            for message in runs {
                _ = await h.service.handle(message, client: recorder.outbox)
                await h.service.waitForRuns()
            }
            // A key is stored, yet nothing reached the API and nothing was charged.
            #expect(h.http.requests.isEmpty)
            #expect(try h.ledgerRows().allSatisfy { $0.charged == 0 })
            #expect(await h.service.budgetSnapshot().state == .notConfigured)
            #expect(await h.service.budgetSnapshot().reason == "the supervisor is turned off")
        }
    }

    @Test func theUsersLowerHardStopIsTheOneEnforced() async throws {
        // Cap $50, hard stop $20: a fixed 95 % of the cap would allow $47.50.
        let config = SupervisorBudgetConfig(
            SupervisorConfig(enabled: true, monthlyCapUSD: 50, warnUSD: 10, hardStopUSD: 20, billingDay: 1))
        try await withService(budget: config) { h in
            try h.prefill(20)
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.openProject(projectPath: h.path), client: recorder.outbox)
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(h.http.requests.isEmpty)
            #expect(await h.service.budgetSnapshot().state == .stopped)
        }
    }
}
