import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// W4-NAME on the host: the names users give sessions are checked, stored beside the
/// session, sent on `SessionInfo.title` and never touch its tmux name.
@Suite struct SessionTitleHostTests {
    @Test func startingWithANameStoresAndAnnouncesIt() async throws {
        try await withHarness { h in
            let recorder = await h.subscribe()
            let replies = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, title: "  Login   bug "))
            #expect(replies.isEmpty)
            let session = try #require(try h.store.sessions().first)
            #expect(session.title == "Login bug")
            // The tmux name is the host's own, never derived from the user's text.
            #expect(session.name == SessionNaming.name(project: "demo", id: session.id))
            #expect(h.runner.calls.first?.contains(session.name) == true)
            #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.title == "Login bug" } })
        }
    }

    @Test func startingWithANameItWouldRefuseStartsNothing() async throws {
        try await withHarness { h in
            let replies = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, title: "a\nb"))
            #expect(replies == [.error(SessionTitle.control.message)])
            #expect(h.runner.calls.isEmpty)
            let none = try h.store.sessions().isEmpty
            #expect(none)
        }
    }

    @Test func aBlankNameStartsWithoutOne() async throws {
        try await withHarness { h in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, title: "   "))
            let title = try h.store.sessions().first?.title
            #expect(title == nil)
        }
    }

    @Test func renamingUpdatesEveryClientAndClearingRemovesTheName() async throws {
        try await withHarness { h in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil))
            let session = try #require(try h.store.sessions().first)
            let recorder = await h.subscribe()

            #expect(await h.engine.handle(.renameSession(sessionId: session.id, title: "Fix CI")).isEmpty)
            #expect(try h.store.sessions().first?.title == "Fix CI")
            #expect(try h.store.sessions().first?.name == session.name)
            #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.title == "Fix CI" } })

            // The same name again changes nothing.
            #expect(await h.engine.handle(.renameSession(sessionId: session.id, title: "Fix CI ")).isEmpty)

            #expect(await h.engine.handle(.renameSession(sessionId: session.id, title: "")).isEmpty)
            #expect(try h.store.sessions().first?.title == nil)
            #expect(try h.store.rawDatabase.query("SELECT COUNT(*) FROM session_titles") { $0.int(0) } == [0])
            #expect(await h.engine.handle(.renameSession(sessionId: session.id, title: nil)).isEmpty)
        }
    }

    @Test func renamingRefusesBadNamesAndUnknownSessions() async throws {
        try await withHarness { h in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil))
            let id = try #require(try h.store.sessions().first?.id)
            let long = String(repeating: "x", count: SessionTitle.maxLength + 1)
            #expect(await h.engine.handle(.renameSession(sessionId: id, title: long)) == [.error(SessionTitle.tooLong.message)])
            #expect(await h.engine.handle(.renameSession(sessionId: id, title: "\u{1B}[31m")) == [.error(SessionTitle.control.message)])
            // Gone or never there: the quiet answer a client drops for a session it saw go.
            #expect(await h.engine.handle(.renameSession(sessionId: "gone", title: "x")) == [.error("unknown session")])
            #expect(try h.store.sessions().first?.title == nil)
        }
    }

    @Test func endingASessionForgetsItsName() async throws {
        try await withHarness { h in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, title: "Named"))
            let id = try #require(try h.store.sessions().first?.id)
            _ = await h.engine.handle(.retire(sessionId: id))
            #expect(try h.store.rawDatabase.query("SELECT COUNT(*) FROM session_titles") { $0.int(0) } == [0])
        }
    }

    @Test func aStoreFailureIsReported() async throws {
        try await withHarness { h in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil))
            let id = try #require(try h.store.sessions().first?.id)
            try h.store.rawDatabase.execute("DROP TABLE session_titles")
            #expect(await h.engine.handle(.renameSession(sessionId: id, title: "x")) == [.error("store failure")])
        }
    }

    @Test func titlesSurviveUpsertsAndRestarts() throws {
        let path = realTemporaryDirectory() + "/mc-titles-\(UUID().uuidString).sqlite"
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let store = try Store(path: path)
        let session = SessionInfo(
            id: "s1", name: "demo-s1", projectPath: "/p", status: .working, lastActivity: Date(timeIntervalSince1970: 1),
            task: nil)
        try store.upsert(session)
        try store.setTitle("First", sessionId: "s1")
        try store.setTitle("Second", sessionId: "s1")
        try store.upsert(session.with(status: .idle, lastActivity: Date(timeIntervalSince1970: 2)))
        #expect(try Store(path: path).sessions().map(\.title) == ["Second"])
    }
}
