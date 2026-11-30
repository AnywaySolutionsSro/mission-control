import Foundation
import Testing
@testable import MCProtocol

/// A5: the assistant's messages on the wire, the feature that gates them, and the board's lines.
@Suite struct AssistantMessagesTests {
    static let id = UUID(uuidString: "00000000-0000-0000-0000-0000000000A5")!
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static let goal = Goal(id: id, title: "Ship the board", projectPath: "/p/demo", status: .active, follows: true, createdAt: at)
    static let brief = SessionBrief(
        title: "Plan it", prompt: "Write the plan", workflow: .plan, agent: .claude, model: nil, effort: nil, mode: .plan,
        isolation: .sameCheckout, stepId: id)!

    static let clientMessages: [ClientMessage] = [
        .openBoard, .closeBoard, .saveGoal(goal), .setStep(id: id, status: .done), .removeGoal(id: id),
        .followGoal(id: id, on: false), .actOnProposal(id: id, selection: [0, 2], proof: nil), .actOnProposal(id: id),
        .dismissProposalRecord(id: id), .editNote(id: id, text: "We ship on Fridays"), .confirmNote(id: id),
    ]

    @Test func everyNewMessageRoundTrips() throws {
        for message in Self.clientMessages {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
        }
        let plan = GoalWithSteps(goal: Self.goal, steps: [])
        let proposal = SupervisorProposal(id: Self.id, messageId: Self.id, action: .startBrief(Self.brief), state: .open)
        let note = SupervisorNote(id: Self.id, projectPath: "", text: "Prefer short commits", createdAt: Self.at, scope: .global)
        let server: [ServerMessage] = [
            .boardState([plan]), .goalUpdated(plan), .goalRemoved(Self.id), .proposalUpdated(proposal),
            .proposalUpdated(proposal.with(state: .done, doneBy: .user)), .globalNotes([note]),
            .newSessionDraft(projectPath: "/p/demo", prompt: "Write the plan", brief: Self.brief,
                             origin: StartOrigin(proposal: Self.id, brief: 1)),
        ]
        for message in server {
            #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(message)) == message)
        }
    }

    @Test func aDraftAndAnOriginFromAnOlderPeerReadAsBefore() throws {
        let draft = Data(#"{"newSessionDraft":{"projectPath":"/p","prompt":"x"}}"#.utf8)
        #expect(try LineCodec.decode(ServerMessage.self, from: draft) == .newSessionDraft(projectPath: "/p", prompt: "x"))
        let origin = Data(#"{"proposalId":"\#(Self.id.uuidString)"}"#.utf8)
        let decoded = try JSONDecoder().decode(StartOrigin.self, from: origin)
        #expect(decoded == StartOrigin(proposal: Self.id))
        #expect(decoded.briefIndex == nil)
    }

    @Test func anOlderPeerSkipsTheNewLines() throws {
        // What a newer peer sends that this one does not know is skipped, never fatal.
        let newer = Data(#"{"openBoardV2":{}}"#.utf8)
        #expect(try LineCodec.decodeKnown(ClientMessage.self, from: newer) == nil)
        #expect(try LineCodec.decodeKnown(ServerMessage.self, from: Data(#"{"boardStateV2":{"_0":[]}}"#.utf8)) == nil)
    }

    @Test func anOlderHostIgnoresTheFeature() throws {
        #expect(HostFeature.current.contains(.supervisorAssistant))
        for message in Self.clientMessages {
            #expect(message.requiredFeature == .supervisorAssistant)
            #expect(!message.isServed(by: []))
            #expect(!message.isServed(by: [.ping, .structuredSessions]))
            #expect(message.isServed(by: [.supervisorAssistant]))
        }
        // The later requests need `assistantEdits`: a host of the first assistant does not serve them.
        let brief = SessionBrief(
            title: "t", prompt: "p", workflow: .free, agent: nil, model: nil, effort: nil, mode: .rules, isolation: .sameCheckout,
            stepId: nil)!
        for message in [ClientMessage.orderGoals(ids: [UUID()]), .reviseBrief(proposalId: UUID(), brief: 0, revised: brief)] {
            #expect(message.requiredFeature == .assistantEdits)
            #expect(!message.isServed(by: [.supervisorAssistant]) && message.isServed(by: [.assistantEdits]))
            #expect(message.errorSubject.itemId != nil)
        }
        #expect(ClientMessage.orderGoals(ids: []).errorSubject.itemId == nil)
        // The memory view's list needs `memoryView`: an assistant host without it is not asked.
        for message in [ClientMessage.openMemory, .closeMemory] {
            #expect(message.requiredFeature == .memoryView)
            #expect(!message.isServed(by: [.supervisorAssistant, .assistantEdits]) && message.isServed(by: [.memoryView]))
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
        }
        let notes = ServerMessage.memoryNotes(notes: [SupervisorNote(id: Self.id, projectPath: "", text: "Tabs", createdAt: Self.at)], more: 2)
        #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(notes)) == notes)
        // A brief's content hashes the same however it is built, and a batch's list depends on order.
        let other = SessionBrief(
            title: "u", prompt: "p", workflow: .free, agent: nil, model: nil, effort: nil, mode: .rules, isolation: .sameCheckout,
            stepId: nil)!
        let id = UUID()
        #expect(PresenceStatement.startBriefs(proposalId: id, rows: [0, 1], contents: [brief, other])
            != PresenceStatement.startBriefs(proposalId: id, rows: [0, 1], contents: [other, brief]))
        #expect(StartOrigin(proposal: id, brief: 1).with(batch: [1, 0]) == StartOrigin(proposal: id, brief: 1, batch: [1, 0]))
        // The messages an older host already serves need nothing.
        #expect(ClientMessage.openSupervisor.requiredFeature == nil)
        #expect(ClientMessage.addSupervisorNote(projectPath: "/p", text: "x").isServed(by: []))
        // A snapshot without the feature announces none of it, so a client sends no board request.
        let older = Data(#"{"event":{"_0":1,"_1":{"snapshot":{"features":["ping","linkAck"]}}}}"#.utf8)
        let announced = try #require(HostFeature.announced(in: older))
        #expect(!ClientMessage.openBoard.isServed(by: announced))
    }

    @Test func theNewMessagesNameTheirSubject() {
        let id = Self.id.uuidString
        #expect(ClientMessage.actOnProposal(id: Self.id).errorSubject
            == HostErrorSubject(request: RequestName.actOnProposal, itemId: id))
        #expect(ClientMessage.saveGoal(Self.goal).errorSubject
            == HostErrorSubject(request: RequestName.saveGoal, path: "/p/demo", itemId: id))
        #expect(ClientMessage.editNote(id: Self.id, text: "x").errorSubject
            == HostErrorSubject(request: RequestName.editNote, itemId: id))
        for message in [ClientMessage.setStep(id: Self.id, status: .todo), .removeGoal(id: Self.id), .followGoal(id: Self.id, on: true),
                        .dismissProposalRecord(id: Self.id), .confirmNote(id: Self.id)] {
            #expect(message.errorSubject.itemId == id)
        }
        #expect(ClientMessage.openBoard.errorSubject == HostErrorSubject(request: "openBoard"))
    }

    // MARK: The board's lines

    /// A goal at the limits: a 120-byte title, 40 steps each with a 500-byte note that needs
    /// escaping, a session id and every other step as a dependency.
    static func fullGoal(_ index: Int) -> GoalWithSteps {
        let goalId = UUID()
        let ids = (0..<BoardLimits.steps).map { _ in UUID() }
        let title = String(repeating: "\"", count: BoardLimits.titleBytes)
        let steps = ids.enumerated().map { order, id in
            GoalStep(
                id: id, goalId: goalId, order: order, title: title, note: String(repeating: "\\", count: BoardLimits.noteBytes),
                workflow: .implement, dependsOn: ids.filter { $0 != id }, manual: .todo,
                sessionId: String(repeating: "s", count: BoardLimits.idBytes), derived: .running)
        }
        return GoalWithSteps(
            goal: Goal(id: goalId, title: "Goal \(index)", projectPath: "/p/" + String(repeating: "d", count: 200), status: .active,
                       follows: false, createdAt: at, revision: Int.max),
            steps: steps)
    }

    @Test func boardStateFitsOneProtocolLine() throws {
        let small = (0..<3).map { GoalWithSteps(goal: Goal(id: UUID(), title: "G\($0)", projectPath: nil, status: .active,
                                                             follows: false, createdAt: Self.at), steps: []) }
        #expect(BoardWire.messages(small) == [.boardState(small)])
        #expect(BoardWire.messages([]) == [.boardState([])])

        let full = (0..<BoardLimits.goals).map(Self.fullGoal) + small
        let lines = BoardWire.messages(full)
        guard case .boardState(let first)? = lines.first else { Issue.record("no board state"); return }
        #expect(try LineCodec.encode(lines[0]).count <= BoardWire.maxStateBytes)
        // Every goal travels once, in order: those that did not fit, each on a line of its own.
        let rest = lines.dropFirst().compactMap { message -> GoalWithSteps? in
            guard case .goalUpdated(let goal) = message else { return nil }
            return goal
        }
        #expect(rest.count == lines.count - 1)
        #expect(first + rest == full)
        for line in lines.dropFirst() {
            #expect(try LineCodec.encode(line).count <= LineCodec.maxLineBytes)
        }
    }

    /// A goal or a note too large for any line (only a peer that broke `BoardLimits` makes
    /// one) never goes in the state line: it counts as too large, and what follows it waits.
    @Test func whatCannotBeEncodedInALineIsNeverPacked() {
        let huge = String(repeating: "x", count: LineCodec.maxLineBytes)
        let small = GoalWithSteps(goal: Self.goal, steps: [])
        let big = GoalWithSteps(
            goal: Goal(id: UUID(), title: huge, projectPath: nil, status: .active, follows: false, createdAt: Self.at), steps: [])
        #expect(BoardWire.messages([small, big, small]) == [.boardState([small]), .goalUpdated(big), .goalUpdated(small)])
        let note = SupervisorNote(id: Self.id, projectPath: "", text: "Prefer short commits", createdAt: Self.at, scope: .global)
        let bigNote = SupervisorNote(id: UUID(), projectPath: "", text: huge, createdAt: Self.at, scope: .global)
        #expect(MemoryWire.message([note, bigNote, note]) == .memoryNotes(notes: [note], more: 2))
    }
}
