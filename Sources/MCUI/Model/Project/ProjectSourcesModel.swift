import Foundation
import MCProtocol
import Observation

/// Settings › Projects (W4-ROOTS, P1): the Studio's explicit projects, its folder sources
/// with their suggestions, and the add flow, the same on both Macs. The path is typed (a
/// laptop's Finder shows the wrong Mac), completed from the Studio's directory names, and
/// previewed by the Studio before anything is added (`ProjectSourcesModel+Projects`).
@MainActor
@Observable
public final class ProjectSourcesModel {
    public static let initialPath = "~/"
    static let maxSuggestions = 6

    /// As the Studio last scanned them; nil until it answers.
    public private(set) var statuses: [ProjectSourceStatus]?
    /// Sources removed here that the Studio still lists: held behind an Undo toast, or sent.
    public private(set) var hiddenPaths: Set<String> = []
    /// Removals sent and not yet answered by a list without them or an error, which puts
    /// them back.
    private(set) var removalsInFlight: Set<String> = []

    /// The folder sources Settings lists: the Studio's, less those just removed here.
    public var shownFolderSources: [ProjectSourceStatus] {
        folderSources.filter { !hiddenPaths.contains($0.source.path) }
    }
    public private(set) var isAdding = false
    public var draftPath = ProjectSourcesModel.initialPath {
        didSet { draftChanged() }
    }
    /// nil: let the Studio detect it.
    public var draftKind: ProjectSourceKind? {
        didSet { requestPreview() }
    }
    public var draftDepth = 1 {
        didSet { requestPreview() }
    }
    /// The user's yes to adding the whole home folder.
    public var confirmsHome = false
    public private(set) var preview: ProjectSourcePreview?
    public private(set) var listing: DirectoryListing?
    /// An add was sent and not yet answered.
    public private(set) var isSubmitting = false
    /// Why the last add or remove was refused.
    public private(set) var submitError: String?
    /// Bumped when the path field should take the keyboard.
    public private(set) var focusToken = 0
    /// Something outside Settings asked for the add flow or the suggestions; Settings shows Projects.
    public internal(set) var pendingOpen = false

    // MARK: Projects and suggestions (P1)

    /// The projects the user added, in the Studio's order.
    public internal(set) var explicitProjects: [ProjectSourceStatus] = []
    /// The folders that suggest projects.
    public internal(set) var folderSources: [ProjectSourceStatus] = []
    /// Every folder's suggestions, each once, by name.
    public internal(set) var projectSuggestions: [ProjectInfo] = []
    /// The suggestion the keyboard is on.
    public internal(set) var highlightedSuggestion = 0
    /// The project being added (from a suggestion or an undo), until the Studio answers.
    public internal(set) var addingProject: String?
    /// Why the last project add was refused.
    public internal(set) var projectError: String?
    /// The project just removed, while its undo is offered (only once the Studio's list
    /// confirms the removal, and only for a project inside a folder source).
    public internal(set) var removed: ProjectSource?
    /// A removal sent and not yet confirmed by the Studio's list, and whether it may be undone.
    public internal(set) var pendingRemoval: (source: ProjectSource, undoable: Bool)?
    /// A project outside every folder source whose removal waits for a second press: it
    /// could not be added back from here.
    public internal(set) var confirmingRemoval: String?
    /// An undo pressed while another add was in flight: sent once that one is answered.
    public internal(set) var queuedAdd: String?
    /// Bumped when the suggestions list should take the keyboard.
    public internal(set) var suggestionsFocusToken = 0

    @ObservationIgnored var send: (ClientMessage) -> Void = { _ in }
    /// How long typing settles before the Studio is asked; nil asks at once (tests).
    @ObservationIgnored var settle: Duration? = .milliseconds(200)
    /// The path of the add in flight (`isSubmitting`), as sent.
    @ObservationIgnored private(set) var submittingPath: String?
    @ObservationIgnored private var lastBrowsed: String?
    @ObservationIgnored private var pending: Task<Void, Never>?

    public init() {}

    // MARK: Flow

    /// Asks the Studio for its sources.
    public func load() {
        send(.listProjectSources)
    }

    /// From the sidebar's "N suggestions": Settings opens on Projects, on the suggestions.
    public func requestSuggestions() {
        pendingOpen = true
        suggestionsFocusToken += 1
    }

    /// From the sidebar or New Session: Settings opens on Projects with the add flow.
    public func requestAdd() {
        pendingOpen = true
        beginAdding()
    }

    /// Whether Settings should switch to Projects; the request is used up.
    public func consumeOpenRequest() -> Bool {
        defer { pendingOpen = false }
        return pendingOpen
    }

    public func beginAdding() {
        if !isAdding {
            isAdding = true
            lastBrowsed = nil
            draftChanged()
        }
        focusToken += 1
    }

    public func cancelAdding() {
        pending?.cancel()
        isAdding = false
        isSubmitting = false
        submitError = nil
        draftKind = nil
        draftDepth = 1
        confirmsHome = false
        preview = nil
        listing = nil
        lastBrowsed = nil
        draftPath = Self.initialPath
    }

    /// Completes the path with a suggested directory.
    public func choose(_ name: String) {
        guard let parts = Self.split(draftPath) else { return }
        draftPath = (parts.parent == "/" ? "" : parts.parent) + "/" + name + "/"
        focusToken += 1
    }

    /// The path as it would be sent: trimmed, without a trailing slash.
    public var path: String {
        var path = draftPath.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// The Studio's preview for exactly what the form says now, once it has answered.
    public var currentPreview: ProjectSourcePreview? {
        guard let preview, preview.path == path, draftKind == nil || preview.kind == draftKind,
              preview.depth == draftDepth || preview.kind == .project
        else { return nil }
        return preview
    }

    /// The directory names that complete the last part of the path.
    public var suggestions: [String] {
        guard let parts = Self.split(draftPath), let listing, listing.path == parts.parent else { return [] }
        let matching = listing.names.filter { name in
            name.lowercased().hasPrefix(parts.partial.lowercased()) && name != parts.partial
        }
        return Array(matching.prefix(Self.maxSuggestions))
    }

    public var canSubmit: Bool {
        guard !isSubmitting, let preview = currentPreview, preview.refusal == nil else { return false }
        return !preview.needsConfirmation || confirmsHome
    }

    /// The add request the form describes, once it can be sent; marks it in flight.
    func submission() -> (path: String, kind: ProjectSourceKind?, depth: Int, confirmHome: Bool)? {
        guard canSubmit, let preview = currentPreview else { return nil }
        isSubmitting = true
        submittingPath = path
        submitError = nil
        return (path, preview.kind, preview.depth, preview.needsConfirmation && confirmsHome)
    }

    func hide(_ path: String) {
        hiddenPaths.insert(path)
    }

    func unhide(_ path: String) {
        hiddenPaths.remove(path)
    }

    /// A removal went to the Studio; its answer is the new list, or an error.
    func removalSent(_ path: String) {
        removalsInFlight.insert(path)
    }

    func submitFailed(_ message: String) {
        isSubmitting = false
        submitError = message
    }

    // MARK: Studio answers

    /// Takes the sources messages; false for any other.
    func apply(_ message: ServerMessage) -> Bool {
        switch message {
        case .projectSources(let list):
            statuses = list
            // A removed source the Studio no longer lists is done: nothing left to hide or
            // wait for. One it still lists (a list sent for another reason) stays pending.
            let listed = Set(list.map(\.source.path))
            hiddenPaths.formIntersection(listed)
            removalsInFlight.formIntersection(listed)
            derive(list)
            if isSubmitting { cancelAdding() }
            submitError = nil
        case .projectSourcePreview(let answer):
            preview = answer
        case .directoryListing(let answer):
            listing = answer
        default:
            return false
        }
        return true
    }

    /// An error while a project add or removal, or a source add, was in flight is its
    /// refusal; true when it was taken. An error while a source removal from an Undo toast is
    /// in flight puts that source back with the reason; on its own it is not taken, as it may
    /// be about something else, so it still shows.
    func noteError(_ text: String) -> Bool {
        if !removalsInFlight.isEmpty {
            hiddenPaths.subtract(removalsInFlight)
            removalsInFlight = []
            submitError = text
        }
        if addingProject != nil {
            addingProject = nil
            projectError = text
            return true
        }
        if pendingRemoval != nil {
            pendingRemoval = nil
            projectError = text
            return true
        }
        guard isSubmitting else { return false }
        submitFailed(text)
        return true
    }

    /// A removal could not be written to the Studio: its source comes back with `reason`.
    func removalFailed(_ path: String, reason: String) {
        removalsInFlight.remove(path)
        hiddenPaths.remove(path)
        submitFailed(reason)
    }

    // MARK: Asking the Studio

    private func draftChanged() {
        guard isAdding else { return }
        confirmsHome = false
        requestPreview()
    }

    private func requestPreview() {
        guard isAdding else { return }
        pending?.cancel()
        guard let settle else {
            flush()
            return
        }
        pending = Task { [weak self] in
            try? await Task.sleep(for: settle)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Asks for the folder being typed in (once per folder) and the preview of the path.
    private func flush() {
        if let parent = Self.split(draftPath)?.parent, parent != lastBrowsed {
            lastBrowsed = parent
            send(.browseDirectory(path: parent))
        }
        if !path.isEmpty {
            send(.previewProjectSource(path: path, kind: draftKind, depth: draftDepth))
        }
    }

    /// "~/code/ma" → ("~/code", "ma"); "~/code/" → ("~/code", ""); nil without a folder part.
    static func split(_ text: String) -> (parent: String, partial: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slash = trimmed.lastIndex(of: "/") else { return nil }
        let parent = String(trimmed[..<slash])
        let partial = String(trimmed[trimmed.index(after: slash)...])
        return (parent.isEmpty ? "/" : parent, partial)
    }
}
