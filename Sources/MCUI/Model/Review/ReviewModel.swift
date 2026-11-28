import Foundation
import MCProtocol
import Observation

/// The Review sheet of one session: its changed files against a base, the selected file's
/// diff, and an open file. Answers that do not match what is shown (another base, another
/// file, a late reply) are ignored.
@MainActor
@Observable
public final class ReviewModel {
    public let sessionId: String
    public let sessionName: String
    public internal(set) var base: ReviewBase = .head
    public internal(set) var list: ChangeList?
    public internal(set) var isLoading = true
    public var filter = "" {
        didSet { rebuildRows() }
    }
    public internal(set) var rows: [ReviewFileRow] = []
    public internal(set) var selectedPath: String?
    public internal(set) var diff: FileDiff?
    public internal(set) var diffRows: [ReviewDiffRow] = []
    public internal(set) var collapsedHunks: Set<Int> = [] {
        didSet { rebuildDiffRows() }
    }
    /// Long diff lines wrap; off, each line is cut to one row.
    public var wrapsLines = true
    /// The hunk n/p moved to.
    public internal(set) var currentHunk = 0
    /// The diff row scrolled to the top (the current hunk's header after n/p).
    public var scrollTarget: String?
    public internal(set) var viewer: FileViewerModel?
    /// The "Ask the session to…" draft while the ask bar is open.
    public var askDraft: String?
    /// A text field has the keyboard: plain keys are its own.
    public internal(set) var isEditing = false

    @ObservationIgnored let send: (ClientMessage) -> Void

    init(sessionId: String, sessionName: String, send: @escaping (ClientMessage) -> Void) {
        self.sessionId = sessionId
        self.sessionName = sessionName
        self.send = send
        refresh()
    }

    public var selectedRow: ReviewFileRow? {
        rows.first { $0.id == selectedPath } ?? list?.files.first { $0.path == selectedPath }.map(ReviewFileRow.init)
    }

    /// "12 files", "500 of 812 files".
    public var countText: String {
        guard let list else { return "" }
        let noun = list.totalFiles == 1 ? "file" : "files"
        return list.truncated ? "\(list.files.count) of \(list.totalFiles) \(noun)" : "\(list.totalFiles) \(noun)"
    }

    // MARK: Requests

    public func refresh() {
        isLoading = true
        send(.listChanges(sessionId: sessionId, base: base))
    }

    public func choose(base newBase: ReviewBase) {
        guard newBase != base else { return }
        base = newBase
        list = nil
        rows = []
        clearDiff()
        selectedPath = nil
        refresh()
    }

    public func select(path: String) {
        guard path != selectedPath || diff == nil else { return }
        selectedPath = path
        clearDiff()
        send(.fileDiff(sessionId: sessionId, path: path, base: base))
    }

    private func clearDiff() {
        diff = nil
        collapsedHunks = []
        currentHunk = 0
        scrollTarget = nil
    }

    // MARK: Answers

    func apply(_ list: ChangeList) {
        guard list.sessionId == sessionId, list.base == base else { return }
        let files = Array(list.files.prefix(ReviewLimits.maxFiles))
        self.list = ChangeList(
            sessionId: list.sessionId, base: list.base, baseCommit: list.baseCommit,
            files: files, totalFiles: list.totalFiles, error: list.error)
        isLoading = false
        rebuildRows()
        if let selectedPath, files.contains(where: { $0.path == selectedPath }) {
            send(.fileDiff(sessionId: sessionId, path: selectedPath, base: base))
        } else if let first = rows.first {
            selectedPath = nil
            select(path: first.id)
        } else {
            selectedPath = nil
            clearDiff()
        }
    }

    func apply(_ diff: FileDiff) {
        guard diff.sessionId == sessionId, diff.path == selectedPath, diff.base == base else { return }
        self.diff = diff
        currentHunk = min(currentHunk, max(diff.hunks.count - 1, 0))
        rebuildDiffRows()
    }

    func apply(_ chunk: FileChunk) {
        viewer?.apply(chunk)
    }

    private func rebuildRows() {
        rows = (list?.files ?? []).map(ReviewFileRow.init).filter { $0.matches(filter) }
    }

    private func rebuildDiffRows() {
        diffRows = ReviewDiffRow.rows(diff?.hunks ?? [], collapsed: collapsedHunks)
    }

    // MARK: Navigation

    public func moveFile(by step: Int) {
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selectedPath }
        let next = current.map { min(max($0 + step, 0), rows.count - 1) } ?? (step > 0 ? 0 : rows.count - 1)
        select(path: rows[next].id)
    }

    public func moveHunk(by step: Int) {
        guard let count = diff?.hunks.count, count > 0 else { return }
        currentHunk = min(max(currentHunk + step, 0), count - 1)
        scrollTarget = ReviewDiffRow.hunkId(currentHunk)
    }

    public func toggleHunk(_ index: Int) {
        if collapsedHunks.contains(index) {
            collapsedHunks.remove(index)
        } else {
            collapsedHunks.insert(index)
        }
    }

    // MARK: File viewer

    public func openFile() {
        guard let path = selectedPath else { return }
        viewer = FileViewerModel(sessionId: sessionId, path: path, send: send)
    }

    public func closeFile() {
        viewer = nil
    }

    // MARK: Ask

    /// "In `path`" plus the current hunk's lines when the diff has hunks.
    public var reference: String? {
        guard let row = selectedRow else { return nil }
        let path = CardText.plain(row.id, maxLength: ReviewFileRow.maxPath)
        guard let hunks = diff?.hunks, hunks.indices.contains(currentHunk) else { return "In `\(path)`: " }
        let hunk = hunks[currentHunk]
        let last = hunk.newStart + max(hunk.newCount - 1, 0)
        return "In `\(path)`, lines \(hunk.newStart)–\(last) (\(hunk.header)): "
    }

    public func beginAsk() {
        askDraft = reference
    }

    public func cancelAsk() {
        askDraft = nil
    }

    public func setEditing(_ editing: Bool) {
        isEditing = editing
    }

    // MARK: Keyboard

    /// Performs the key's intent; false when the key is not the review's. `onClose` closes the sheet.
    public func handle(_ input: KeyInput, onClose: () -> Void) -> Bool {
        guard let intent = ReviewKeyMap.intent(for: input) else { return false }
        if intent == .close {
            return close(onClose)
        }
        guard !isEditing || intent == .find else { return false }
        switch intent {
        case .nextFile where viewer == nil: moveFile(by: 1)
        case .previousFile where viewer == nil: moveFile(by: -1)
        case .nextHunk where viewer == nil: moveHunk(by: 1)
        case .previousHunk where viewer == nil: moveHunk(by: -1)
        case .find:
            guard let viewer else { return false }
            viewer.beginSearch()
        default: return false
        }
        return true
    }

    /// Escape closes the innermost thing: the search, the ask bar, the file, then the sheet.
    private func close(_ onClose: () -> Void) -> Bool {
        if let viewer, viewer.isSearching {
            viewer.endSearch()
        } else if askDraft != nil {
            askDraft = nil
        } else if viewer != nil {
            viewer = nil
        } else {
            onClose()
        }
        return true
    }
}

/// What the review's keys ask for.
public enum ReviewIntent: Equatable, Sendable {
    case nextFile, previousFile, nextHunk, previousHunk, find, close
}

/// j/k next/previous file, n/p next/previous hunk, ⌘F find in file, Escape close.
public enum ReviewKeyMap {
    public static func intent(for input: KeyInput) -> ReviewIntent? {
        switch (input.key, input.modifiers) {
        case ("j", []): .nextFile
        case ("k", []): .previousFile
        case ("n", []): .nextHunk
        case ("p", []): .previousHunk
        case ("f", .command): .find
        case ("\u{1B}", []): .close
        default: nil
        }
    }
}
