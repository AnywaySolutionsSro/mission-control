import Foundation
import MCProtocol
import Observation

/// One note as the memory view draws it: cleaned once, with its scope named and whether it
/// needs checking (not confirmed for `MemoryStore.staleAfter`).
public struct MemoryNoteModel: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let kind: MemoryKind
    public let reason: String?
    /// Nil for a global note.
    public let projectPath: String?
    /// "Global", or the project's name.
    public let scopeLabel: String
    public let vouchedAt: Date
    /// Not confirmed for 90 days: drawn "check", and Return confirms it.
    public let isStale: Bool
    /// The note as the host sent it was drawn whole (nothing hidden or cut): only such a note
    /// can be edited from its text.
    public let intact: Bool

    init(_ note: SupervisorNote, now: Date) {
        id = note.id
        let shown = SupervisorText.line(note.text, maxLength: SupervisorNoteLimits.maxBytes)
        text = shown
        intact = shown == note.text
        kind = note.kind ?? .fact
        reason = note.reason.map { SupervisorText.line($0, maxLength: SupervisorNoteLimits.maxBytes) }.flatMap { $0.isEmpty ? nil : $0 }
        let global = note.scope == .global || note.projectPath.isEmpty
        projectPath = global ? nil : note.projectPath
        scopeLabel = global ? "Global" : CardText.projectName(note.projectPath)
        vouchedAt = note.vouchedAt
        isStale = now.timeIntervalSince(note.vouchedAt) >= MemoryStore.staleAfter
    }

    /// What a delete names: the project's path, or "" for a global note.
    var scopePath: String { projectPath ?? "" }
}

/// Which notes the memory view lists by scope: all, the global ones, or one project's.
public enum MemoryScopeFilter: Hashable, Sendable {
    case all, global
    case project(String)
}

/// A note's text being edited in the memory view.
public struct NoteEditor: Equatable, Sendable {
    public let noteId: UUID
    public var text: String
}

/// The memory view's state (spec §9): every note the host listed (`memoryNotes`), the
/// filters (applied here, never asked of the host), the keyboard's row, the note being
/// edited, and the requests sent and not yet answered, so each is sent once.
@MainActor
@Observable
public final class MemoryStore {
    /// A note not confirmed for this long needs checking: 90 days, as the host ages it.
    public nonisolated static let staleAfter: TimeInterval = 90 * 86_400
    /// The most notes kept from one list.
    public nonisolated static let maxNotes = 1_024

    /// Every note the host listed, global first, cleaned.
    public private(set) var notes: [MemoryNoteModel] = []
    /// Notes the host left out of its list.
    public private(set) var more = 0
    public private(set) var hasLoaded = false
    public var kindFilter: MemoryKind?
    public var scopeFilter: MemoryScopeFilter = .all
    public internal(set) var selection: UUID?
    public internal(set) var hasKeyboard = false
    public internal(set) var editor: NoteEditor?
    /// Sent and not answered yet: a second press does nothing.
    public internal(set) var confirming: Set<UUID> = []
    public internal(set) var saving: Set<UUID> = []
    public internal(set) var deleting: Set<UUID> = []
    /// Removed on screen while the Undo toast shows; sent when it goes.
    public internal(set) var hidden: Set<UUID> = []
    /// Views showing it: the host is asked once, and told when the last one goes.
    @ObservationIgnored var wanting = 0
    @ObservationIgnored var isOpenOnHost = false

    public init() {}

    /// The host's list: what was waiting on it is settled (a deleted note is gone, a confirmed
    /// or edited one is listed anew).
    func apply(notes list: [SupervisorNote], more: Int, now: Date) {
        var seen = Set<UUID>()
        let old = Self.byId(notes)
        notes = list.prefix(Self.maxNotes).filter { seen.insert($0.id).inserted }.map { MemoryNoteModel($0, now: now) }
        self.more = max(more, 0) + max(list.count - Self.maxNotes, 0)
        hasLoaded = true
        settle(changedFrom: old)
    }

    /// The host's new list answers what waited on the notes it changed: a note gone ends its
    /// delete (and anything else), one with a new text ends its edit, one confirmed anew (a
    /// new date) ends its confirmation. What waits on an unchanged note keeps waiting.
    private func settle(changedFrom old: [UUID: MemoryNoteModel]) {
        let now = Self.byId(notes)
        confirming = confirming.filter { id in now[id].map { $0.vouchedAt == old[id]?.vouchedAt } ?? false }
        saving = saving.filter { id in now[id].map { $0.text == old[id]?.text && $0.vouchedAt == old[id]?.vouchedAt } ?? false }
        deleting = deleting.filter { now[$0] != nil }
        if let selection, now[selection] == nil { self.selection = nil }
    }

    /// The notes by id. Their ids are unique: `apply` keeps the first of each.
    private static func byId(_ notes: [MemoryNoteModel]) -> [UUID: MemoryNoteModel] {
        notes.reduce(into: [:]) { $0[$1.id] = $1 }
    }

    /// The link went: nothing waiting will be answered.
    func dropPending() {
        confirming = []
        saving = []
        deleting = []
    }

    /// The link went, or the view closed on the host.
    func reset() {
        notes = []
        more = 0
        hasLoaded = false
        editor = nil
        hasKeyboard = false
        selection = nil
        confirming = []
        saving = []
        deleting = []
    }

    /// `all` filtered by kind and scope, without the notes being removed.
    public func shown(_ all: [MemoryNoteModel]) -> [MemoryNoteModel] {
        all.filter { note in
            guard !hidden.contains(note.id), kindFilter.map({ $0 == note.kind }) ?? true else { return false }
            switch scopeFilter {
            case .all: return true
            case .global: return note.projectPath == nil
            case .project(let path): return note.projectPath == path
            }
        }
    }

    /// The projects `all` has notes of, by name, for the scope picker.
    public static func projects(in all: [MemoryNoteModel]) -> [(path: String, name: String)] {
        var seen = Set<String>()
        return all.compactMap { note in
            guard let path = note.projectPath, seen.insert(path).inserted else { return nil }
            return (path, note.scopeLabel)
        }
    }

    /// ↓ / ↑ within `rows`, wrapping; from none, the first or the last.
    func move(by step: Int, in rows: [MemoryNoteModel]) {
        selection = AppModel.step(rows.map(\.id), from: selection, by: step)
    }

    /// Every note as Markdown, grouped by scope: kinds and reasons, never an id.
    public static func markdown(_ all: [MemoryNoteModel]) -> String {
        // Grouped by the project's path (two projects may share a name), titled by its name.
        var groups: [(path: String, label: String, notes: [MemoryNoteModel])] = []
        for note in all {
            if let index = groups.firstIndex(where: { $0.path == note.scopePath }) {
                groups[index].notes.append(note)
            } else {
                groups.append((note.scopePath, note.scopeLabel, [note]))
            }
        }
        let sections = groups.map { group in
            (["## " + group.label] + group.notes.map(line)).joined(separator: "\n")
        }
        return (["# Memory"] + sections).joined(separator: "\n\n") + "\n"
    }

    private static func line(_ note: MemoryNoteModel) -> String {
        let reason = note.reason.map { " (because: \($0))" } ?? ""
        return "- \(kindLabel(note.kind)): \(note.text)\(reason)"
    }

    public nonisolated static func kindLabel(_ kind: MemoryKind) -> String {
        switch kind {
        case .fact: "Fact"
        case .preference: "Preference"
        case .decision: "Decision"
        }
    }
}
