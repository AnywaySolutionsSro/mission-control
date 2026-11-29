import Foundation
import MCProtocol
import Synchronization

/// Runs the one fixed update of an outdated-package suggestion, on the user's click (spec
/// §17.4, ruling R38).
///
/// The command never comes from the store or the wire: it is built from the item's kind, its
/// validated name and the target version of a fresh run of the package's check
/// (`UpdatePlan`). Before anything runs, that check runs again; when the package's versions
/// changed, or the command the card showed is not the one that would run, nothing runs. Only
/// Homebrew formulae and global npm, pnpm and pip `--user` packages can be updated: casks and
/// macOS updates never (ruling R36). One update at a time, no shell, no `sudo`, 15 minutes
/// at most; the runner (`CheckProcessRunner`) runs it in its own process group with the
/// checks' fixed environment and kills the group on a timeout.
struct UpdateRunner: Sendable {
    static let timeout: Duration = .seconds(900), maxLogBytes = 64 << 10
    static let softwareUpdateURL = "x-apple.systempreferences:com.apple.Software-Update-Settings.extension"
    /// The only program `openSoftwareUpdate` runs, with `softwareUpdateURL` as its one argument.
    static let open = URL(fileURLWithPath: "/usr/bin/open")
    /// An update printing more than this is stopped; only the last `maxLogBytes` are shown.
    static let outputLimit = 16 << 20
    /// The status of an update stopped after `timeout` (as `timeout(1)` reports it).
    static let timedOutStatus: Int32 = 124
    /// The status of an update that could not start or finish for another reason.
    static let notFinishedStatus: Int32 = 126

    /// The texts of the refusals: nothing ran.
    enum Refusal {
        static let changed = "the versions changed; the list was refreshed"
        static let busy = "another update is running"
        static let cask = "a cask is updated by hand: copy its command"
        static let macOS = "macOS updates are installed from Software Update"
        static let notRunnable = "this suggestion has no update to run"
        static let unknown = "no such suggestion"
        static let notInstalled = "the package manager is no longer installed; the list was refreshed"
        static let unsafe = "Octopod does not update this package"
        static let commandChanged = "the command changed; the list was refreshed"

        static func checkFailed(_ reason: String) -> String { "the versions could not be checked again: \(reason)" }
    }

    /// Runs the update (`timeout`, `outputLimit`).
    let runner: any ProcessRunning
    /// Runs the check again and opens Software Update (the checks' limits).
    let checkRunner: any ProcessRunning
    let tools: ToolLocator
    /// Shared by every copy: one update at a time.
    let gate = UpdateGate()

    /// The update runner of the app's checks: the same folder, environment and process groups
    /// as `runner`, with the update's limits. Any other runner (tests) is used as it is.
    static func standard(checks runner: any ProcessRunning, tools: ToolLocator) -> UpdateRunner {
        guard let checks = runner as? CheckProcessRunner else { return UpdateRunner(runner: runner, checkRunner: runner, tools: tools) }
        let update = CheckProcessRunner(
            directory: checks.directory, environment: checks.environment, timeout: timeout, outputLimit: outputLimit,
            groups: checks.groups)
        return UpdateRunner(runner: update, checkRunner: runner, tools: tools)
    }

    /// Re-checks `suggestion` with `recheck` (its kind's check) and, when its facts and its
    /// command are still those the user saw, runs that one command. `onLog` gets the whole log
    /// so far each time it changes: first the command, then its sanitized output.
    func run(
        _ suggestion: Suggestion, recheck: any InitiativeCheck, onLog: @escaping @Sendable (String) -> Void
    ) async -> UpdateState {
        guard let plan = UpdatePlan(kind: suggestion.kind) else { return .refused(Self.refusal(for: suggestion.kind)) }
        guard suggestion.id == Suggestion.id(kind: suggestion.kind, subject: suggestion.subject),
              recheck.kinds.contains(suggestion.kind)
        else { return .refused(Refusal.notRunnable) }
        guard gate.enter() else { return .refused(Refusal.busy) }
        defer { gate.leave() }
        let command: [String]
        switch await prepare(suggestion, plan: plan, recheck: recheck) {
        case .success(let built): command = built
        case .failure(let refusal): return .refused(refusal.text)
        }
        let shown = "$ " + Self.shown(command)
        onLog(shown)
        let (state, output) = await execute(command)
        onLog(Self.logTail([shown] + output))
        return state
    }

    /// The command to run, once the check ran again and agrees with the item.
    private func prepare(_ suggestion: Suggestion, plan: UpdatePlan, recheck: any InitiativeCheck) async -> Result<[String], RefusalText> {
        let fresh: [SuggestionFact]
        switch await recheck.run(checkRunner, tools: tools) {
        case .facts(let facts, _): fresh = facts
        case .notInstalled: return .failure(RefusalText(Refusal.notInstalled))
        case .failed(let reason): return .failure(RefusalText(Refusal.checkFailed(reason)))
        }
        guard let current = fresh.first(where: { $0.kind == suggestion.kind && $0.subject == suggestion.subject }),
              current.facts == suggestion.facts
        else { return .failure(RefusalText(Refusal.changed)) }
        guard let command = plan.command(name: suggestion.subject, facts: current.facts, tools: tools) else {
            return .failure(RefusalText(Refusal.unsafe))
        }
        // What the card showed must be exactly what runs.
        guard case .runUpdate(let shown) = suggestion.action, shown == command else {
            return .failure(RefusalText(Refusal.commandChanged))
        }
        return .success(command)
    }

    /// Runs `command` and says how it ended, with the lines of its log.
    private func execute(_ command: [String]) async -> (UpdateState, [String]) {
        do {
            let result = try await runner.run(URL(fileURLWithPath: command[0]), Array(command.dropFirst()), stdin: nil)
            let lines = Self.lines(result.stdout) + Self.lines(result.stderr)
            return (result.status == 0 ? .succeeded : .failed(status: result.status), lines)
        } catch ProcessRunnerError.timedOut {
            return (.failed(status: Self.timedOutStatus), ["The update took longer than 15 minutes and was stopped."])
        } catch ProcessRunnerError.outputTooLarge {
            return (.failed(status: Self.notFinishedStatus), ["The update printed more than 16 MiB and was stopped."])
        } catch {
            return (.failed(status: Self.notFinishedStatus), ["The update could not run to its end."])
        }
    }

    /// Opens Software Update on the Studio: `/usr/bin/open` with the fixed URL, nothing else.
    /// True when `open` exited with status 0.
    func openSoftwareUpdate() async -> Bool {
        let result = try? await checkRunner.run(Self.open, [Self.softwareUpdateURL], stdin: nil)
        return result?.status == 0
    }

    static func refusal(for kind: Suggestion.Kind) -> String {
        switch kind {
        case .brewCask: Refusal.cask
        case .macOSUpdate: Refusal.macOS
        default: Refusal.notRunnable
        }
    }

    /// A command as the card shows it: the program's name, then its arguments.
    static func shown(_ command: [String]) -> String {
        ([URL(fileURLWithPath: command[0]).lastPathComponent] + command.dropFirst()).joined(separator: " ")
    }

    /// The last `maxLogBytes * 4` bytes of `data` as clean lines: escape sequences, control,
    /// bidi and hidden characters removed, one line per line (a carriage return ends one too).
    static func lines(_ data: Data) -> [String] {
        let text = String(decoding: data.suffix(maxLogBytes * 4), as: UTF8.self)
        return text.split(whereSeparator: \.isNewline)
            .map { TextSanitizer.plain(String($0), maxLength: maxLineCharacters) }
            .filter { !$0.isEmpty }
    }

    /// A clean line longer than this is cut, with "…".
    static let maxLineCharacters = 2_000

    /// The last whole lines of `lines` that fit in `maxLogBytes`, joined by newlines.
    static func logTail(_ lines: [String]) -> String {
        var kept: [String] = []
        var bytes = 0
        for line in lines.reversed() {
            bytes += line.utf8.count + 1
            guard bytes <= maxLogBytes + 1 else { break }
            kept.append(line)
        }
        return kept.reversed().joined(separator: "\n")
    }
}

/// A refusal's text, as an error so it can travel in a `Result`.
private struct RefusalText: Error {
    let text: String
    init(_ text: String) { self.text = text }
}

/// One update at a time, across every copy of an `UpdateRunner`.
final class UpdateGate: Sendable {
    private let running = Mutex(false)

    var isRunning: Bool { running.withLock { $0 } }

    /// False when an update already runs.
    func enter() -> Bool {
        running.withLock { busy in
            guard !busy else { return false }
            busy = true
            return true
        }
    }

    func leave() { running.withLock { $0 = false } }
}

/// The latest log of an update, for the message that says how it ended.
final class UpdateLog: Sendable {
    private let text = Mutex("")

    var value: String { text.withLock { $0 } }
    func set(_ log: String) { text.withLock { $0 = log } }
}

/// The host's own table of update commands (spec §17.1): which tool, which arguments, from
/// the kind, the validated name and the fresh target version. Nothing else is ever run.
struct UpdatePlan: Sendable {
    let tool: String
    let manager: PackageName.Manager
    /// Whether the version is part of the command; then it must be an exact version.
    let pinsVersion: Bool
    let arguments: @Sendable (_ name: String, _ version: String) -> [String]

    init?(kind: Suggestion.Kind) {
        switch kind {
        case .brewFormula: self.init("brew", .brew, pins: false) { name, _ in BrewCheck.upgrade(name) }
        case .npmGlobal: self.init("npm", .node, pins: true, NpmCheck.install)
        case .pnpmGlobal: self.init("pnpm", .node, pins: true, PnpmCheck.add)
        case .pipUser: self.init("python3", .pip, pins: true, PipCheck.upgrade)
        default: return nil
        }
    }

    private init(
        _ tool: String, _ manager: PackageName.Manager, pins: Bool,
        _ arguments: @escaping @Sendable (String, String) -> [String]
    ) {
        self.tool = tool
        self.manager = manager
        pinsVersion = pins
        self.arguments = arguments
    }

    /// The full command for `name` at the target of `facts` (`"<installed>-><target>"`), or
    /// nil when the name or version is not one this table runs, or the tool is not installed.
    func command(name: String, facts: String, tools: ToolLocator) -> [String]? {
        guard PackageName.parse(name, for: manager) == name, Self.isSafeName(name, manager: manager),
              !PackageEntry.isAgentCLI(name), let target = Self.target(of: facts),
              !pinsVersion || Self.isExact(target), let executable = tools.locate(tool)
        else { return nil }
        return [executable.path] + arguments(name, target)
    }

    /// The target version of `"<installed>-><target>"`. Versions hold no `>`, so the facts
    /// split in exactly two at it.
    static func target(of facts: String) -> String? {
        let parts = facts.split(separator: ">", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].hasSuffix("-"), parts[0].count > 1 else { return nil }
        return PackageVersion.parse(String(parts[1]))
    }

    /// An exact version: it starts with a digit and no part is a wildcard (`latest`, `x`,
    /// `1.x` are refused), so the tool installs exactly what the check reported.
    static func isExact(_ version: String) -> Bool {
        guard version.first?.isASCII == true, version.first?.isNumber == true else { return false }
        let wildcards: Set<Substring> = ["x", "X", "*"]
        return !version.split(whereSeparator: { ".-+_~".contains($0) }).contains(where: wildcards.contains)
    }

    /// A name the tool never reads as a file: no archive or formula-file ending, and for
    /// Homebrew a slash only in the full `owner/tap/name` form.
    static func isSafeName(_ name: String, manager: PackageName.Manager) -> Bool {
        let endings = [".tgz", ".tar.gz", ".tar", ".zip", ".whl", ".rb"]
        guard !endings.contains(where: { name.hasSuffix($0) }) else { return false }
        let slashes = name.filter { $0 == "/" }.count
        return manager != .brew || slashes == 0 || slashes == 2
    }
}

/// A check that remembers what its one run found, so the service can refresh the feed with
/// the result of the re-check an update made.
final class RecordingCheck: InitiativeCheck, Sendable {
    let base: any InitiativeCheck
    private let found = Mutex<CheckResult?>(nil)

    init(_ base: any InitiativeCheck) {
        self.base = base
    }

    var id: String { base.id }
    var kinds: [Suggestion.Kind] { base.kinds }
    var interval: TimeInterval { base.interval }
    /// What the run found, or nil before it ran.
    var result: CheckResult? { found.withLock { $0 } }

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        let result = await base.run(runner, tools: tools)
        found.withLock { $0 = result }
        return result
    }
}
