import Foundation
@testable import MCClient
import MCProtocol
import Testing
@testable import MCUI

/// Drafts survive a restart of the app in the offline cache, bounded, and only for sessions
/// still listed; the file is read back as untrusted.
@MainActor
struct DraftCacheTests {
    static let first = "s-7f3a"
    static let second = "s-c04e"
    static let file = Mention(kind: .file, name: "README.md", path: "README.md")

    func makeModel(select: String? = nil) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        if let select {
            model.select(session: select)
        }
        return model
    }

    func cached(_ id: String, _ text: String, _ range: (Int, Int) = (0, 0), mentions: [Mention] = []) -> CachedDraft {
        CachedDraft(sessionId: id, text: text, selectionStart: range.0, selectionEnd: range.1, mentions: mentions)
    }

    func state(sessions: [SessionInfo] = Fixtures.sessions, drafts: [CachedDraft]?) -> CachedState {
        CachedState(
            savedAt: Fixtures.now, host: "studio", sessions: sessions, pending: [], resolved: [], timelines: [], drafts: drafts)
    }

    @Test func listedDraftsAreCachedSelectedFirst() {
        let model = makeModel(select: Self.second)
        model.setDraft(Draft(text: "one", selection: 1..<2, mentions: [Self.file]), for: Self.first)
        model.setDraft(Draft(text: "two", selection: 3..<3, mentions: []), for: Self.second)
        let drafts = model.cachedDrafts()
        #expect(drafts == [cached(Self.second, "two", (3, 3)), cached(Self.first, "one", (1, 2), mentions: [Self.file])])
        #expect(model.cacheState(host: "studio", timelines: []).drafts == drafts)
    }

    @Test func cachedDraftsAreBounded() {
        let model = makeModel()
        model.setComposerDraft(String(repeating: "x", count: CachedDraft.maxTextBytes + 1), for: Self.first)
        model.setComposerDraft("fits", for: Self.second)
        #expect(model.cachedDrafts().map(\.sessionId) == [Self.second])
        let many = (0..<(CachedDraft.maxCount + 5)).map { Fixtures.session("s-\($0)", project: "p", status: .idle, age: 1, task: nil) }
        model.apply(.event(seq: 2, .snapshot(sessions: many, pending: [])))
        for session in many {
            model.setComposerDraft("draft", for: session.id)
        }
        #expect(model.cachedDrafts().count == CachedDraft.maxCount)
    }

    @Test func restoredDraftsGoBackIntoListedSessionsWithoutOne() {
        let model = makeModel()
        model.setComposerDraft("typed since", for: Self.second)
        model.restore(state(drafts: [
            cached(Self.first, "half a thought", (5, 9), mentions: [Self.file]),
            cached(Self.second, "older"),
            cached("s-unlisted", "gone"),
        ]))
        #expect(model.draft(for: Self.first) == Draft(text: "half a thought", selection: 5..<9, mentions: [Self.file]))
        #expect(model.composerDraft(for: Self.second) == "typed since")
        #expect(model.draft(for: "s-unlisted") == .empty)
    }

    /// Before the host answers, the cached sessions are the ones listed.
    @Test func atLaunchTheCachedSessionsAreListed() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.restore(state(sessions: [Fixtures.sessions[0]], drafts: [cached(Self.first, "kept"), cached(Self.second, "not listed")]))
        #expect(model.composerDraft(for: Self.first) == "kept")
        #expect(model.composerDraft(for: Self.second).isEmpty)
    }

    @Test func aHostileCacheIsCheckedFieldByField() {
        let model = makeModel()
        let long = String(repeating: "y", count: CachedDraft.maxTextBytes + 1)
        let hostile = Mention(kind: .file, name: "x", path: "../../etc/passwd")
        model.restore(state(drafts: [
            cached("", "empty id"),
            cached(String(repeating: "s", count: 129), "long id"),
            cached(Self.first, long),
            cached(Self.second, "ok", (Int.max, Int.min), mentions: [hostile, Self.file]),
        ]))
        #expect(model.composerDraft(for: Self.first).isEmpty)
        #expect(model.draft(for: Self.second) == Draft(text: "ok", selection: 0..<2, mentions: [Self.file]))
        // More entries than the cap: the rest are not read.
        let fresh = makeModel()
        let many = (0..<CachedDraft.maxCount).map { cached("s-none-\($0)", "x") } + [cached(Self.first, "past the cap")]
        fresh.restore(state(drafts: many))
        #expect(fresh.composerDraft(for: Self.first).isEmpty)
    }

    /// A file written before drafts were kept still reads, with none.
    @Test func anOlderCacheFileHasNoDrafts() throws {
        let old = state(drafts: nil)
        let data = try #require(OfflineCache.encode(old))
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("drafts"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(CachedState.self, from: data).drafts == nil)
        let model = makeModel()
        model.restore(old)
        #expect(model.composerDrafts.isEmpty)
        // Shrinking for size keeps the drafts.
        #expect(state(drafts: [cached(Self.first, "x")]).with(timelines: []).drafts == [cached(Self.first, "x")])
    }

    /// A changed draft alone is reason enough to save; an unchanged one is not.
    @Test func theKeeperSavesWhenADraftChanges() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mc-drafts-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let cache = OfflineCache(directory: base)
        let keeper = OfflineCacheKeeper(store: OfflineCacheStore(cache: cache), host: "studio")
        let model = makeModel()
        await keeper.save(model)
        #expect(cache.load(host: "studio") == nil)
        model.setComposerDraft("keep me", for: Self.first)
        await keeper.save(model)
        #expect(cache.load(host: "studio")?.drafts == [cached(Self.first, "keep me")])
        cache.clear()
        await keeper.save(model)
        #expect(cache.load(host: "studio") == nil)
        // Read back at launch: the draft returns, and an unchanged draft saves nothing.
        model.setComposerDraft("keep me too", for: Self.first)
        await keeper.save(model)
        let restored = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let second = OfflineCacheKeeper(store: OfflineCacheStore(cache: cache), host: "studio")
        await second.restore(into: restored)
        #expect(restored.composerDraft(for: Self.first) == "keep me too")
        cache.clear()
        await second.save(restored)
        #expect(cache.load(host: "studio") == nil)
    }

    /// Control and bidi scalars in a cached draft come back as visible tokens, never raw;
    /// a clean line and the line breaks stay as they were.
    @Test func hiddenCharactersInACachedDraftComeBackRevealed() {
        let model = makeModel()
        let hostile = "plain line\nrun \u{202E}evil\u{1B}[2J\u{0007}"
        model.restore(state(drafts: [cached(Self.first, hostile, (2, 4))]))
        let restored = model.draft(for: Self.first)
        let lines = restored.text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 2)
        #expect(lines[0] == "plain line")
        #expect(!restored.text.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\u{1B}" || $0 == "\u{0007}" })
        #expect(String(lines[1]) == TextSanitizer.reveal("run \u{202E}evil\u{1B}[2J\u{0007}", maxLength: 1_000).text)
        #expect(restored.selection == (restored.text as NSString).length..<(restored.text as NSString).length)
        // A clean draft keeps its caret.
        model.restore(state(drafts: [cached(Self.second, "clean", (1, 3))]))
        #expect(model.draft(for: Self.second).selection == 1..<3)
    }
}
