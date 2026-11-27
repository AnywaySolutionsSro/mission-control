import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// F1 (host side), F4 and F10.
@Suite struct HostEngineFinalWaveTests {
    // MARK: F4 — why the rules asked

    @Test func anEscalationRecordsItsRule() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record) = try await pendingRequest(h, recorder)
            #expect(record.ruleReason == "git push")
            #expect(try h.store.decision(requestId: record.requestId)?.ruleReason == "git push")
            _ = await h.engine.handle(.decide(id: record.id, verdict: .deny, message: "not now"))
            let reply = await task.value
            // The user's message stays the reason sent back to Claude.
            #expect(reply.message == "not now")
            let resolved = try #require(try h.store.decision(requestId: record.requestId))
            #expect(resolved.ruleReason == "git push")
            #expect(resolved.reason == "not now")
        }
    }

    @Test func anUncoveredRequestSaysSo() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let envelope = h.permission(tool: "WebFetch", input: .object(["url": .string("https://example.com")]))
            let (task, record) = try await pendingRequest(h, recorder, envelope: envelope)
            #expect(record.ruleReason == HostEngine.undecidedReason)
            #expect(HostEngine.undecidedReason == "not covered by rules")
            task.cancel()
        }
    }

    @Test func anEditOutsideTheProjectSaysSo() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let envelope = h.permission(tool: "Write", input: .object(["file_path": .string("/private/tmp/x.txt"), "content": .string("hi")]))
            let (task, record) = try await pendingRequest(h, recorder, envelope: envelope)
            #expect(record.ruleReason == "edit outside project")
            task.cancel()
        }
    }

    // MARK: F10 — rule decisions are visible

    @Test func aRuleAllowedRequestIsAnnounced() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let envelope = h.permission(tool: "TodoWrite", input: .object([:]))
            #expect(await h.engine.handleHook(envelope).verdict == .allow)
            #expect(await recorder.waitFor { $0.contains { $0.resolvedDecision?.requestId == envelope.requestId.uuidString } })
            let resolved = try #require(recorder.events.compactMap(\.resolvedDecision).first)
            #expect(resolved.status == .allowed)
            #expect(resolved.decidedBy == .rule("read-only-tool"))
            #expect(resolved.ruleReason == nil)
            #expect(recorder.events.compactMap(\.createdDecision).isEmpty)
        }
    }

    @Test func snapshotsCarryTheLatestResolvedDecisions() async throws {
        try await withHarness { h in
            try h.addSession()
            for index in 0..<(HostEngine.maxSnapshotResolved + 5) {
                let at = Date(timeIntervalSince1970: 1_800_000_000 + Double(index))
                try h.store.insert(DecisionRecord(
                    id: UUID(), sessionId: "s-1", requestId: "r-\(index)", toolName: "Read", headline: "h", detail: "d",
                    status: .allowed, decidedBy: .rule("read-only-tool"), reason: nil, createdAt: at, decidedAt: at
                ))
            }
            let recorder = await h.subscribe()
            #expect(await recorder.waitFor { !$0.isEmpty })
            guard case .snapshot(_, let pending, let resolved, let version)? = recorder.events.first else {
                Issue.record("expected a snapshot first")
                return
            }
            #expect(HostEngine.maxSnapshotResolved == 50)
            #expect(pending.isEmpty)
            #expect(version == ProtocolVersion.current)
            #expect(resolved.count == 50)
            #expect(resolved.first?.requestId == "r-54")
            #expect(resolved.last?.requestId == "r-5")
            // Without their details, so they never crowd pending details out of the line.
            #expect(resolved.allSatisfy { $0.detail.isEmpty })
        }
    }

    // MARK: F1 — the detail shows everything, edits show their resolved path

    @Test func detailsUpTo16KiBAreSentWhole() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let command = "git push # " + String(repeating: "x", count: 16_000)
            let envelope = h.permission(input: .object(["command": .string(command)]))
            let (task, record) = try await pendingRequest(h, recorder, envelope: envelope)
            #expect(Headline.maxDetailBytes == 16_384)
            #expect(record.detail == command)
            #expect(!record.detailTruncated)
            task.cancel()
        }
    }

    @Test func aLongerDetailIsMarkedTruncated() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let envelope = h.permission(tool: "WebFetch", input: .object(["url": .string("https://x"), "prompt": .string(String(repeating: "y", count: 20_000))]))
            let (task, record) = try await pendingRequest(h, recorder, envelope: envelope)
            #expect(record.detailTruncated)
            #expect(record.detail.utf8.count <= Headline.maxDetailBytes)
            #expect(try h.store.decision(requestId: record.requestId)?.detailTruncated == true)
            task.cancel()
        }
    }

    @Test func anEditShowsTheResolvedTargetFirst() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let raw = h.projectPath + "/../../../.ssh/authorized_keys"
            let resolved = URL(fileURLWithPath: raw).standardized.path
            let envelope = h.permission(tool: "Edit", input: .object([
                "file_path": .string(raw), "old_string": .string("a"), "new_string": .string("ssh-ed25519 AAAA attacker"),
            ]))
            let (task, record) = try await pendingRequest(h, recorder, envelope: envelope)
            let lines = record.detail.components(separatedBy: "\n")
            #expect(lines.first == "Path: " + resolved)
            #expect(!resolved.contains(".."))
            #expect(record.detail.contains("new_string:\nssh-ed25519 AAAA attacker"))
            #expect(record.detail.contains("old_string:\na"))
            #expect(!record.detail.contains("file_path"))
            task.cancel()
        }
    }

    @Test func theHeadlineUsesTheResolvedPath() {
        let input = JSONValue.object(["file_path": .string("/tmp/../etc/passwd"), "content": .string("x")])
        #expect(Headline.make(toolName: "Write", input: input, project: "demo") == "demo · Write: /private/etc/passwd")
        #expect(Headline.detail(toolName: "Write", input: input).text == "Path: /private/etc/passwd\ncontent:\nx")
        let notebook = JSONValue.object(["notebook_path": .string("/tmp/n.ipynb"), "new_source": .string("print(1)"), "cell_id": .number(3)])
        #expect(Headline.detail(toolName: "NotebookEdit", input: notebook).text == "Path: /private/tmp/n.ipynb\ncell_id: 3\nnew_source:\nprint(1)")
    }

    @Test func anUnresolvableEditPathSaysSo() {
        for input in [JSONValue.object(["file_path": .string("relative.txt")]), .object([:]), .string("odd")] {
            #expect(Headline.make(toolName: "MultiEdit", input: input, project: "demo") == "demo · MultiEdit: (unresolvable)")
            #expect(Headline.detail(toolName: "MultiEdit", input: input).text.hasPrefix("Path: (unresolvable)"))
        }
    }

    @Test func otherToolsKeepTheirDetail() {
        #expect(Headline.detail(toolName: "Bash", input: .object(["command": .string("ls")])) == .init(text: "ls", truncated: false))
        let fetch = Headline.detail(toolName: "WebFetch", input: .object(["url": .string("https://a/b")]))
        #expect(fetch == .init(text: #"{"url":"https://a/b"}"#, truncated: false))
    }
}
