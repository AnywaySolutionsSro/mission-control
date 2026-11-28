import Foundation
import MCProtocol
import Observation

/// The review's file viewer: a text file's lines, fetched chunk after chunk, with search
/// and, for Markdown files, an optional rendered view.
@MainActor
@Observable
public final class FileViewerModel {
    public let path: String
    public let displayPath: String
    public internal(set) var lines: [String] = []
    public internal(set) var totalLines = 0
    public internal(set) var byteSize = 0
    /// Why the file is not shown, in words, once the host refused it.
    public internal(set) var refusal: String?
    public internal(set) var isLoading = true
    /// Markdown files can be drawn rendered (the safe renderer) instead of as text.
    public var showsRendered = false
    public internal(set) var isSearching = false
    public var query = "" {
        didSet { findMatches() }
    }
    /// Indices into `lines` of the lines that contain `query`.
    public internal(set) var matches: [Int] = []
    public internal(set) var currentMatch = 0
    /// The line (index into `lines`) scrolled into view: the current match.
    public var scrollTarget: Int?

    @ObservationIgnored let send: (ClientMessage) -> Void
    @ObservationIgnored let sessionId: String

    init(sessionId: String, path: String, send: @escaping (ClientMessage) -> Void) {
        self.sessionId = sessionId
        self.path = path
        self.send = send
        displayPath = CardText.reveal(path, maxLength: ReviewFileRow.maxPath).text
        send(.readFile(sessionId: sessionId, path: path, startLine: 1))
    }

    public var isMarkdown: Bool {
        let lower = path.lowercased()
        return lower.hasSuffix(".md") || lower.hasSuffix(".markdown")
    }

    /// The rendered blocks of a Markdown file (`ReviewMarkdown`).
    public var renderedBlocks: [MarkdownBlock] {
        ReviewMarkdown.blocks(lines)
    }

    /// "120 lines · 4 KB".
    public var summary: String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(byteSize), countStyle: .file)
        return "\(totalLines) \(totalLines == 1 ? "line" : "lines") · " + size
    }

    /// "3 of 12", "No matches", or "" before a query.
    public var matchText: String {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
        return matches.isEmpty ? "No matches" : "\(currentMatch + 1) of \(matches.count)"
    }

    /// The line the current match is on.
    public var currentMatchLine: Int? {
        matches.indices.contains(currentMatch) ? matches[currentMatch] : nil
    }

    /// Takes the next chunk (one that continues the lines) and asks for the one after it.
    func apply(_ chunk: FileChunk) {
        guard chunk.path == path, chunk.sessionId == sessionId, chunk.startLine == lines.count + 1 else { return }
        byteSize = chunk.byteSize
        if let reason = chunk.refusal {
            refusal = Self.describe(reason, byteSize: chunk.byteSize)
            isLoading = false
            return
        }
        totalLines = chunk.totalLines
        lines += chunk.lines.prefix(max(chunk.totalLines - lines.count, 0))
        isLoading = !chunk.isLast && !chunk.lines.isEmpty
        if isLoading {
            send(.readFile(sessionId: sessionId, path: path, startLine: lines.count + 1))
        }
        findMatches()
    }

    static func describe(_ reason: String, byteSize: Int) -> String {
        let text = CardText.plain(reason, maxLength: 120).capitalizedFirst
        guard byteSize > 0 else { return text + "." }
        return text + " (" + ByteCountFormatter.string(fromByteCount: Int64(byteSize), countStyle: .file) + ")."
    }

    // MARK: Search

    public func beginSearch() {
        isSearching = true
    }

    public func endSearch() {
        isSearching = false
        query = ""
    }

    /// Moves to the next (or previous) match, wrapping.
    public func moveMatch(by step: Int) {
        guard !matches.isEmpty else { return }
        currentMatch = (currentMatch + step + matches.count) % matches.count
        scrollTarget = currentMatchLine
    }

    private func findMatches() {
        let needle = query.trimmingCharacters(in: .whitespaces)
        let previous = currentMatchLine
        matches = needle.isEmpty ? [] : lines.indices.filter { lines[$0].localizedCaseInsensitiveContains(needle) }
        currentMatch = previous.flatMap { matches.firstIndex(of: $0) } ?? 0
        if let line = currentMatchLine { scrollTarget = line }
    }
}
