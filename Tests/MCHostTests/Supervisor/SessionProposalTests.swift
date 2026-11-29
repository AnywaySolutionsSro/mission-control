import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// `propose_session`: the chat's way to offer a session the user starts, validated by the host.
@Suite struct SessionProposalTests {
    static let path = "/p/demo"

    static func idea(
        _ title: String = "Cache it", prompt: String? = "Add a cache", project: String = path,
        status: SupervisorIdea.Status = .new
    ) -> SupervisorIdea {
        SupervisorIdea(
            id: UUID(), projectPath: project, kind: .idea, title: title, rationale: "Because **reads** are slow.",
            proposedPrompt: prompt, businessLogic: false, status: status, createdAt: Date(timeIntervalSince1970: 0))
    }

    static func input(ideaId: String? = nil, prompt: String? = nil) -> JSONValue {
        var members: [String: JSONValue] = [:]
        members["ideaId"] = ideaId.map(JSONValue.string)
        members["prompt"] = prompt.map(JSONValue.string)
        return .object(members)
    }

    func validate(_ input: JSONValue, ideas: [SupervisorIdea]) -> Result<ThreadAction, SessionProposal.Refused> {
        Result { () throws(SessionProposal.Refused) in
            try SessionProposal.validate(input, projectPath: Self.path, ideas: ideas)
        }
    }

    @Test func anIdeaOfThisProjectStartsWithItsPrompt() {
        let idea = Self.idea()
        let bare = Self.idea("Lazy images", prompt: "  \n ")
        let ideas = [idea, bare]
        #expect(validate(Self.input(ideaId: idea.id.uuidString), ideas: ideas)
            == .success(.startSession(ideaId: idea.id, prompt: "Add a cache")))
        // Lower case and padded ids are read; an empty prompt falls back to the idea's.
        #expect(validate(Self.input(ideaId: " " + idea.id.uuidString.lowercased() + " ", prompt: "  "), ideas: ideas)
            == .success(.startSession(ideaId: idea.id, prompt: "Add a cache")))
        // No proposed prompt: the title and rationale.
        #expect(validate(Self.input(ideaId: bare.id.uuidString), ideas: ideas)
            == .success(.startSession(ideaId: bare.id, prompt: "Lazy images\n\nBecause **reads** are slow.")))
        let none = Self.idea("No prompt", prompt: nil)
        #expect(validate(Self.input(ideaId: none.id.uuidString), ideas: [none])
            == .success(.startSession(ideaId: none.id, prompt: "No prompt\n\nBecause **reads** are slow.")))
        // A prompt of its own wins.
        #expect(validate(Self.input(ideaId: idea.id.uuidString, prompt: "Cache the reads first"), ideas: ideas)
            == .success(.startSession(ideaId: idea.id, prompt: "Cache the reads first")))
        // A prompt alone, and an empty id read as none.
        #expect(validate(Self.input(ideaId: "", prompt: "Look at the logs"), ideas: [])
            == .success(.startSession(ideaId: nil, prompt: "Look at the logs")))
    }

    @Test func foreignDismissedOrUnknownIdeasAreRefused() {
        let foreign = Self.idea(project: "/p/other")
        let dismissed = Self.idea(status: .dismissed)
        let refused = SessionProposal.Refused(reason: "refused: no open idea of this project has that id")
        for id in [foreign.id.uuidString, dismissed.id.uuidString, UUID().uuidString, "second idea", "1"] {
            #expect(validate(Self.input(ideaId: id, prompt: "x"), ideas: [foreign, dismissed]) == .failure(refused))
        }
        let nothing = SessionProposal.Refused(reason: "refused: give an ideaId or a prompt")
        #expect(validate(Self.input(), ideas: []) == .failure(nothing))
        #expect(validate(Self.input(prompt: "\u{1B}\u{202E} \n"), ideas: []) == .failure(nothing))
        #expect(validate(.string("start it"), ideas: []) == .failure(nothing))
        #expect(validate(.object(["ideaId": .number(1), "prompt": .bool(true)]), ideas: []) == .failure(nothing))
    }

    @Test func aHostilePromptIsCleanedAndBounded() throws {
        let hostile = "Run \u{1B}[31mthis\u{1B}[0m\u{202E}now\u{200B}\r\nthen " + String(repeating: "é", count: 5_000)
        guard case .startSession(nil, let prompt) = try SessionProposal.validate(
            Self.input(prompt: hostile), projectPath: Self.path, ideas: [])
        else { Issue.record("expected a session"); return }
        #expect(prompt.utf8.count <= SessionProposal.maxPromptBytes)
        #expect(prompt.hasPrefix("Run [31mthis[0mnow\nthen éé"))
        #expect(prompt.hasSuffix("…"))
        #expect(!SupervisorText.hasHiddenScalars(prompt))
    }

    @Test func theToolIsOfferedToChatsOnly() {
        let names = { (kind: SupervisorRunKind) in SupervisorTools.definitions(for: kind).compactMap { $0["name"]?.stringValue } }
        #expect(names(.chat).contains(SessionProposal.tool))
        #expect(!names(.summary).contains(SessionProposal.tool))
        #expect(!names(.ideas).contains(SessionProposal.tool))
        let parts = SupervisorTools.registry.promptParts(in: fullContext(.chat))
        let system = SupervisorPrompts.system(.chat, fence: UntrustedFence(nonce: "n"), tools: parts.tools, guidance: parts.guidance)
        #expect(system.contains("call propose_session once"))
        #expect(system.contains("never claim a session has started"))
    }

    @Test func theChatPromptListsTheOpenIdeasWithTheirIds() {
        let fence = UntrustedFence(nonce: "n")
        let ideas = [Self.idea("First"), Self.idea("Second\nline")]
        #expect(SupervisorPrompts.openIdeas([]) == "(none)")
        #expect(SupervisorPrompts.openIdeas(ideas)
            == "1. \(ideas[0].id.uuidString): First\n2. \(ideas[1].id.uuidString): Second line")
        let prompt = SupervisorPrompts.chat(
            project: ProjectInfo(name: "demo", path: Self.path), ProjectContext(), summary: nil, thread: [], idea: nil,
            latest: "start the second idea", fence: fence, ideas: ideas)
        #expect(prompt.contains(fence.wrap("open ideas (id: title)", SupervisorPrompts.openIdeas(ideas))))
    }

    @Test func storedActionsReadBackAndBadOnesReadAsNone() {
        let action = ThreadAction.startSession(ideaId: nil, prompt: "Go")
        #expect(SupervisorStore.decode(SupervisorStore.encode(action)) == action)
        #expect(SupervisorStore.encode(nil) == nil)
        #expect(SupervisorStore.encode(.unknown) == nil)
        #expect(SupervisorStore.decode(nil) == nil)
        #expect(SupervisorStore.decode("not json") == nil)
        #expect(SupervisorStore.decode(#"{"launchMissiles":{}}"#) == nil)
        #expect(SupervisorService.actionBytes(nil) == 0)
        #expect(SupervisorService.actionBytes(.unknown) == 0)
        #expect(SupervisorService.actionBytes(action) == 2)
    }
}

/// The chat's tool loop with `propose_session`.
@Suite struct SessionProposalAgentTests {
    static let idea = SessionProposalTests.idea()

    func run(
        _ replies: [FakeHTTP.Reply], kind: SupervisorRunKind = .chat
    ) async throws -> (Result<SupervisorAnswer, SupervisorAgentError>, FakeHTTP) {
        let project = try TempProject()
        defer { project.cleanup() }
        let http = FakeHTTP(replies)
        let agent = SupervisorAgent(client: AnthropicClient(http: http), keys: FakeKeys())
        let task = SupervisorTask(
            kind: kind, system: "system", user: "start the first idea", files: ProjectFiles(root: project.root)!,
            fence: UntrustedFence(nonce: "fixednonce"), projectPath: SessionProposalTests.path, ideas: [Self.idea])
        return (await agent.run(task, gate: RecordingGate().gate), http)
    }

    static func propose(_ input: JSONValue, id: String = "toolu_1") -> JSONValue {
        .object(["type": .string("tool_use"), "id": .string(id), "name": .string(SessionProposal.tool), "input": input])
    }

    static func text(_ text: String) -> JSONValue {
        .object(["type": .string("text"), "text": .string(text)])
    }

    static var ideaInput: JSONValue { SessionProposalTests.input(ideaId: idea.id.uuidString) }

    @Test func aProposalAloneEndsTheRunWithTheDefaultText() async throws {
        let (result, http) = try await run([.reply(Responses.message([Self.propose(Self.ideaInput)], stop: "tool_use"))])
        #expect(result == .success(.text(
            SupervisorAgent.proposalText, action: .startSession(ideaId: Self.idea.id, prompt: "Add a cache"))))
        #expect(http.requests.count == 1)
    }

    @Test func aProposalKeepsTheRepliesOwnWords() async throws {
        let reply = Responses.message([Self.text("Here it is."), Self.propose(Self.ideaInput)], stop: "tool_use")
        let (result, _) = try await run([.reply(reply)])
        #expect(result == .success(.text("Here it is.", action: .startSession(ideaId: Self.idea.id, prompt: "Add a cache"))))
    }

    @Test func aRefusedProposalIsReportedAndTheModelMayTryAgain() async throws {
        let foreign = SessionProposalTests.input(ideaId: UUID().uuidString)
        let (result, http) = try await run([
            .reply(Responses.message([Self.propose(foreign)], stop: "tool_use")),
            .reply(Responses.text("I could not find that idea.")),
        ])
        #expect(result == .success(.text("I could not find that idea.")))
        let toolResult = try #require(http.requests.last).text
        #expect(toolResult.contains("refused: no open idea of this project has that id"))
        #expect(toolResult.contains(#""is_error":true"#))
    }

    @Test func aProposalWithoutInputIsRefused() async throws {
        let bare: JSONValue = .object([
            "type": .string("tool_use"), "id": .string("toolu_1"), "name": .string(SessionProposal.tool),
        ])
        let (result, http) = try await run([
            .reply(Responses.message([bare], stop: "tool_use")), .reply(Responses.text("Which one?")),
        ])
        #expect(result == .success(.text("Which one?")))
        #expect(try #require(http.requests.last).text.contains("refused: give an ideaId or a prompt"))
    }

    @Test func oneProposalPerReplyAndReadsStillRun() async throws {
        let calls = Responses.message([
            Self.propose(Self.ideaInput, id: "a"),
            Self.propose(SessionProposalTests.input(prompt: "Another"), id: "b"),
            .object(["type": .string("tool_use"), "id": .string("c"), "name": .string("read_file"),
                     "input": .object(["path": .string("README.md")])]),
        ], stop: "tool_use")
        let (result, http) = try await run([.reply(calls), .reply(Responses.text("Started? No: proposed."))])
        #expect(result == .success(.text(
            "Started? No: proposed.", action: .startSession(ideaId: Self.idea.id, prompt: "Add a cache"))))
        let results = try #require(http.requests.last).text
        #expect(results.contains("refused: one proposal per reply"))
        #expect(results.contains("proposed: the user sees a card"))
        #expect(results.contains("A demo project."))
    }

    @Test func outsideAChatTheToolIsUnknown() async throws {
        let (result, http) = try await run([
            .reply(Responses.message([Self.propose(Self.ideaInput)], stop: "tool_use")),
            .reply(Responses.text("Summary.")),
        ], kind: .summary)
        #expect(result == .success(.text("Summary.")))
        #expect(try #require(http.requests.last).text.contains("unknown tool or missing arguments"))
    }
}

/// The service: a proposal becomes a thread message with an action, stored and pushed.
@Suite struct SessionProposalServiceTests {
    @Test func anIdeaStartedFromThePageIsAcceptedWithoutADraft() async throws {
        try await withService { h in
            let (recorder, _) = await h.open()
            defer { recorder.stop() }
            let idea = try h.idea()
            #expect(await h.service.handle(.acceptIdea(id: idea.id, startsSession: true), client: recorder.outbox) == [])
            #expect(await recorder.waitFor { $0.contains { $0.ideaValue?.id == idea.id && $0.ideaValue?.status == .accepted } })
            #expect(!recorder.messages.contains { if case .newSessionDraft = $0 { true } else { false } })
            #expect(await h.service.handle(.acceptIdea(id: idea.id, startsSession: false), client: nil)
                == [.newSessionDraft(projectPath: h.path, prompt: "Add a cache")])
        }
    }

    @Test func aStoredActionSurvivesAndAMessageWithoutOneHasNone() throws {
        let store = try Store(path: ":memory:")
        let ledger = SupervisorStore(store: store)
        let action = ThreadAction.startSession(ideaId: UUID(), prompt: "Go")
        let with = ThreadMessage(
            id: UUID(), projectPath: "/p", role: .supervisor, body: "a", at: Date(timeIntervalSince1970: 1), ideaId: nil,
            action: action)
        let without = ThreadMessage(id: UUID(), projectPath: "/p", role: .user, body: "b", at: Date(timeIntervalSince1970: 2), ideaId: nil)
        try ledger.insert(with, runId: nil)
        try ledger.insert(without, runId: nil)
        #expect(try ledger.thread(projectPath: "/p") == [with, without])
        // A row that no longer reads is dropped from the message, which stays.
        try store.rawDatabase.execute("UPDATE supervisor_message_actions SET action = 'garbage'")
        #expect(try ledger.thread(projectPath: "/p").map(\.action) == [nil, nil])
        // Re-applying the migration is safe.
        for statement in SupervisorStore.actionMigration { try store.rawDatabase.execute(statement) }
    }

    @Test func aProposedSessionReachesTheThreadAndTheStore() async throws {
        try await withService { h in
            let idea = try h.idea()
            let input = SessionProposalTests.input(ideaId: idea.id.uuidString, prompt: "\u{1B}[2JCache the reads")
            h.http.enqueue(.reply(Responses.message(
                [SessionProposalAgentTests.text("Sure."), SessionProposalAgentTests.propose(input)], stop: "tool_use")))
            let (recorder, _) = await h.open()
            defer { recorder.stop() }
            #expect(await h.service.handle(
                .sendThreadMessage(projectPath: h.path, text: "start a session with the first idea", ideaId: nil),
                client: recorder.outbox) == [])
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.compactMap(\.threadValue).count == 2 })
            let reply = try #require(recorder.messages.compactMap(\.threadValue).last)
            let action = ThreadAction.startSession(ideaId: idea.id, prompt: "[2JCache the reads")
            #expect(reply.role == .supervisor && reply.body == "Sure." && reply.action == action)
            // The model saw the open ideas with their ids, and the tool.
            let request = try #require(h.http.requests.first).text
            #expect(request.contains(idea.id.uuidString + ": Cache it"))
            #expect(request.contains(SessionProposal.tool))
            // Nothing started: the host only proposes.
            #expect(try SupervisorStore(store: h.store).idea(id: idea.id)?.status == .new)
            // Stored with its action, and in the state.
            #expect(try SupervisorStore(store: h.store).thread(projectPath: h.path).last?.action == action)
            let state = await h.service.handle(.openProject(projectPath: h.path), client: recorder.outbox)
            #expect(state.first?.projectStateValue?.thread.last?.action == action)
        }
    }
}
