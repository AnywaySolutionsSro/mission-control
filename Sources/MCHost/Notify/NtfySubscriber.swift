import Foundation

/// A long-lived GET whose body is handed over byte by byte, so the subscriber can be
/// tested without a network.
public protocol NtfyStreaming: Sendable {
    /// Returns when the server ends the body; throws when it does not answer 200 or the
    /// connection fails. The next byte is read only after `onByte` returns.
    func read(_ url: URL, onByte: (UInt8) async -> Void) async throws
}

/// Cuts a byte stream into lines without ever holding more than `maxLineBytes`.
struct NtfyLineReader {
    /// A reply is about 400 bytes of JSON; anything much longer is not one.
    static let maxLineBytes = 4_096

    private var buffer: [UInt8] = []
    private var overflowed = false

    /// The finished line when `byte` ends one. A line over the cap is dropped whole.
    mutating func feed(_ byte: UInt8) -> [UInt8]? {
        guard byte == UInt8(ascii: "\n") else {
            if buffer.count < Self.maxLineBytes {
                buffer.append(byte)
            } else {
                overflowed = true
            }
            return nil
        }
        defer {
            buffer.removeAll(keepingCapacity: true)
            overflowed = false
        }
        return overflowed ? nil : buffer
    }
}

/// One message published to the reply topic.
struct NtfyReply: Equatable, Sendable {
    /// ntfy's message id, used to resume after a reconnect.
    let id: String
    let message: String

    private struct Wire: Decodable {
        let id: String
        let event: String
        let topic: String
        let message: String
    }

    /// The reply in one line of ntfy's JSON stream; nil for `open`, `keepalive` and other
    /// events, other topics, and anything malformed or oversized. Nothing here is trusted:
    /// the message still has to verify as a token.
    static func parse(_ line: [UInt8], topic: String) -> NtfyReply? {
        guard let wire = try? JSONDecoder().decode(Wire.self, from: Data(line)),
              wire.event == "message", wire.topic == topic,
              isSafeID(wire.id), wire.message.utf8.count <= PhoneTokenSigner.maxTokenBytes
        else { return nil }
        return NtfyReply(id: wire.id, message: wire.message)
    }

    /// The id goes into the next request's query, so only short ASCII letters and digits.
    static func isSafeID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 32 && id.utf8.allSatisfy { byte in
            (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x30 && byte <= 0x39)
        }
    }
}

/// Listens on the reply topic through ntfy's JSON stream (`GET <server>/<topic>/json`), an
/// outbound connection: no port is opened on this Mac. Reconnects with backoff and resumes
/// after the last message it saw, so a tap made during an outage still arrives.
struct NtfySubscriber: Sendable {
    static let backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30), .seconds(60)]

    let server: URL
    let host: String
    let topic: String
    let stream: any NtfyStreaming
    let clock: @Sendable () -> Date
    let sleep: @Sendable (Duration) async throws -> Void
    let log: @Sendable (String) -> Void

    /// Runs until its task is cancelled. Never logs the topic.
    func run(onReply: @Sendable (String) async -> Void) async {
        var since = String(Int64(clock().timeIntervalSince1970))
        var failures = 0
        var reported = false
        var wait = Duration.zero
        repeat {
            do {
                var reader = NtfyLineReader()
                try await stream.read(url(since: since)) { byte in
                    failures = 0
                    reported = false
                    guard let line = reader.feed(byte), let reply = NtfyReply.parse(line, topic: topic) else { return }
                    since = reply.id
                    await onReply(reply.message)
                }
            } catch {
                guard !Task.isCancelled else { return }
                // One line per outage, however many attempts it takes.
                if !reported { log("ntfy: reply stream from \(host) failed, retrying") }
                reported = true
            }
            wait = Self.backoff[min(failures, Self.backoff.count - 1)]
            failures += 1
        } while (try? await sleep(wait)) != nil
    }

    func url(since: String) -> URL {
        server.appendingPathComponent(topic).appendingPathComponent("json")
            .appending(queryItems: [URLQueryItem(name: "since", value: since)])
    }
}

/// The real stream: an ephemeral session with no cookies, cache or stored credentials.
/// ntfy sends a keepalive every 45 s, so two minutes of silence means the link is dead.
public struct URLSessionNtfyStream: NtfyStreaming {
    public struct BadStatus: Error, Equatable {
        public let code: Int
    }

    static let idleTimeout: TimeInterval = 120
    static let maxConnectionAge: TimeInterval = 86_400

    private let session: URLSession

    public init() {
        self.init(configuration: Self.makeConfiguration())
    }

    init(configuration: URLSessionConfiguration) {
        session = URLSession(configuration: configuration)
    }

    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionPoster.makeConfiguration()
        configuration.timeoutIntervalForRequest = idleTimeout
        configuration.timeoutIntervalForResource = maxConnectionAge
        return configuration
    }

    public func read(_ url: URL, onByte: (UInt8) async -> Void) async throws {
        let (bytes, response) = try await session.bytes(for: URLRequest(url: url))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw BadStatus(code: code) }
        for try await byte in bytes {
            await onByte(byte)
        }
    }
}
