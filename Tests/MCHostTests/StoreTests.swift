import Foundation
import SQLite3
import MCProtocol
import Testing
@testable import MCHost

private func tempPath() -> String {
    NSTemporaryDirectory() + "mc-store-\(UUID().uuidString).sqlite"
}

/// Driven like every session this host stores: a session stored without a drive reads back
/// as structured (`MigrationSequenceTests`), so only a driven one round-trips unchanged.
private func session(_ id: String = "s1", status: SessionStatus = .working, task: String? = "task") -> SessionInfo {
    SessionInfo(
        id: id, name: "name-\(id)", projectPath: "/p/\(id)", status: status,
        lastActivity: Date(timeIntervalSince1970: 1_700_000_000.25), task: task, drive: .structured
    )
}

private func decision(
    id: UUID = UUID(),
    requestId: String = UUID().uuidString,
    status: DecisionStatus = .pending,
    decidedBy: DecidedBy? = nil,
    reason: String? = nil,
    decidedAt: Date? = nil
) -> DecisionRecord {
    DecisionRecord(
        id: id, sessionId: "s1", requestId: requestId, toolName: "Bash", headline: "run ls",
        detail: "ls -la", status: status, decidedBy: decidedBy, reason: reason,
        createdAt: Date(timeIntervalSince1970: 1_700_000_100), decidedAt: decidedAt
    )
}

private func memoryStore() throws -> Store {
    try Store(path: ":memory:")
}

private func expectStoreError(_ body: () throws -> Void) {
    do {
        try body()
        Issue.record("expected a StoreError")
    } catch {
        #expect(error is StoreError)
    }
}

@Suite struct StoreEventTests {
    @Test func seqIncreasesMonotonicallyAndReplaysExactly() throws {
        let store = try memoryStore()
        let events: [HostEvent] = [
            .snapshot(sessions: [session()], pending: [decision()]),
            .sessionUpdated(session("s2")),
            .sessionRemoved(id: "s2"),
            .decisionCreated(decision()),
            .decisionResolved(decision(status: .allowed, decidedBy: .user)),
        ]
        let seqs = try events.map { try store.append($0) }
        #expect(seqs == [1, 2, 3, 4, 5])
        let all = try store.events(after: 0)
        #expect(all.map(\.0) == seqs)
        #expect(all.map(\.1) == events)
        #expect(try store.events(after: 3).map(\.0) == [4, 5])
        #expect(try store.events(after: 5).isEmpty)
        #expect(try store.oldestSeq() == 1)
    }

    @Test func unencodableEventIsAStoreError() throws {
        let store = try memoryStore()
        let bad = SessionInfo(
            id: "a", name: "n", projectPath: "/p", status: .idle,
            lastActivity: Date(timeIntervalSince1970: .nan), task: nil)
        #expect(throws: StoreError.invalid("event cannot be encoded")) {
            try store.append(.sessionUpdated(bad))
        }
    }

    @Test func oldestSeqIsNilWhenEmpty() throws {
        #expect(try memoryStore().oldestSeq() == nil)
    }

    @Test func concurrentAppendsGetUniqueSeqs() throws {
        let store = try memoryStore()
        let lock = NSLock()
        nonisolated(unsafe) var seqs: [Int64] = []
        DispatchQueue.concurrentPerform(iterations: 40) { _ in
            let seq = try? store.append(.sessionRemoved(id: "x"))
            lock.lock()
            seqs.append(seq ?? -1)
            lock.unlock()
        }
        #expect(Set(seqs).count == 40)
        #expect(!seqs.contains(-1))
    }

    @Test func undecodableEventIsCorrupt() throws {
        let store = try memoryStore()
        try store.rawDatabase.execute(
            "INSERT INTO events (kind, payload, created_at) VALUES ('event', 'not json', 0)"
        )
        #expect(throws: StoreError.corrupt("event 1 cannot be decoded")) {
            try store.events(after: 0)
        }
    }
}

@Suite struct StoreAppendOnlyTests {
    @Test func triggersRejectUpdateAndDelete() throws {
        let store = try memoryStore()
        _ = try store.append(.sessionRemoved(id: "a"))
        expectStoreError { try store.rawDatabase.execute("UPDATE events SET payload = 'x'") }
        expectStoreError { try store.rawDatabase.execute("DELETE FROM events") }
        #expect(try store.events(after: 0).count == 1)
    }

    @Test func pruneKeepsLastNWithoutSnapshot() throws {
        let store = try memoryStore()
        for _ in 1...6 { _ = try store.append(.sessionRemoved(id: "a")) }
        try store.pruneEvents(keepLast: 2)
        #expect(try store.events(after: 0).map(\.0) == [5, 6])
        // The maintenance window closed again: plain deletes are rejected after a prune.
        expectStoreError { try store.rawDatabase.execute("DELETE FROM events") }
        #expect(try store.oldestSeq() == 5)
    }

    @Test func pruneKeepsSnapshotBoundary() throws {
        let store = try memoryStore()
        _ = try store.append(.sessionRemoved(id: "a"))
        _ = try store.append(.snapshot(sessions: [], pending: []))
        for _ in 3...6 { _ = try store.append(.sessionRemoved(id: "a")) }
        try store.pruneEvents(keepLast: 1)
        #expect(try store.events(after: 0).map(\.0) == [2, 3, 4, 5, 6])
        try store.pruneEvents(keepLast: 100)
        #expect(try store.events(after: 0).count == 5)
    }

    @Test func pruneOnEmptyStoreIsHarmlessAndNegativeIsRejected() throws {
        let store = try memoryStore()
        try store.pruneEvents(keepLast: 0)
        #expect(throws: StoreError.invalid("keepLast must not be negative")) {
            try store.pruneEvents(keepLast: -1)
        }
    }

    @Test func seqKeepsIncreasingAfterAFullPrune() throws {
        let store = try memoryStore()
        for _ in 1...3 { _ = try store.append(.sessionRemoved(id: "a")) }
        try store.pruneEvents(keepLast: 0)
        #expect(try store.oldestSeq() == nil)
        #expect(try store.append(.sessionRemoved(id: "a")) == 4)
    }

    @Test func pruneLeavesDecisionsIntact() throws {
        let store = try memoryStore()
        let record = decision(requestId: "r1")
        try store.insert(record)
        for _ in 1...3 { _ = try store.append(.sessionRemoved(id: "a")) }
        try store.pruneEvents(keepLast: 0)
        #expect(try store.events(after: 0).isEmpty)
        #expect(try store.decision(requestId: "r1") == record)
    }

    @Test func decisionsCannotBeDeleted() throws {
        let store = try memoryStore()
        try store.insert(decision())
        expectStoreError { try store.rawDatabase.execute("DELETE FROM decisions") }
    }

    @Test func resolvedDecisionsCannotBeRewrittenEvenWithRawSQL() throws {
        let store = try memoryStore()
        let record = decision()
        try store.insert(record)
        _ = try store.resolve(id: record.id, verdict: .allow, by: .user, reason: nil, at: Date())
        expectStoreError { try store.rawDatabase.execute("UPDATE decisions SET status = 'denied'") }
    }
}

@Suite struct StoreSessionTests {
    @Test func upsertReplacesAndRoundTrips() throws {
        let store = try memoryStore()
        try store.upsert(session("a"))
        try store.upsert(session("b", task: nil))
        try store.upsert(session("a", status: .done, task: nil))
        #expect(try store.sessions() == [session("a", status: .done, task: nil), session("b", task: nil)])
        try store.removeSession(id: "a")
        #expect(try store.sessions() == [session("b", task: nil)])
        try store.removeSession(id: "missing")
    }

    @Test func unknownStatusIsCorrupt() throws {
        let store = try memoryStore()
        try store.rawDatabase.execute(
            "INSERT INTO sessions (id, name, project_path, status, last_activity) VALUES ('a','n','p','bogus',0)"
        )
        #expect(throws: StoreError.corrupt("unknown value bogus")) { try store.sessions() }
    }
}

@Suite struct StoreDecisionTests {
    @Test func insertAndLookupRoundTripsAllFields() throws {
        let store = try memoryStore()
        let resolved = decision(
            requestId: "r1", status: .denied, decidedBy: .rule("no-rm"), reason: "nope",
            decidedAt: Date(timeIntervalSince1970: 1_700_000_200.5)
        )
        let pending = decision(requestId: "r2")
        try store.insert(resolved)
        try store.insert(pending)
        #expect(try store.decision(requestId: "r1") == resolved)
        #expect(try store.decision(requestId: "r2") == pending)
        #expect(try store.decision(requestId: "none") == nil)
        #expect(try store.pendingDecisions() == [pending])
    }

    @Test func aPhoneDecisionIsStoredAsDecidedByPhone() throws {
        let store = try memoryStore()
        let record = decision()
        try store.insert(record)
        let resolved = try store.resolve(id: record.id, verdict: .deny, by: .phone, reason: "from the phone", at: Date())
        #expect(resolved?.decidedBy == .phone)
        #expect(try store.decision(requestId: record.requestId)?.decidedBy == .phone)
        #expect(try store.recentResolved(limit: 5).map(\.decidedBy) == [.phone])
        let raw = try store.rawDatabase.query("SELECT decided_by FROM decisions") { try $0.optionalText(0) }
        #expect(raw == ["phone"])
    }

    @Test func duplicateRequestIdIsRejected() throws {
        let store = try memoryStore()
        try store.insert(decision(requestId: "dup"))
        expectStoreError { try store.insert(decision(requestId: "dup")) }
    }

    @Test func resolveIsIdempotentAndFinal() throws {
        let store = try memoryStore()
        let record = decision()
        try store.insert(record)
        let at = Date(timeIntervalSince1970: 1_700_000_300)
        let first = try store.resolve(id: record.id, verdict: .allow, by: .user, reason: "ok", at: at)
        #expect(first?.status == .allowed)
        #expect(first?.decidedBy == .user)
        #expect(first?.reason == "ok")
        #expect(first?.decidedAt == at)
        // Same verdict again, and the opposite verdict, both return the first result unchanged.
        let again = try store.resolve(id: record.id, verdict: .allow, by: .user, reason: "ok", at: Date())
        let opposite = try store.resolve(id: record.id, verdict: .deny, by: .rule("r"), reason: "x", at: Date())
        #expect(again == first)
        #expect(opposite == first)
        #expect(try store.pendingDecisions().isEmpty)
    }

    @Test func concurrentResolvesAgreeOnOneVerdict() throws {
        let store = try memoryStore()
        let record = decision()
        try store.insert(record)
        let lock = NSLock()
        nonisolated(unsafe) var results: [DecisionRecord?] = []
        nonisolated(unsafe) var failures = 0
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            do {
                let result = try store.resolve(
                    id: record.id, verdict: index.isMultiple(of: 2) ? .allow : .deny,
                    by: .user, reason: "r\(index)", at: Date())
                lock.lock(); results.append(result); lock.unlock()
            } catch {
                lock.lock(); failures += 1; lock.unlock()
            }
        }
        #expect(failures == 0)
        #expect(results.count == 64)
        #expect(Set(results.compactMap { $0 }).count == 1)
        #expect(try store.decision(requestId: record.requestId) == results[0])
    }

    @Test func resolveDenyAndUnknownId() throws {
        let store = try memoryStore()
        let record = decision()
        try store.insert(record)
        let denied = try store.resolve(id: record.id, verdict: .deny, by: .rule("r"), reason: nil, at: Date())
        #expect(denied?.status == .denied)
        #expect(denied?.decidedBy == .rule("r"))
        #expect(denied?.reason == nil)
        #expect(try store.resolve(id: UUID(), verdict: .allow, by: .user, reason: nil, at: Date()) == nil)
    }

    @Test func expireOnlyAffectsPending() throws {
        let store = try memoryStore()
        let waiting = decision(requestId: "w")
        let done = decision(requestId: "d")
        try store.insert(waiting)
        try store.insert(done)
        _ = try store.resolve(id: done.id, verdict: .allow, by: .user, reason: nil, at: Date())
        let at = Date(timeIntervalSince1970: 1_700_000_400)
        try store.expire(id: waiting.id, at: at, reason: "gone")
        try store.expire(id: done.id, at: at, reason: "gone")
        try store.expire(id: UUID(), at: at, reason: "gone")
        #expect(try store.decision(requestId: "w")?.status == .expired)
        #expect(try store.decision(requestId: "w")?.decidedAt == at)
        #expect(try store.decision(requestId: "w")?.reason == "gone")
        #expect(try store.decision(requestId: "d")?.status == .allowed)
        #expect(try store.decision(requestId: "d")?.reason == nil)
        // An expired decision can no longer be resolved.
        let late = try store.resolve(id: waiting.id, verdict: .allow, by: .user, reason: nil, at: Date())
        #expect(late?.status == .expired)
    }

    @Test func corruptRowsAreReported() throws {
        let store = try memoryStore()
        let sql = """
            INSERT INTO decisions (id, session_id, request_id, tool_name, headline, detail, status,
                decided_by, created_at) VALUES (?, 's', ?, 't', 'h', 'd', ?, ?, 0)
            """
        try store.rawDatabase.execute(sql, [.text("not-a-uuid"), .text("r1"), .text("pending"), .null])
        #expect(throws: StoreError.corrupt("decision id not-a-uuid is not a UUID")) { try store.pendingDecisions() }
        let fresh = try memoryStore()
        try fresh.rawDatabase.execute(sql, [.text(UUID().uuidString), .text("r1"), .text("pending"), .text("alien")])
        #expect(throws: StoreError.corrupt("unknown decider alien")) { try fresh.pendingDecisions() }
    }
}

@Suite struct StoreFileTests {
    @Test func fileIsCreatedWithMode0600() throws {
        let path = tempPath()
        defer { removeDatabaseFiles(path) }
        _ = try Store(path: path)
        #expect(try permissions(path) == 0o600)
    }

    @Test func existingLooseFileIsTightened() throws {
        let path = tempPath()
        defer { removeDatabaseFiles(path) }
        FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o644])
        _ = try Store(path: path)
        #expect(try permissions(path) == 0o600)
    }

    @Test func pendingDecisionsSurviveReopen() throws {
        let path = tempPath()
        defer { removeDatabaseFiles(path) }
        let record = decision(requestId: "persist")
        do {
            let store = try Store(path: path)
            try store.insert(record)
            try store.upsert(session())
            _ = try store.append(.sessionRemoved(id: "a"))
        }
        let reopened = try Store(path: path)
        #expect(try reopened.pendingDecisions() == [record])
        #expect(try reopened.sessions() == [session()])
        #expect(try reopened.events(after: 0).count == 1)
        #expect(try reopened.append(.sessionRemoved(id: "b")) == 2)
    }

    @Test func missingDirectoryIsReported() {
        let path = NSTemporaryDirectory() + "no-such-\(UUID().uuidString)/db.sqlite"
        expectStoreError { _ = try Store(path: path) }
    }

    @Test func directoryIsRefusedAndItsModeUntouched() throws {
        let directory = NSTemporaryDirectory() + "mc-dir-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(atPath: directory) }
        expectStoreError { _ = try Store(path: directory) }
        #expect(try permissions(directory) == 0o755)
    }

    @Test func symlinkIsRefusedAndTargetUntouched() throws {
        let target = tempPath()
        let link = tempPath()
        defer { removeDatabaseFiles(target); try? FileManager.default.removeItem(atPath: link) }
        FileManager.default.createFile(atPath: target, contents: nil, attributes: [.posixPermissions: 0o644])
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        expectStoreError { _ = try Store(path: link) }
        #expect(try permissions(target) == 0o644)
    }

    @Test func nonRegularFileIsRefusedAndItsModeUntouched() throws {
        let fifo = tempPath()
        defer { try? FileManager.default.removeItem(atPath: fifo) }
        #expect(mkfifo(fifo, 0o644) == 0)
        #expect(throws: StoreError.invalid("database path is not a regular file owned by this user")) {
            try Store(path: fifo)
        }
        #expect(try permissions(fifo) == 0o644)
    }

    @Test func sqliteOpenFailureIsAStoreError() throws {
        let directory = NSTemporaryDirectory()
        expectStoreError { _ = try SQLiteDatabase(path: directory + "no-such-\(UUID().uuidString)/x.sqlite") }
    }

    /// A failed open must release its connection exactly once. It used to be closed in
    /// `init` and again in `deinit` (a double free that corrupted the heap and made
    /// unrelated opens crash or fail with "cannot change into wal mode").
    @Test func aFailedOpenClosesItsHandleExactlyOnce() throws {
        let closes = CloseCounter()
        let missing = NSTemporaryDirectory() + "no-such-\(UUID().uuidString)/x.sqlite"
        expectStoreError {
            _ = try SQLiteDatabase(path: missing) { handle in
                closes.record(handle)
                sqlite3_close(handle)
            }
        }
        #expect(closes.count == 1)
    }

    @Test func anOpenDatabaseClosesItsHandleOnceWhenReleased() throws {
        let closes = CloseCounter()
        do {
            let database = try SQLiteDatabase(path: ":memory:") { handle in
                closes.record(handle)
                sqlite3_close(handle)
            }
            #expect(try database.query("SELECT 1") { $0.int(0) } == [1])
            #expect(closes.count == 0)
        }
        #expect(closes.count == 1)
    }

    @Test func walIsRequiredForFiles() throws {
        let path = tempPath()
        defer { removeDatabaseFiles(path) }
        let store = try Store(path: path)
        #expect(try store.rawDatabase.query("PRAGMA journal_mode") { try $0.text(0) } == ["wal"])
        #expect(throws: StoreError.invalid("journal mode is delete, expected wal")) {
            try Store.verifyJournalMode("delete", path: path)
        }
        try Store.verifyJournalMode("memory", path: ":memory:")
    }

    @Test func corruptFileIsAStoreError() throws {
        let path = tempPath()
        defer { removeDatabaseFiles(path) }
        try Data(repeating: 0x41, count: 4096).write(to: URL(fileURLWithPath: path))
        expectStoreError { _ = try Store(path: path) }
    }

    @Test func newerSchemaIsRefused() throws {
        let path = tempPath()
        defer { removeDatabaseFiles(path) }
        do {
            let store = try Store(path: path)
            try store.rawDatabase.execute("PRAGMA user_version = 99")
        }
        #expect(throws: StoreError.invalid("database schema version 99 is newer than \(Migrations.all.count)")) {
            try Store(path: path)
        }
    }

    private func permissions(_ path: String) throws -> Int {
        let value = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        return try #require(value).intValue & 0o777
    }

    private func removeDatabaseFiles(_ path: String) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: path + suffix)
        }
    }
}

/// Counts the connection closes a database performs.
private final class CloseCounter {
    private(set) var count = 0
    func record(_ handle: OpaquePointer?) { count += 1 }
}

@Suite struct SQLiteDatabaseTests {
    @Test func badSQLAndBadBindCountAreErrors() throws {
        let database = try SQLiteDatabase(path: ":memory:")
        expectStoreError { try database.execute("SELEC nonsense") }
        expectStoreError { try database.execute("SELECT 1", [.int(1)]) }
    }

    @Test func bindsAllValueKindsAndReadsThemBack() throws {
        let database = try SQLiteDatabase(path: ":memory:")
        let row = try database.query("SELECT ?, ?, ?, ?", [.int(7), .real(1.5), .text("hi"), .null]) { row in
            (row.int(0), row.real(1), try row.text(2), row.optionalInt(3), row.optionalReal(3), try row.optionalText(3))
        }
        #expect(row.count == 1)
        #expect(row[0].0 == 7 && row[0].1 == 1.5 && row[0].2 == "hi")
        #expect(row[0].3 == nil && row[0].4 == nil && row[0].5 == nil)
        let present = try database.query("SELECT 3, 2.5") { ($0.optionalInt(0), $0.optionalReal(1)) }
        #expect(present[0].0 == 3 && present[0].1 == 2.5)
    }

    @Test func busyTimeoutIsSet() throws {
        let database = try SQLiteDatabase(path: ":memory:")
        #expect(try database.query("PRAGMA busy_timeout") { $0.int(0) } == [2000])
    }

    @Test func nullTextIsCorruptNotACrash() throws {
        let database = try SQLiteDatabase(path: ":memory:")
        #expect(throws: StoreError.corrupt("unexpected NULL in column 0")) {
            try database.query("SELECT NULL") { try $0.text(0) }
        }
    }

    @Test func failedRollbackPoisonsTheConnection() throws {
        let database = try SQLiteDatabase(path: ":memory:")
        struct Boom: Error {}
        #expect(throws: Boom.self) {
            try database.transaction(rollbackSQL: "NOT SQL") { throw Boom() }
        }
        expectStoreError { try database.execute("SELECT 1") }
    }

    @Test func executeDiscardsAnyRows() throws {
        let database = try SQLiteDatabase(path: ":memory:")
        try database.execute("SELECT 1")
    }

    @Test func transactionRollsBackOnError() throws {
        let database = try SQLiteDatabase(path: ":memory:")
        try database.execute("CREATE TABLE t (x INTEGER)")
        struct Boom: Error {}
        #expect(throws: Boom.self) {
            try database.transaction {
                try database.execute("INSERT INTO t VALUES (1)")
                throw Boom()
            }
        }
        #expect(try database.query("SELECT COUNT(*) FROM t") { $0.int(0) } == [0])
    }
}
