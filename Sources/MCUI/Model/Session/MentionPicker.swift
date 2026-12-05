import Foundation
import MCProtocol

/// The `@` picker of one session's composer (spec §8, §8a.3): files from the agent's own
/// search first, then the session's agents (Claude) or skills (Codex). Values only; every
/// change returns a new picker.
///
/// - Typing ranks at once: the last file answer, filtered by the new query, and the local
///   rows (`MentionIndex`). It never prepares a string: paths and names were folded when
///   they arrived. It also names the one `searchFiles` the query needs, which the model
///   sends after its debounce.
/// - A file answer counts only for the latest request; a stale one changes nothing.
/// - File paths are the host's text. A path that is empty, absolute, starts with `~`, has an
///   empty, `.` or `..` part, holds a NUL or is longer than `maxPathBytes` is not listed. A
///   path with hidden characters is listed, drawn with them visible, and cannot be accepted:
///   a picked path goes into the composer exactly as listed.
public struct MentionPicker: Equatable, Sendable {
    /// A file of the last answer, folded once for filtering.
    struct FileRow: Equatable, Sendable {
        let mention: Mention
        let folded: [UInt8]
    }

    public let sessionId: String
    /// Whose rows the catalog gives: agents for Claude, skills for Codex.
    public let agent: AgentKind
    public private(set) var index: MentionIndex
    /// The query last typed; nil before the first keystroke.
    public private(set) var query: String?
    /// The file search the rows wait for: only its answer is taken.
    public private(set) var requestId: UUID?
    public private(set) var rows: [Mention] = []
    public private(set) var selection = 0
    /// ↑/↓ moved the highlight since the query changed: a late answer keeps it on its row.
    public private(set) var hasMoved = false
    private var files: [FileRow] = []
    /// The query `files` answer.
    private var filesQuery: String?
    /// The request answered last, or given up on (`ending`).
    private var answered: UUID?

    /// The latest file search is still out: neither answered nor given up on.
    public var isSearching: Bool {
        requestId != nil && answered != requestId
    }

    /// How many rows the picker lists.
    public static let rowLimit = 20
    /// The rows kept for agents and skills when files would fill the list.
    static let localSlots = 5
    /// File answers read; the rest are dropped before any work.
    public static let maxItems = 512
    public static let maxPathBytes = 1_024

    /// Counts the strings folded while set: the budget test proves a keystroke folds none.
    @TaskLocal static var probe: SanitizeProbe?

    public init(sessionId: String, agent: AgentKind, index: MentionIndex) {
        self.sessionId = sessionId
        self.agent = agent
        self.index = index
    }

    // MARK: Changes

    /// The picker for `query`: ranked now, highlight on the first row. Also the file search
    /// `query` needs, under `newId`; nil when the query did not change.
    public func typing(_ query: String, newId: UUID) -> (MentionPicker, ClientMessage?) {
        guard query != self.query else { return (self, nil) }
        var next = self
        next.query = query
        next.requestId = newId
        next.selection = 0
        next.hasMoved = false
        next.rows = next.ranked()
        return (next, .searchFiles(sessionId: sessionId, query: query, requestId: newId))
    }

    /// The file search's answer, when it is for `requestId`; otherwise the picker as it
    /// is. A new `catalog` of this session rebuilds the agents and skills first. A highlight
    /// the user moved stays on its row.
    public func receiving(requestId: UUID, items: [FileMatch], catalog: SessionCatalog?) -> MentionPicker {
        guard requestId == self.requestId else { return self }
        var next = self
        if let catalog, catalog.sessionId == sessionId {
            next.index = MentionIndex(catalog: catalog, agent: agent)
        }
        next.files = Self.fileRows(items)
        next.filesQuery = query
        next.answered = requestId
        return next.keepingHighlight(of: self)
    }

    /// The search for `requestId` failed or took too long: the picker stops waiting for it
    /// and keeps what it lists. Another request's end changes nothing.
    public func ending(requestId: UUID) -> MentionPicker {
        guard requestId == self.requestId, answered != requestId else { return self }
        var next = self
        next.answered = requestId
        return next
    }

    /// The same picker over a new catalog's agents and skills.
    func withIndex(_ index: MentionIndex) -> MentionPicker {
        var next = self
        next.index = index
        return next.keepingHighlight(of: self)
    }

    /// ↑/↓, wrapping.
    public func moving(by offset: Int) -> MentionPicker {
        guard !rows.isEmpty else { return self }
        var next = self
        let count = rows.count
        next.selection = ((selection + offset % count) + count) % count
        next.hasMoved = true
        return next
    }

    /// The highlighted row, when it can go into the composer.
    public func accepting() -> Mention? {
        accepting(at: selection)
    }

    public func accepting(at row: Int) -> Mention? {
        guard rows.indices.contains(row), Self.isAcceptable(rows[row]) else { return nil }
        return rows[row]
    }

    // MARK: Ranking

    /// Files first, then agents and skills; at most `rowLimit`, keeping up to `localSlots`
    /// rows for agents and skills when files would fill the list.
    private func ranked() -> [Mention] {
        let folded = (query ?? "").lowercased()
        let local = index.ranked(folded, limit: Self.rowLimit)
        let fileLimit = Self.rowLimit - min(local.count, Self.localSlots)
        let shownFiles = matchingFiles(folded, limit: fileLimit)
        return shownFiles + local.prefix(Self.rowLimit - shownFiles.count)
    }

    /// The last answer as the host ranked it when it answers this query; otherwise its files
    /// that hold the query's letters in order.
    private func matchingFiles(_ folded: String, limit: Int) -> [Mention] {
        guard filesQuery != query, !folded.isEmpty else { return files.prefix(limit).map(\.mention) }
        let needle = Array(folded.utf8)
        var shown: [Mention] = []
        for file in files where Self.holds(needle, inOrderIn: file.folded) {
            shown.append(file.mention)
            if shown.count == limit { break }
        }
        return shown
    }

    static func holds(_ needle: [UInt8], inOrderIn haystack: [UInt8]) -> Bool {
        var next = 0
        for byte in haystack where next < needle.count && byte == needle[next] {
            next += 1
        }
        return next == needle.count
    }

    /// Ranked again. The highlight stays on the row it was on while that row is listed, when
    /// the user moved it or it was on a file; a highlight on an agent or skill the user did not
    /// move gives way to the best file when the first files arrive. Otherwise it goes to the first row.
    private func keepingHighlight(of old: MentionPicker) -> MentionPicker {
        var next = self
        next.rows = ranked()
        let shown = old.rows.indices.contains(old.selection) ? old.rows[old.selection] : nil
        let keeps = old.hasMoved || shown?.kind == .file
        if keeps, let shown, let kept = next.rows.firstIndex(of: shown) {
            next.selection = kept
        } else {
            next.selection = 0
            next.hasMoved = false
        }
        return next
    }
}

// MARK: Rows

extension MentionPicker {
    /// The answer's files that may be listed, once each, folded: at most `maxItems` read.
    /// A folder's path gets one trailing `/`.
    static func fileRows(_ items: [FileMatch]) -> [FileRow] {
        var seen: Set<String> = []
        var rows: [FileRow] = []
        for item in items.prefix(maxItems) {
            // A folder is listed, and inserted, with one trailing `/`.
            let path = item.isDirectory && !item.path.hasSuffix("/") ? item.path + "/" : item.path
            guard isContainedPath(path), seen.insert(path).inserted else { continue }
            probe?.record()
            let name = (path as NSString).lastPathComponent
            rows.append(FileRow(mention: Mention(kind: .file, name: name, path: path), folded: Array(path.lowercased().utf8)))
        }
        return rows
    }

    /// A relative path that stays in the session's folder: not empty, at most `maxPathBytes`,
    /// not starting with `/` or `~`, no NUL, and no empty, `.` or `..` part (a folder's one
    /// trailing `/` is fine).
    static func isContainedPath(_ path: String) -> Bool {
        guard (1...maxPathBytes).contains(path.utf8.count), !path.hasPrefix("/"), !path.hasPrefix("~"),
              !path.utf8.contains(0) else { return false }
        let body = path.hasSuffix("/") ? path.dropLast() : Substring(path)
        return !body.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// Whether `mention` may go into the composer: a file whose path is contained and has no
    /// hidden characters, or an agent, skill or app with a safe name. `label`, when the caller
    /// already has it (`label(for:)`), saves revealing the path again.
    public static func isAcceptable(_ mention: Mention, label: RevealedText? = nil) -> Bool {
        switch mention.kind {
        case .file:
            guard let path = mention.path, isContainedPath(path) else { return false }
            return !(label ?? TextSanitizer.reveal(path, maxLength: maxPathBytes)).hadHiddenCharacters
        case .agent, .skill, .app:
            return mention.path == nil && CommandPalette.isSafeName(mention.name)
        case .image, .unknown:
            return false
        }
    }

    /// What accepting `mention` puts into the composer: `@path`, `@agent` or `$skill`.
    public static func insertion(for mention: Mention) -> String {
        switch mention.kind {
        case .skill: "$" + mention.name
        case .file, .image: "@" + (mention.path ?? mention.name)
        case .agent, .app, .unknown: "@" + mention.name
        }
    }

    /// How a row is drawn: its insertion with every hidden character shown as a token.
    public static func label(for mention: Mention) -> RevealedText {
        TextSanitizer.reveal(insertion(for: mention), maxLength: maxPathBytes + 1)
    }
}
