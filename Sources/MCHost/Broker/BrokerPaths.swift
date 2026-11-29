import Foundation

public enum BrokerPathError: Error, Equatable, Sendable {
    /// Not a UUID: it would not name a folder safely.
    case invalidSessionId
    /// The socket's path does not fit `sun_path`.
    case socketPathTooLong
}

/// Where the brokers' files live under the app's data folder:
/// `agents/<sessionId>/` (a session's journal and `meta.json`), `agents/<12 hex>.sock`
/// (its socket) and `bin/octopod-agentd-<build>` (the installed broker).
public struct BrokerPaths: Sendable, Equatable {
    /// The longest socket path in bytes: `sun_path` holds 104 with its NUL.
    public static let maxSocketPath = 103
    static let metaName = "meta.json"

    public let dataRoot: URL

    public init(dataRoot: URL) {
        self.dataRoot = dataRoot
    }

    /// The folder that holds one folder per session, and the sockets.
    public var agents: URL { dataRoot.appendingPathComponent("agents", isDirectory: true) }

    /// `<root>/agents/<sessionId>`. The id is used as it is given, so it still equals the store's.
    public func folder(_ sessionId: String) throws(BrokerPathError) -> URL {
        guard Self.isSessionId(sessionId) else { throw .invalidSessionId }
        return agents.appendingPathComponent(sessionId, isDirectory: true)
    }

    /// `<root>/agents/<first 12 hex digits of the id, lower case>.sock`.
    public func socket(_ sessionId: String) throws(BrokerPathError) -> URL {
        guard Self.isSessionId(sessionId) else { throw .invalidSessionId }
        let name = String(sessionId.lowercased().filter { $0 != "-" }.prefix(12)) + ".sock"
        let url = agents.appendingPathComponent(name, isDirectory: false)
        guard url.path.utf8.count <= Self.maxSocketPath else { throw .socketPathTooLong }
        return url
    }

    /// `<root>/agents/<sessionId>/meta.json`.
    public func meta(_ sessionId: String) throws(BrokerPathError) -> URL {
        try folder(sessionId).appendingPathComponent(Self.metaName, isDirectory: false)
    }

    /// `<root>/bin/octopod-agentd-<build>`. Any byte of `build` that is not allowed in a build
    /// name becomes `_`, so the result is always one file directly in `bin`.
    public func installedBinary(build: String) -> URL {
        let safe = build.utf8.map { byte -> UInt8 in
            guard BrokerProtocol.isBuildByte(byte) else { return UInt8(ascii: "_") }
            return byte
        }
        return dataRoot.appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("octopod-agentd-" + String(decoding: safe, as: UTF8.self), isDirectory: false)
    }

    /// A UUID in its text form, `8-4-4-4-12` hex digits in either case, and nothing else.
    public static func isSessionId(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        return bytes.enumerated().allSatisfy { index, byte in
            guard ![8, 13, 18, 23].contains(index) else { return byte == UInt8(ascii: "-") }
            return UInt8(ascii: "0")...UInt8(ascii: "9") ~= byte || UInt8(ascii: "a")...UInt8(ascii: "f") ~= byte
                || UInt8(ascii: "A")...UInt8(ascii: "F") ~= byte
        }
    }
}
