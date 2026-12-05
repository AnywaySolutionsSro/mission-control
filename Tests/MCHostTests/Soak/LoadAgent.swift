import Foundation
import MCProtocol
import Synchronization
@testable import MCHost

/// The lines of a scripted Claude Code (stream-json, 2.1.332 shapes) for the soak: a reply
/// streamed in deltas and then given whole, a tool call that asks for approval, and the
/// turn's result. Each item's text starts with its tag, so a row can be told apart from
/// every other row by what it says, whatever id it was given.
enum LoadLines {
    static let session = SessionHarness.sid
    static let initialized = #"{"commands":[],"agents":[],"models":[],"account":{"subscriptionType":"Claude Ultra","apiProvider":"firstParty"},"claude_code_version":"2.1.332","current_permission_mode":"default"}"#

    /// Turn `turn`, item `item`: the id its text has (`msg_…:t0`) and the tag it begins with.
    static func messageId(turn: Int, item: Int) -> String { "msg_\(turn)_\(item)" }
    static func itemId(turn: Int, item: Int) -> String { messageId(turn: turn, item: item) + ":t0" }
    static func tag(turn: Int, item: Int) -> String { "[t\(turn).i\(item)]" }
    static func toolId(turn: Int) -> String { "toolu_\(turn)" }
    static func requestId(turn: Int) -> String { "ask_\(turn)" }
    /// The id of the message the user sends to start turn `turn`.
    static func clientId(turn: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", turn))!
    }

    /// What one delta adds after the tag: a word, as a model streams them.
    static let word = " word"

    static func text(turn: Int, item: Int, deltas: Int) -> String {
        tag(turn: turn, item: item) + String(repeating: word, count: max(deltas - 1, 0))
    }

    static func answer(_ request: String, _ body: String) -> String {
        #"{"type":"control_response","response":{"subtype":"success","request_id":"\#(request)","response":\#(body)}}"#
    }

    static func initLine() -> String {
        #"{"type":"system","subtype":"init","cwd":"/tmp/octopod-soak","session_id":"\#(session)","tools":["Bash"],"mcp_servers":[],"#
            + #""model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"none","claude_code_version":"2.1.332"}"#
    }

    static func messageStart(_ id: String) -> String {
        #"{"type":"stream_event","event":{"type":"message_start","message":{"model":"claude-opus-5-5","id":"\#(id)","type":"message","role":"assistant","content":[]}},"session_id":"\#(session)","parent_tool_use_id":null}"#
    }

    static func blockStart(_ id: String) -> String {
        #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"session_id":"\#(session)","parent_tool_use_id":null,"api_message_id":"\#(id)"}"#
    }

    static func delta(_ id: String, _ text: String) -> String {
        #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(text)"}},"session_id":"\#(session)","parent_tool_use_id":null,"api_message_id":"\#(id)"}"#
    }

    static func assistant(_ id: String, _ text: String) -> String {
        #"{"type":"assistant","message":{"model":"claude-opus-5-5","id":"\#(id)","type":"message","role":"assistant","content":[{"type":"text","text":"\#(text)"}]},"parent_tool_use_id":null,"session_id":"\#(session)"}"#
    }

    static func messageStop(_ id: String) -> String {
        #"{"type":"stream_event","event":{"type":"message_stop"},"session_id":"\#(session)","parent_tool_use_id":null,"api_message_id":"\#(id)"}"#
    }

    /// One streamed reply: its start, `deltas` pieces (the first carries the tag), the
    /// whole message, its stop.
    static func streamedItem(turn: Int, item: Int, deltas: Int) -> [String] {
        let id = messageId(turn: turn, item: item)
        let pieces = (0..<max(deltas, 1)).map { $0 == 0 ? tag(turn: turn, item: item) : word }
        return [messageStart(id), blockStart(id)] + pieces.map { delta(id, $0) }
            + [assistant(id, text(turn: turn, item: item, deltas: deltas)), messageStop(id)]
    }

    static func toolUse(turn: Int) -> String {
        #"{"type":"assistant","message":{"model":"claude-opus-5-5","id":"msg_\#(turn)_tool","type":"message","role":"assistant","content":[{"type":"tool_use","id":"\#(toolId(turn: turn))","name":"Bash","input":{"command":"echo \#(turn)"}}]},"parent_tool_use_id":null,"session_id":"\#(session)"}"#
    }

    static func permission(turn: Int) -> String {
        #"{"type":"control_request","request_id":"\#(requestId(turn: turn))","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"echo \#(turn)"},"tool_use_id":"\#(toolId(turn: turn))"}}"#
    }

    static func toolResult(turn: Int) -> String {
        #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(toolId(turn: turn))","content":"\#(turn)","is_error":false}]},"parent_tool_use_id":null,"session_id":"\#(session)"}"#
    }

    static func result() -> String {
        #"{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"\#(session)","total_cost_usd":0.01,"stop_reason":"end_turn"}"#
    }
}

/// A journal's files in memory: the soak writes hundreds of megabytes through the ring and
/// should not wear the disk or depend on its speed. Same contract as `SystemJournalFiles`.
final class MemoryJournalFiles: JournalFiles {
    private let files = Mutex<[String: Data]>([:])
    /// Bytes read and written, and names listed: the journal's I/O, a count of its work.
    private let io = Mutex<Int>(0)

    /// Every byte the journal read or wrote and every name it listed, so far.
    var work: Int { io.withLock { $0 } }

    func prepare(_ directory: URL) throws(JournalFailure) {}

    func list(_ directory: URL) throws(JournalFailure) -> [String] {
        let prefix = directory.path + "/"
        let names = files.withLock { $0.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) } }
        io.withLock { $0 += names.count }
        return names
    }

    func create(_ file: URL) throws(JournalFailure) { files.withLock { $0[file.path] = Data() } }

    func append(_ data: Data, to file: URL) throws(JournalFailure) {
        let present = files.withLock { files -> Bool in
            guard files[file.path] != nil else { return false }
            files[file.path]!.append(data)
            return true
        }
        if !present { throw .io(errno: ENOENT) }
        io.withLock { $0 += data.count }
    }

    func read(_ file: URL, limit: Int) throws(JournalFailure) -> Data {
        guard let data = files.withLock({ $0[file.path] }) else { throw .io(errno: ENOENT) }
        let read = data.prefix(limit)
        io.withLock { $0 += read.count }
        return read
    }

    func remove(_ file: URL) throws(JournalFailure) {
        if files.withLock({ $0.removeValue(forKey: file.path) }) == nil { throw .io(errno: ENOENT) }
    }

    /// Every byte held: what a full `du` of the session's folder would say.
    var bytes: Int { files.withLock { $0.values.reduce(0) { $0 + $1.count } } }
}

/// The agent behind the soak's broker: it answers the host's own control requests (the
/// handshake, and every other with an empty success), and notes what reached it. Turns are
/// written by the soak itself (`SoakBroker.agentWrites`), so their timing is the soak's.
final class LoadAgent: Sendable {
    private struct Seen {
        var messages: [UUID] = []
        var answers: [String] = []
    }

    private let seen = Mutex(Seen())

    /// The ids of the user's messages, in the order the agent read them.
    var messages: [UUID] { seen.withLock { $0.messages } }
    /// The request ids of the answers it read, in order.
    var answers: [String] { seen.withLock { $0.answers } }

    /// The lines the agent writes back at once for one line it read.
    func read(_ line: Data) -> [String] {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: line) else { return [] }
        switch json["type"]?.stringValue {
        case "control_request":
            guard let id = json["request_id"]?.stringValue else { return [] }
            let isHandshake = json["request"]?["subtype"]?.stringValue == "initialize"
            return [LoadLines.answer(id, isHandshake ? LoadLines.initialized : "{}")]
        case "control_response":
            if let id = json["response"]?["request_id"]?.stringValue { seen.withLock { $0.answers.append(id) } }
            return []
        case "user":
            if let id = json["uuid"]?.stringValue.flatMap(UUID.init(uuidString:)) { seen.withLock { $0.messages.append(id) } }
            return []
        default:
            return []
        }
    }
}
