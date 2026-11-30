import Foundation
import MCProtocol
import Synchronization

/// What a streamed request that ended without its whole answer is charged.
enum StreamCharge: Equatable, Sendable {
    /// Exactly the usage the stream reported, its final output count included.
    case usage(SupervisorUsage)
    /// The reported input and cache counts, with the worst-case output (`max_tokens`).
    case input(SupervisorUsage)
    /// Nothing reported, but the request had started: its whole reservation.
    case reservation
}

/// A streamed request's outcome: the answer or why not, and, when it ended part way, what
/// it is charged (nil: as a whole request's failure would be).
struct StreamedReply: Sendable {
    let result: Result<MessagesResponse, AnthropicError>
    let charge: StreamCharge?
}

extension AnthropicClient {
    /// The longest wait for the next line of a streamed answer. The API sends `ping` events
    /// while it works, so a quiet stream this long has stalled.
    static let streamIdleTimeout: TimeInterval = 30
    /// The longest a whole streamed answer may take: 4 096 tokens at a slow 15 a second, with room.
    static let streamTotalTimeout: TimeInterval = 300
    static let stalled = "the answer stopped arriving"
    static let tooLong = "the answer took too long"

    /// Whether answers can be read as they arrive (`stream`).
    var canStream: Bool { http is any HTTPStreaming }

    /// Sends a request whose body asks for `"stream": true` and reads the answer as it comes:
    /// `onText` gets its text as it arrives, and the whole answer is returned at the end. A
    /// watch ends the stream when no line came for `streamIdleTimeout` or the whole took
    /// `streamTotalTimeout`. An exchanger that cannot stream answers whole (`send`).
    ///
    /// A stream that ends part way (an `error` event, where a rate limit or an overload is
    /// `rateLimited`; a broken event; a timeout) is charged on the safe side
    /// (`MessagesStream.cutCharge`). A lost connection is charged the reservation.
    func stream(_ body: Data, apiKey: String, onText: @escaping @Sendable (String) -> Void) async -> StreamedReply {
        guard let streaming = http as? any HTTPStreaming else {
            return StreamedReply(result: await send(body, apiKey: apiKey), charge: nil)
        }
        let state = StreamState(now: clock())
        let outcome = await withTaskGroup(of: Outcome?.self) { group in
            group.addTask {
                do {
                    let reply = try await streaming.stream(Self.endpoint, body: body, headers: Self.headers(apiKey)) { line in
                        state.watch.withLock { $0.last = clock() }
                        if let text = try state.answer.withLock({ try $0.read(line) }) { onText(text) }
                    }
                    return .reply(reply)
                } catch let failure as MessagesStream.Failure {
                    return .broken(failure.error)
                } catch {
                    return .lost
                }
            }
            group.addTask { await watchStream(state) }
            // The stream's own task always ends with an outcome; the watch's is nil once cancelled.
            let first = await group.first { $0 != nil }.flatMap { $0 }
            group.cancelAll()
            return first
        }
        return finish(outcome, state.answer.withLock { $0 })
    }

    /// A stream's answer so far and when it began and last sent a line.
    private final class StreamState: Sendable {
        let answer = Mutex(MessagesStream())
        let watch: Mutex<(start: Date, last: Date)>

        init(now: Date) {
            watch = Mutex((now, now))
        }
    }

    private enum Outcome: Sendable {
        case reply(HTTPReply)
        case broken(AnthropicError)
        case timedOut(String)
        case lost
    }

    private func finish(_ outcome: Outcome?, _ answer: MessagesStream) -> StreamedReply {
        let partial = answer.cutCharge
        switch outcome {
        case .reply(let reply)?:
            if let error = Self.classify(reply) { return StreamedReply(result: .failure(error), charge: nil) }
            let result = answer.response()
            guard case .success = result else { return StreamedReply(result: result, charge: partial) }
            return StreamedReply(result: result, charge: nil)
        case .broken(let error)?:
            return StreamedReply(result: .failure(error), charge: partial)
        case .timedOut(let reason)?:
            return StreamedReply(result: .failure(.badResponse(reason)), charge: partial)
        case .lost?, nil:
            return StreamedReply(result: .failure(.transport), charge: .reservation)
        }
    }

    /// Returns why the stream must end once a bound passes; nil when it was cancelled first.
    private func watchStream(_ state: StreamState) async -> Outcome? {
        while !Task.isCancelled {
            let (start, last) = state.watch.withLock { ($0.start, $0.last) }
            let now = clock()
            let idle = Self.streamIdleTimeout - now.timeIntervalSince(last)
            let total = Self.streamTotalTimeout - now.timeIntervalSince(start)
            if total <= 0 { return .timedOut(Self.tooLong) }
            if idle <= 0 { return .timedOut(Self.stalled) }
            await sleep(min(idle, total))
        }
        return nil
    }
}
