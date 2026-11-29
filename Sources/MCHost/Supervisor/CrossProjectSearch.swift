import Foundation
import MCProtocol

/// One literal search over several of the user's listed projects.
///
/// Each project is searched through its own `ProjectFiles`, so its root, its secrets and its
/// links are guarded exactly as in a run about that project, and one project's search cannot
/// reach another's files. A project is named the way the host lists it, never by a path.
/// The search is bounded per project and as a whole, and says what it left out.
enum CrossProjectSearch {
    static let maxProjects = 12
    static let maxMatches = 30
    static let maxBytesPerProject = 4 << 20
    static let maxBytes = 16 << 20
    /// A project's name as the model may give it: a folder name's length at most.
    static let maxNameBytes = 255
    /// A project's name as it is shown before each match.
    static let maxLabelBytes = 128
    static let tooManyProjects = "refused: name at most \(maxProjects) projects"
    static let matchesStopped = "(stopped at \(maxMatches) matches; there may be more: narrow the pattern or name fewer projects)"
    /// Seconds the whole search may take; asked before each project and each file.
    static let maxSeconds = 20
    static let noProjects = "refused: name the projects to search, or pass all: true"
    static let allStopped = "(search stopped: it read all it may across projects, or took too long; the rest were not searched)"

    static func stopped(_ label: String) -> String {
        "(\(label): search stopped: it reached a limit in this project)"
    }

    static func notRead(_ label: String, _ failure: ProjectFiles.Failure) -> String {
        "(\(label): not searched: \(failure.message))"
    }

    static func notSearched(_ count: Int) -> String {
        "(\(count) more listed projects were not searched: name the ones to search)"
    }

    static func skipped(_ count: Int) -> String {
        "(\(count) listed projects were skipped: a shared name, a folder listed twice, or one that cannot be opened)"
    }

    private struct Chosen {
        /// The listed name, as one clean line.
        let label: String
        let files: ProjectFiles
    }

    /// Lines holding `pattern` (as `ProjectFiles.search`) in the projects called `names`, or
    /// in the first 12 listed projects when `names` is nil, as `project: file:line: text`.
    /// At most 30 matches; at most `perProject` bytes read in one project and `total` in all;
    /// no project is started once `overdue` says so. A name that is not exactly one listed
    /// project refuses the whole search, and so does an empty list of names.
    static func run(
        _ pattern: String, names: [String]?, context: ToolContext, perProject: Int = maxBytesPerProject, total: Int = maxBytes,
        overdue: () -> Bool = ProjectFiles.deadline(after: maxSeconds)
    ) -> Result<String, ToolRefusal> {
        if let invalid = ProjectFiles.invalidPattern(pattern) { return .failure(ToolRefusal(invalid.message)) }
        var notes: [String] = []
        let chosen: [Chosen]
        if let names {
            switch named(names, context) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let found): chosen = found
            }
        } else {
            chosen = listed(context, notes: &notes)
        }
        var matches: [String] = []
        var read = 0
        var searched = 0
        for project in chosen {
            let budget = min(perProject, total - read)
            guard budget > 0, !overdue() else {
                notes.append(allStopped)
                break
            }
            // A folder that has gone, or is now on another machine, is said, not counted.
            if case .failure(let failure) = project.files.resolve(".") {
                notes.append(notRead(project.label, failure))
                continue
            }
            let found = project.files.search(
                pattern, in: nil, maxBytes: budget, maxMatches: maxMatches - matches.count, overdue: overdue)
            searched += 1
            read += found.bytesRead
            matches += found.matches.map { "\(project.label): \($0)" }
            if found.stopped { notes.append(stopped(project.label)) }
            if matches.count >= maxMatches {
                notes.append(matchesStopped)
                break
            }
        }
        let none = "(no matches in \(searched) project\(searched == 1 ? "" : "s"))"
        let lines = (matches.isEmpty ? [none] : matches) + notes
        return .success(SupervisorText.bounded(lines.joined(separator: "\n"), maxBytes: ProjectFiles.maxReadBytes))
    }

    /// The files of the one listed project called `name`, or why there is none. A name that
    /// is empty or longer than a folder's name is no project's, and is not looked up.
    static func files(named name: String, _ context: ToolContext) -> Result<(info: ProjectInfo, files: ProjectFiles), ToolRefusal> {
        guard !name.isEmpty, name.utf8.count <= maxNameBytes else { return .failure(ToolRefusal(ProjectLookup.unknownReason)) }
        switch context.project(name) {
        case .found(let info, let files): return .success((info, files))
        case .ambiguous: return .failure(ToolRefusal(ProjectLookup.ambiguousReason))
        case .unknown: return .failure(ToolRefusal(ProjectLookup.unknownReason))
        }
    }

    /// The named projects in the order named, each once.
    private static func named(_ names: [String], _ context: ToolContext) -> Result<[Chosen], ToolRefusal> {
        guard !names.isEmpty else { return .failure(ToolRefusal(noProjects)) }
        guard names.count <= maxProjects else { return .failure(ToolRefusal(tooManyProjects)) }
        var chosen: [Chosen] = []
        var roots: Set<String> = []
        for name in names {
            switch files(named: name, context) {
            case .failure(let refusal):
                return .failure(refusal)
            case .success(let found):
                if roots.insert(found.files.root).inserted { chosen.append(Chosen(label: label(found.info), files: found.files)) }
            }
        }
        return .success(chosen)
    }

    /// The first 12 listed projects that can be opened by their name, with notes on the rest.
    private static func listed(_ context: ToolContext, notes: inout [String]) -> [Chosen] {
        var chosen: [Chosen] = []
        var roots: Set<String> = []
        for info in context.projects.prefix(maxProjects) {
            guard case .success(let found) = files(named: info.name, context), roots.insert(found.files.root).inserted else { continue }
            chosen.append(Chosen(label: label(found.info), files: found.files))
        }
        let examined = min(context.projects.count, maxProjects)
        if chosen.count < examined { notes.append(skipped(examined - chosen.count)) }
        if context.projects.count > maxProjects { notes.append(notSearched(context.projects.count - maxProjects)) }
        return chosen
    }

    private static func label(_ info: ProjectInfo) -> String {
        ProjectFiles.shown(info.name, maxBytes: maxLabelBytes)
    }
}
