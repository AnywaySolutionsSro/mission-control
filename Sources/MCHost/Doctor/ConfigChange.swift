import Darwin
import Foundation
import MCProtocol

/// A file a doctor's config change may write (spec §15.4, as `CLAUDE.md` allows it): of the
/// user's own agent config only `~/.claude/settings.json` and `~/.codex/config.toml`, and in
/// the attached project its `.claude/settings.json`, `.claude/settings.local.json`,
/// `.mcp.json`, `AGENTS.md` and `CLAUDE.md`. Nothing else can be named: a proposal takes one
/// of these raw values, never a path.
enum WritableTarget: String, CaseIterable, Sendable {
    case claudeUserSettings = "claude-user-settings"
    case codexConfig = "codex-config"
    case claudeProjectSettings = "claude-project-settings"
    case claudeProjectLocalSettings = "claude-project-local-settings"
    case projectMcp = "project-mcp"
    case agentsMd = "agents-md"
    case claudeMd = "claude-md"

    /// How its content is read and checked.
    enum Format: Sendable {
        case json, toml, text
    }

    /// Its place below the home folder or, for a project's file, below the project.
    var relativePath: String {
        switch self {
        case .claudeUserSettings, .claudeProjectSettings: ".claude/settings.json"
        case .claudeProjectLocalSettings: ".claude/settings.local.json"
        case .codexConfig: ".codex/config.toml"
        case .projectMcp: ".mcp.json"
        case .agentsMd: "AGENTS.md"
        case .claudeMd: "CLAUDE.md"
        }
    }

    var isProjectScope: Bool {
        self != .claudeUserSettings && self != .codexConfig
    }

    var format: Format {
        switch self {
        case .codexConfig: .toml
        case .agentsMd, .claudeMd: .text
        case .claudeUserSettings, .claudeProjectSettings, .claudeProjectLocalSettings, .projectMcp: .json
        }
    }

    /// The doctor's read target for the same file, whose validity check the result must pass.
    var configTarget: ConfigTarget? {
        switch self {
        case .claudeUserSettings: .claudeUserSettings
        case .claudeProjectSettings: .claudeProjectSettings
        case .claudeProjectLocalSettings: .claudeProjectLocalSettings
        case .codexConfig: .codexConfig
        case .projectMcp: .projectMcp
        case .agentsMd, .claudeMd: nil
        }
    }

    /// A Claude settings file: only `ConfigChangePolicy.editableSettingsKeys` may change in it.
    var isClaudeSettings: Bool {
        self == .claudeUserSettings || self == .claudeProjectSettings || self == .claudeProjectLocalSettings
    }

    /// How a file the proposal cannot name is called in a refusal: the doctor's read target
    /// (`codex-hooks` is `~/.codex/hooks.json`), else the name as given, cleaned.
    static func shownName(of named: String) -> String {
        guard let target = ConfigTarget(rawValue: named) else { return ConfigRedactor.shownName(named, maxBytes: 80) }
        return target.isProjectScope ? target.relativePath : "~/" + target.relativePath
    }
}

/// One file of a change, built by the host: where it is, its bytes before (nil: it does not
/// exist yet) and after, the mode it is written with, and what the card shows (`wire`).
struct PlannedChange: Equatable, Sendable {
    let path: String
    let old: Data?
    let new: Data
    let mode: mode_t
    let wire: ConfigFileChange
}

/// A change as the host stored it in its message (`ThreadAction.configChange`), made into
/// files to write again at the click: the paths resolved and checked as at the proposal,
/// the diff replayed on the file as it is now, and the result checked again.
enum ConfigChangeReplay {
    enum Failure: Error, Equatable {
        /// The file is no longer what the diff was made from.
        case changed(String)
        /// It no longer passes the proposal's checks (named, resolved, or its result).
        case refused(ConfigChangePolicy.Refusal)
    }

    /// The files to apply.
    static func changes(_ files: [ConfigFileChange], roots: AgentConfigRoots) throws(Failure) -> [PlannedChange] {
        var changes: [PlannedChange] = []
        for file in files {
            let place = try located(file, roots: roots, asProposed: true)
            let current = ConfigWriter.readRegular(place.path, maxBytes: ConfigChangePolicy.maxBytes)
            guard ConfigWriter.sha256(current?.data) == file.baseSHA256 else { throw .changed(file.displayPath) }
            let old = current.map { String(decoding: $0.data, as: UTF8.self) } ?? ""
            guard let new = UnifiedDiff.apply(file.diff, to: old), ConfigWriter.sha256(Data(new.utf8)) == file.newSHA256 else {
                throw .changed(file.displayPath)
            }
            do {
                try ConfigChangePolicy.check(place.target, old: current.map { _ in old }, new: new)
            } catch {
                throw .refused(error)
            }
            let mode = current?.mode ?? (file.executable ? 0o755 : 0o644)
            changes.append(PlannedChange(path: place.path, old: current?.data, new: Data(new.utf8), mode: mode, wire: file))
        }
        return changes
    }

    /// The files to undo: each resolved again where the change wrote it. Only `path` and
    /// `wire` mean anything here; the bytes are the backup's and the file's own.
    static func located(_ files: [ConfigFileChange], roots: AgentConfigRoots) throws(Failure) -> [PlannedChange] {
        var changes: [PlannedChange] = []
        for file in files {
            let place = try located(file, roots: roots, asProposed: false)
            changes.append(PlannedChange(path: place.path, old: nil, new: Data(), mode: 0, wire: file))
        }
        return changes
    }

    /// The real path of a stored file: its target resolved again, which must still lead to
    /// the path the card showed (and, `asProposed`, still exist exactly when it did then).
    private static func located(
        _ file: ConfigFileChange, roots: AgentConfigRoots, asProposed: Bool
    ) throws(Failure) -> (target: WritableTarget, path: String) {
        guard let target = WritableTarget(rawValue: file.target) else {
            throw .refused(.notAllowed(WritableTarget.shownName(of: file.target)))
        }
        let place: ConfigChangePolicy.Place
        do {
            place = try ConfigChangePolicy.place(target, path: nil, roots: roots)
        } catch {
            throw .refused(error)
        }
        guard roots.tilde(place.path) == file.displayPath, !asProposed || place.exists != file.isNew else {
            throw .changed(file.displayPath)
        }
        return (target, place.path)
    }
}
