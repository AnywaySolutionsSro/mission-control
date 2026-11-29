import Foundation
import Testing
@testable import MCHost

@Suite struct SessionRegistryTests {
    private func pump() -> Task<Void, Never> { Task {} }

    @Test func aSessionHasAtMostOneLiveAgent() throws {
        var registry = SessionRegistry()
        let (first, second) = (StubAgent(), StubAgent())
        try registry.insert(first, pump: pump(), for: "a")
        #expect(throws: RegistryError.alreadyRunning) { try registry.insert(second, pump: pump(), for: "a") }
        #expect(registry.session("a") as? StubAgent === first)
        #expect(registry.session("b") == nil)
        #expect(registry.liveIds == ["a"])
        #expect(registry.count == 1)
    }

    @Test func removingReturnsTheAgentAndItsPumpOnce() throws {
        var registry = SessionRegistry()
        let stub = StubAgent()
        let task = pump()
        try registry.insert(stub, pump: task, transport: NoTransport(), for: "a")
        #expect(registry.transport("a") is NoTransport)
        let taken = registry.remove("a")
        let removed = try #require(taken)
        #expect(removed.0 as? StubAgent === stub)
        #expect(removed.1 == task)
        let again = registry.remove("a")
        #expect(again == nil)
        #expect(registry.transport("a") == nil)
        #expect(registry.liveIds.isEmpty)
        // The session can have an agent again.
        try registry.insert(StubAgent(), pump: pump(), for: "a")
    }

    @Test func aConversationHasAtMostOneLiveSession() throws {
        var registry = SessionRegistry()
        try registry.insert(StubAgent(), pump: pump(), for: "a")
        try registry.insert(StubAgent(), pump: pump(), for: "b")
        let conversation = "AAAAAAAA-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        try registry.bind(conversation: conversation, to: "a")
        #expect(registry.holder(of: conversation.lowercased()) == "a")
        #expect(registry.conversation(of: "a") == conversation.lowercased())
        // Whatever the case of the id, and again for the session that holds it.
        #expect(throws: RegistryError.conversationInUse) { try registry.bind(conversation: conversation.uppercased(), to: "b") }
        try registry.bind(conversation: conversation, to: "a")
        #expect(registry.conversation(of: "b") == nil)
        // Nor may a new agent be registered on a conversation that is held.
        #expect(throws: RegistryError.conversationInUse) {
            try registry.insert(StubAgent(), pump: pump(), generation: 7, conversation: conversation.uppercased(), for: "c")
        }
        #expect(registry.session("c") == nil)
        try registry.insert(StubAgent(), pump: pump(), generation: 7, conversation: "free", for: "c")
        #expect(registry.generation(of: "c") == 7 && registry.generation(of: "a") == 0 && registry.generation(of: "zz") == nil)
        #expect(HostEngine.code(of: .conversationInUse) == HostEngine.conversationInUseCode)
        #expect(HostEngine.code(of: .alreadyRunning) == HostEngine.alreadyRunningCode)
        // A session that is not live binds nothing, and a removed one frees its conversation.
        try registry.bind(conversation: "other", to: "gone")
        #expect(registry.holder(of: "other") == nil)
        registry.remove("a")
        try registry.bind(conversation: conversation, to: "b")
        #expect(registry.holder(of: conversation) == "b")
    }
}
