import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// ZF1 (Z0 M-1, M-4): a model change writes only the model and effort, and a restart, a
/// switch into bypass or an added folder needs its stop proven before anything starts again.
@Suite(.timeLimit(.minutes(1))) struct RestartProofTests {
    private static let other = "66666666-6666-4666-8666-666666666666"

    private func start(_ h: LifecycleHarness) async throws -> String {
        let before = Set(try h.store.sessions().map(\.id))
        #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .claude)).isStarted)
        return try #require(try h.store.sessions().first { !before.contains($0.id) }?.id)
    }

    // MARK: M-1

    @Test func aModelChangeKeepsAConversationStoredWhileItWaited() async throws {
        let drivers = ComposeDrivers()
        try await withLifecycle(drivers: drivers.drivers) { h in
            let id = try await start(h)
            let store = h.store
            // The first message's conversation is stored while the agent takes the model.
            drivers.last?.duringApply = {
                try? store.saveLaunch(SessionLaunch(sessionId: id, conversationId: Self.other, model: nil, effort: nil, launchedVersion: "2.1.332"))
            }
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "opus", effort: "high")).isEmpty)
            #expect(try h.launch(id) == SessionLaunch(
                sessionId: id, conversationId: Self.other, model: "opus", effort: "high", launchedVersion: "2.1.332"))
            drivers.last?.duringApply = nil
            // A part that is not given is not written.
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: nil, effort: "low")).isEmpty)
            #expect(try h.launch(id)?.model == "opus")
            #expect(try h.launch(id)?.effort == "low")
        }
    }

    @Test func aModelThatCannotBeStoredLeavesTheStoredLaunchAsItWas() async throws {
        let drivers = ComposeDrivers()
        try await withLifecycle(drivers: drivers.drivers) { h in
            let id = try await start(h)
            let before = try h.launch(id)
            let store = h.store
            drivers.last?.duringApply = { try? store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone") }
            _ = await h.engine.handle(.setSessionModel(sessionId: id, model: "opus", effort: nil))
            try h.store.rawDatabase.execute("ALTER TABLE gone RENAME TO sessions")
            #expect(try h.launch(id) == before)
            #expect(before?.model == nil)
        }
    }

    // MARK: M-4

    @Test func aRestartWhoseStopIsNotProvenStartsNothing() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        try #require(rig.agents.last(of: id)?.transport).failureValue = .stopTimedOut
        let launches = rig.agents.all.count
        let session = try #require(try rig.store.sessions().first { $0.id == id })
        await #expect(throws: AgentFailure.refused(HostEngine.notStoppedCode)) { try await host.engine.restart(session) }
        #expect(rig.agents.all.count == launches)
        #expect(await host.engine.isUnreachable(id))
    }

    @Test func aSwitchIntoBypassWhoseStopIsNotProvenIsNotStored() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        let stub = try #require(rig.agents.last(of: id))
        stub.applyFailure = .unsupported("bypass needs a launch")
        try #require(stub.transport).failureValue = .stopTimedOut
        let launches = rig.agents.all.count
        #expect(await host.engine.handle(.setSessionMode(sessionId: id, mode: .bypass)) != [])
        #expect(rig.agents.all.count == launches)
        #expect(try rig.store.sessions().first { $0.id == id }?.permissionMode == .rules)
    }

    @Test func aFolderWhoseStopIsNotProvenIsNotGiven() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        try #require(rig.agents.last(of: id)?.transport).failureValue = .stopTimedOut
        let launches = rig.agents.all.count
        let add = ClientMessage.runCommand(sessionId: id, command: .addDirectory(path: rig.project))
        #expect(await host.engine.handle(add) == [.error(HostEngine.commandFailure(.refused(HostEngine.notStoppedCode)))])
        #expect(rig.agents.all.count == launches)
        // Once the agent is found gone the folder is given, as asked again.
        rig.brokers.entries = []
        let reply = await host.engine.handle(add)
        #expect(reply.count == 1)
        #expect(rig.agents.all.count == launches + 1)
        #expect(rig.agents.last(of: id)?.spec.extraDirectories.count == 1)
    }
}
