import Foundation

/// What a broker writes about itself into `<root>/agents/<sessionId>/meta.json`, so a host
/// that starts later can find it, check it and, when it is gone, reap its agent.
public struct BrokerMeta: Codable, Sendable, Equatable {
    /// The file is small; anything longer is not read.
    public static let maxBytes = 16 << 10
    static let maxExecutableBytes = 1_024

    public let sessionId: String
    /// The build of the broker that runs this session.
    public let build: String
    public let `protocol`: Int
    public let broker: ProcessIdentity
    /// The agent's process, once it has started.
    public let agent: ProcessIdentity?
    public let agentExecutable: String
    public let journalVersion: Int
    /// The agent has exited and the journal is complete.
    public let final: Bool

    public init(
        sessionId: String, build: String, protocol: Int, broker: ProcessIdentity, agent: ProcessIdentity?,
        agentExecutable: String, journalVersion: Int, final: Bool
    ) {
        self.sessionId = sessionId
        self.build = build
        self.protocol = `protocol`
        self.broker = broker
        self.agent = agent
        self.agentExecutable = agentExecutable
        self.journalVersion = journalVersion
        self.final = final
    }

    /// Reads `url`, which must be the `meta.json` inside the folder named `sessionId`. Nil
    /// unless that folder is a private directory of this user, the file is a regular file of
    /// this user (neither may be a link), at most `maxBytes` long, complete, about that same
    /// session, and safe to act on (`isValid`).
    public static func read(_ url: URL, expecting sessionId: String) -> BrokerMeta? {
        let folder = url.deletingLastPathComponent()
        guard BrokerPaths.isSessionId(sessionId), folder.lastPathComponent == sessionId,
              SystemJournalFiles.isPrivateDirectory(folder.path),
              let data = try? SystemJournalFiles().read(url, limit: maxBytes + 1),
              let meta = try? BrokerLine.decode(BrokerMeta.self, from: data, maxBytes: maxBytes),
              meta.sessionId == sessionId, meta.isValid
        else { return nil }
        return meta
    }

    /// Replaces `url` with this value, mode 0600, through a temporary file and a rename: a
    /// reader sees the old file or the new one, never half of one.
    public func write(to url: URL) throws {
        try HostPaths.replaceAtomically(try BrokerLine.encode(self, maxBytes: Self.maxBytes), at: url.path, mode: 0o600)
    }

    /// Whether a host may act on it. The process ids are later used to signal a process and
    /// its group: 0, 1 and negative numbers would reach far more than one agent.
    var isValid: Bool {
        BrokerPaths.isSessionId(sessionId) && BrokerProtocol.isBuild(build) && `protocol` >= 1 && journalVersion >= 1
            && Self.isSafe(broker) && agent.map(Self.isSafe) != false
            && agentExecutable.hasPrefix("/") && agentExecutable.utf8.count <= Self.maxExecutableBytes && !agentExecutable.utf8.contains(0)
    }

    private static func isSafe(_ identity: ProcessIdentity) -> Bool {
        identity.pid > 1 && identity.pgid > 1
    }
}
