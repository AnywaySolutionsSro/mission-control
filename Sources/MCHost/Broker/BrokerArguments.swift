import Foundation

public enum BrokerArgumentError: Error, Equatable, Sendable {
    /// An argument that is no option of this program.
    case unknownOption
    /// The option is the last argument: its value is missing.
    case missingValue(String)
    /// The option may be given once and was given again.
    case duplicate(String)
    /// A required option is absent.
    case missing(String)
    /// The option's value is refused.
    case invalid(String)
}

/// What `octopod-agentd` is started with. Everything comes from the argument array: the
/// broker reads no configuration from its environment and nothing from stdin.
///
/// ```
/// octopod-agentd --session <uuid> --data-root <path> --agent <path> --cwd <path>
///                [--arg <argument>]… [--ephemeral <base64 prefix>]… [--keep-awake] [--detach]
///                [--report-ready]
/// ```
///
/// There is no option that names an address or a port: a broker has no network.
///
/// The agent's environment is not part of the array, because every user of the machine can
/// read a process's arguments. The agent gets the broker's own environment, passed through
/// `AgentEnvironment.scrubbed` (see `BrokerMain`). So `parse` returns an empty
/// `agent.environment`, and whoever launches the broker gives the launcher the environment
/// the agent should have.
public struct BrokerArguments: Equatable, Sendable {
    public static let program = "octopod-agentd"
    static let maxAgentArguments = 1_024
    static let maxArgumentBytes = 128 << 10
    static let maxPathBytes = 1_023
    static let maxEphemeralPrefixes = 16
    static let maxPrefixBytes = 256

    enum Option: String {
        case session = "--session"
        case dataRoot = "--data-root"
        case agent = "--agent"
        case directory = "--cwd"
        case argument = "--arg"
        case ephemeral = "--ephemeral"
        case keepAwake = "--keep-awake"
        case detach = "--detach"
        case reportReady = "--report-ready"

        /// A flag stands alone; every other option takes the argument after it, whatever it is.
        var isFlag: Bool { self == .keepAwake || self == .detach || self == .reportReady }
        var repeats: Bool { self == .argument || self == .ephemeral }
    }

    public let sessionId: String
    /// The app's data folder: the journal, `meta.json` and the socket live under `agents/` in it.
    public let dataRoot: URL
    /// The agent to run. Its `environment` is not carried in the argument array.
    public let agent: TransportSpec
    /// An agent line that starts with one of these is ephemeral (see `Journal`).
    public let ephemeralPrefixes: [Data]
    /// Hold the keep-awake assertion while the agent works and no host is attached.
    public let keepAwake: Bool
    /// Launcher mode: start the broker as a process of its own and return.
    public let detach: Bool
    /// The launcher waits on descriptor 3 for one byte: the status with which the broker
    /// started or failed to (`BrokerDetach`). Only the launcher sets this, for its copy.
    public let reportsReady: Bool

    /// The URLs are kept in one form, so a value equals the one parsed from its own arguments.
    public init(
        sessionId: String, dataRoot: URL, agent: TransportSpec, ephemeralPrefixes: [Data], keepAwake: Bool, detach: Bool,
        reportsReady: Bool = false
    ) {
        self.reportsReady = reportsReady
        self.sessionId = sessionId
        self.dataRoot = URL(fileURLWithPath: dataRoot.path, isDirectory: true)
        self.agent = TransportSpec(
            executable: URL(fileURLWithPath: agent.executable.path, isDirectory: false), arguments: agent.arguments,
            environment: agent.environment, workingDirectory: URL(fileURLWithPath: agent.workingDirectory.path, isDirectory: true))
        self.ephemeralPrefixes = ephemeralPrefixes
        self.keepAwake = keepAwake
        self.detach = detach
    }

    /// The argument array that `parse` reads back, the program's name first.
    public func argv(detach: Bool, reportsReady: Bool = false) -> [String] {
        var argv = [
            Self.program, Option.session.rawValue, sessionId, Option.dataRoot.rawValue, dataRoot.path,
            Option.agent.rawValue, agent.executable.path, Option.directory.rawValue, agent.workingDirectory.path,
        ]
        argv += agent.arguments.flatMap { [Option.argument.rawValue, $0] }
        argv += ephemeralPrefixes.flatMap { [Option.ephemeral.rawValue, $0.base64EncodedString()] }
        if keepAwake { argv.append(Option.keepAwake.rawValue) }
        if detach { argv.append(Option.detach.rawValue) }
        if reportsReady || self.reportsReady { argv.append(Option.reportReady.rawValue) }
        return argv
    }

    /// Reads an argument array (its first element is the program's name). Throws for an
    /// unknown option, a missing or repeated one, a session id that is not a UUID, a path
    /// that is not absolute and plain, and a data folder whose socket would not fit `sun_path`.
    public static func parse(_ argv: [String]) throws(BrokerArgumentError) -> BrokerArguments {
        let given = try options(argv)
        let sessionId = try value(of: .session, in: given)
        guard BrokerPaths.isSessionId(sessionId) else { throw .invalid(Option.session.rawValue) }
        let dataRoot = URL(fileURLWithPath: try path(of: .dataRoot, in: given), isDirectory: true)
        guard (try? BrokerPaths(dataRoot: dataRoot).socket(sessionId)) != nil else { throw .invalid(Option.dataRoot.rawValue) }
        let executable = try path(of: .agent, in: given)
        let directory = try path(of: .directory, in: given)
        let arguments = given[.argument] ?? []
        guard arguments.count <= maxAgentArguments, arguments.allSatisfy({ $0.utf8.count <= maxArgumentBytes }) else {
            throw .invalid(Option.argument.rawValue)
        }
        let prefixes = (given[.ephemeral] ?? []).compactMap(prefix)
        guard prefixes.count == given[.ephemeral, default: []].count, prefixes.count <= maxEphemeralPrefixes else {
            throw .invalid(Option.ephemeral.rawValue)
        }
        return BrokerArguments(
            sessionId: sessionId, dataRoot: dataRoot,
            agent: TransportSpec(
                executable: URL(fileURLWithPath: executable, isDirectory: false), arguments: arguments, environment: [:],
                workingDirectory: URL(fileURLWithPath: directory, isDirectory: true)),
            ephemeralPrefixes: prefixes, keepAwake: given[.keepAwake] != nil, detach: given[.detach] != nil,
            reportsReady: given[.reportReady] != nil)
    }

    /// Each option that was given, with its values in order. A flag has one empty value.
    private static func options(_ argv: [String]) throws(BrokerArgumentError) -> [Option: [String]] {
        var given: [Option: [String]] = [:]
        var rest = argv.dropFirst()
        while let name = rest.popFirst() {
            guard let option = Option(rawValue: name) else { throw .unknownOption }
            guard option.repeats || given[option] == nil else { throw .duplicate(name) }
            var value = ""
            if !option.isFlag {
                guard let next = rest.popFirst() else { throw .missingValue(name) }
                value = next
            }
            given[option, default: []].append(value)
        }
        return given
    }

    private static func value(of option: Option, in given: [Option: [String]]) throws(BrokerArgumentError) -> String {
        guard let value = given[option]?.first else { throw .missing(option.rawValue) }
        return value
    }

    private static func path(of option: Option, in given: [Option: [String]]) throws(BrokerArgumentError) -> String {
        let value = try value(of: option, in: given)
        guard isPath(value) else { throw .invalid(option.rawValue) }
        return value
    }

    /// An absolute path in its plain form: no `.` or `..` part, no doubled or trailing slash
    /// and no control character. A path like that names the same file wherever it is used.
    static func isPath(_ text: String) -> Bool {
        guard text.hasPrefix("/"), text.utf8.count <= maxPathBytes,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return false }
        return text == "/" || text.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part != "." && part != ".."
        }
    }

    /// A prefix is 1 to `maxPrefixBytes` bytes, as Base64: it may hold any byte.
    private static func prefix(_ text: String) -> Data? {
        guard let data = Data(base64Encoded: text), (1...maxPrefixBytes).contains(data.count) else { return nil }
        return data
    }
}
