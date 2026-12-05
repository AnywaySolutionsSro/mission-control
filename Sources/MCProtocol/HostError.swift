import Foundation

/// A host's refusal or failure with its target (`ServerMessage.failure`). It replaces the
/// bare `ServerMessage.error(String)` for a client that announced
/// `ClientFeature.structuredErrors`: the client routes it by `subject` and `code` and shows
/// `message`, instead of guessing from the text which session or item it is about.
public struct HostError: Codable, Sendable, Hashable {
    /// `message` is cut to this many UTF-8 bytes, on a character boundary.
    public static let maxMessageBytes = 8 * 1024

    public let code: HostErrorCode
    /// What the error is about; nil when the host does not know (no request caused it).
    public let subject: HostErrorSubject?
    /// The human text, for display only. Never parsed.
    public let message: String
    /// Why a start or a resume failed (`HostFeature.startOutcomes`); nil for any other error,
    /// and from an older host.
    public let reason: StartFailureReason?

    public init(_ code: HostErrorCode, message: String, subject: HostErrorSubject? = nil, reason: StartFailureReason? = nil) {
        self.code = code
        self.subject = subject
        self.message = SupervisorContext.fit(message, bytes: Self.maxMessageBytes)
        self.reason = reason
    }

    /// The same error about `subject`.
    public func with(subject: HostErrorSubject?) -> HostError {
        HostError(code, message: message, subject: subject, reason: reason)
    }

    private enum CodingKeys: String, CodingKey {
        case code, subject, message, reason
    }

    /// Tolerant: a subject or a reason of the wrong shape is none, so the error still shows.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            try container.decode(HostErrorCode.self, forKey: .code),
            message: try container.decode(String.self, forKey: .message),
            subject: try? container.decodeIfPresent(HostErrorSubject.self, forKey: .subject),
            reason: (try? container.decodeIfPresent(StartFailureReason.self, forKey: .reason)) ?? nil)
    }
}

/// The stable kind of a `HostError`. The text may change between versions; these do not.
public enum HostErrorCode: String, Codable, Sendable, CaseIterable {
    /// The host refused the request; the message says why.
    case refused
    /// The request named a session the host does not have (or no longer has).
    case unknownSession
    /// The request named a project the host does not know.
    case unknownProject
    /// The request named a decision, idea, proposal, note or conversation the host does not have.
    case unknownItem
    /// What the request asked for does not exist, such as the logo of a project without one.
    case notFound
    /// The host could not read or write its store.
    case storeFailure
    /// The host cannot serve this kind of request now: no timeline, supervisor, health or ports.
    case unavailable
    /// Too many requests at once, or the target is busy with another one.
    case busy
    /// The request carried a value the host does not accept.
    case invalid
    /// The host does not know this request or command.
    case unsupported
    /// The host took the request, and running it failed.
    case failed
    /// The request needs a presence proof and carried none. Nothing was done: the client
    /// asks the person and sends the same request again with the proof.
    case presenceRequired
    /// The request was handed on, and whether it took effect is not known: a message that
    /// may not have been sent. The client neither repeats it nor reads it as refused.
    case outcomeUnknown
    /// A code from a newer host. It targets nothing more than its subject says.
    case unknown

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = HostErrorCode(rawValue: raw) ?? .unknown
    }
}

/// What a `HostError` is about. Each field is nil when the host does not know it, and when
/// a received value is out of bounds: an out-of-bounds field targets nothing.
public struct HostErrorSubject: Codable, Sendable, Hashable {
    public static let maxRequestBytes = 64
    public static let maxIdBytes = 128
    public static let maxPathBytes = 4096

    /// The request the error answers: its `ClientMessage` case name (`ClientMessage.requestName`).
    public let request: String?
    public let sessionId: String?
    /// The project path the request named, or the source path of a project source request.
    public let path: String?
    /// The item the request named: a decision, idea, proposal, upload, download, artifact or
    /// file search id, a git confirmation token, the command's name or the agent.
    public let itemId: String?
    /// The id the request carried for its answer (`runCommand`'s `requestId`), so an error
    /// settles that request and no other. Nil when it had none, and from an older host.
    public let requestId: UUID?

    public init(
        request: String? = nil, sessionId: String? = nil, path: String? = nil, itemId: String? = nil, requestId: UUID? = nil
    ) {
        self.request = request.flatMap(Self.validRequest)
        self.sessionId = sessionId.flatMap { Self.bounded($0, Self.maxIdBytes) }
        self.path = path.flatMap { Self.bounded($0, Self.maxPathBytes) }
        self.itemId = itemId.flatMap { Self.bounded($0, Self.maxIdBytes) }
        self.requestId = requestId
    }

    private enum CodingKeys: String, CodingKey {
        case request, sessionId, path, itemId, requestId
    }

    /// Tolerant per field: one field of the wrong type or size is dropped, not the error.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func field(_ key: CodingKeys) -> String? {
            (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil
        }
        self.init(
            request: field(.request), sessionId: field(.sessionId), path: field(.path), itemId: field(.itemId),
            requestId: field(.requestId).flatMap(UUID.init(uuidString:)))
    }

    /// True when the error answers a request of one of `names`.
    public func answers(_ names: String...) -> Bool {
        request.map(names.contains) ?? false
    }

    /// A case name: 1–64 ASCII letters and digits.
    private static func validRequest(_ value: String) -> String? {
        guard bounded(value, maxRequestBytes) != nil,
              value.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil) })
        else { return nil }
        return value
    }

    private static func bounded(_ value: String, _ maxBytes: Int) -> String? {
        (1...maxBytes).contains(value.utf8.count) ? value : nil
    }
}
