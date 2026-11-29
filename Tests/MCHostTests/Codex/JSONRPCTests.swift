import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X1: app-server speaks JSON-RPC 2.0 without the `jsonrpc` member, one message per line.
/// Every line is untrusted: anything that is not exactly one of the four shapes is dropped.
struct JSONRPCTests {
    static func decode(_ text: String) -> JSONRPCMessage? { JSONRPCMessage.decode(Data(text.utf8)) }

    @Test func jsonRpcTellsRequestsFromNotifications() {
        #expect(Self.decode(#"{"id":0,"method":"item/fileChange/requestApproval","params":{"itemId":"p"}}"#)
            == .request(id: .number(0), method: "item/fileChange/requestApproval", params: ["itemId": "p"]))
        #expect(Self.decode(#"{"id":"r-1","method":"x"}"#) == .request(id: .string("r-1"), method: "x", params: .null))
        #expect(Self.decode(#"{"method":"turn/started","params":{"threadId":"t"}}"#)
            == .notification(method: "turn/started", params: ["threadId": "t"]))
        #expect(Self.decode(#"{"method":"initialized"}"#) == .notification(method: "initialized", params: .null))
        #expect(Self.decode(#"{"id":1,"result":{}}"#) == .result(id: .number(1), [:]))
        #expect(Self.decode(#"{"id":2,"result":null}"#) == .result(id: .number(2), .null))
        #expect(Self.decode(#"{"id":3,"error":{"code":-32600,"message":"no active turn to steer"}}"#)
            == .error(id: .number(3), code: -32600, message: "no active turn to steer"))
        #expect(Self.decode(#"{"id":null,"error":{"code":-32700,"message":"parse error","data":{}}}"#)
            == .error(id: nil, code: -32700, message: "parse error"))
        #expect(Self.decode(#"{"error":{"code":-32700,"message":"parse error"}}"#)
            == .error(id: nil, code: -32700, message: "parse error"))
        #expect(Self.decode("garbage") == nil)
    }

    @Test func theJsonrpcMemberIsIgnored() {
        #expect(Self.decode(#"{"jsonrpc":"2.0","id":-4,"result":true}"#) == .result(id: .number(-4), .bool(true)))
    }

    @Test func everyMalformedLineIsDropped() throws {
        let lines = try CodexFixture.lines("lines-malformed")
        #expect(lines.count == 23)
        for line in lines {
            #expect(JSONRPCMessage.decode(line) == nil, "\(String(decoding: line, as: UTF8.self))")
        }
    }

    @Test func idsMustBeIntegersOrStrings() {
        #expect(Self.decode(#"{"id":9007199254740991,"result":{}}"#) == .result(id: .number(9_007_199_254_740_991), [:]))
        #expect(Self.decode(#"{"id":-9007199254740991,"result":{}}"#) == .result(id: .number(-9_007_199_254_740_991), [:]))
        #expect(Self.decode(#"{"id":9007199254740992,"result":{}}"#) == nil)
        #expect(Self.decode(#"{"id":9007199254740994,"result":{}}"#) == nil)
        #expect(Self.decode(#"{"id":{},"result":{}}"#) == nil)
        #expect(Self.decode(#"{"id":true,"error":{"code":1,"message":"m"}}"#) == nil)
        #expect(Self.decode(#"{"id":1,"error":{"code":1.5,"message":"m"}}"#) == nil)
        #expect(Self.decode(#"{"id":1,"error":{"code":1e300,"message":"m"}}"#) == nil)
    }

    @Test func stringIdsAreBounded() {
        let longest = String(repeating: "x", count: WireField.maxIdBytes)
        #expect(Self.decode(#"{"id":""# + longest + #"","result":{}}"#) == .result(id: .string(longest), [:]))
        #expect(Self.decode(#"{"id":""# + longest + #"x","result":{}}"#) == nil)
        #expect(Self.decode(#"{"id":"","result":{}}"#) == nil)
        #expect(Self.decode(#"{"id":"","method":"x"}"#) == nil)
        // 43 three-byte characters are 129 bytes.
        #expect(Self.decode(#"{"id":""# + String(repeating: "€", count: 43) + #"","result":{}}"#) == nil)
    }

    @Test func aCallCarryingAResponseIsDropped() {
        #expect(Self.decode(#"{"id":1,"method":"x","result":{}}"#) == nil)
        #expect(Self.decode(#"{"method":"x","error":{"code":1,"message":"m"}}"#) == nil)
        #expect(Self.decode(#"{"method":"x","result":null}"#) == nil)
    }

    @Test func hostileLinesAreDroppedWithoutCrashing() {
        let deep = String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
        #expect(Self.decode(#"{"method":"x","params":"# + deep + "}") == nil)
        #expect(JSONRPCMessage.decode(Data([0x7B, 0x22, 0xFF, 0xFE, 0x22, 0x3A, 0x31, 0x7D])) == nil)
        #expect(JSONRPCMessage.decode(Data()) == nil)
        let tooLong = Data(repeating: UInt8(ascii: " "), count: JSONRPCMessage.maxLineBytes) + Data("{}".utf8)
        #expect(JSONRPCMessage.decode(tooLong) == nil)
    }

    @Test func everyHandBuiltLineDecodes() throws {
        for name in ["lines-turn", "lines-approvals"] {
            let lines = try CodexFixture.lines(name)
            #expect(lines.allSatisfy { JSONRPCMessage.decode($0) != nil }, "\(name)")
        }
    }

    // MARK: Encoding

    static func text(_ message: JSONRPCMessage) -> String { message.encoded().map { String(decoding: $0, as: UTF8.self) } ?? "" }

    @Test func aValueWithoutAJsonFormIsNeverSent() {
        #expect(JSONRPCMessage.result(id: .number(1), .number(.infinity)).encoded() == nil)
    }

    @Test func requestsAreBuiltFromTheClosedMethodList() {
        let message = JSONRPCMessage.request(id: .number(7), .turnInterrupt(threadId: "t", turnId: "u"))
        #expect(message == .request(id: .number(7), method: "turn/interrupt", params: ["threadId": "t", "turnId": "u"]))
        #expect(Self.text(message) == #"{"id":7,"method":"turn/interrupt","params":{"threadId":"t","turnId":"u"}}"#)
        #expect(Self.text(.request(id: .string("a/b"), .accountRateLimitsRead)) == #"{"id":"a/b","method":"account/rateLimits/read"}"#)
    }

    @Test func theInitializedNotificationHasNoParams() {
        #expect(Self.text(JSONRPCMessage.initialized) == #"{"method":"initialized"}"#)
        #expect(Self.text(.notification(method: "n", params: ["a": 1])) == #"{"method":"n","params":{"a":1}}"#)
    }

    @Test func repliesEncodeAsTheServerExpects() {
        #expect(Self.text(.result(id: .number(0), CodexApprovalDecision.acceptForSession.result))
            == #"{"id":0,"result":{"decision":"acceptForSession"}}"#)
        #expect(Self.text(.result(id: .number(1), .null)) == #"{"id":1,"result":null}"#)
        #expect(Self.text(.error(id: .number(4), code: -32601, message: "not supported by Octopod"))
            == #"{"error":{"code":-32601,"message":"not supported by Octopod"},"id":4}"#)
        #expect(Self.text(.error(id: nil, code: -32700, message: "x")) == #"{"error":{"code":-32700,"message":"x"},"id":null}"#)
    }

    @Test func largeIdsKeepEveryDigit() {
        let id = JSONRPCID.number(9_007_199_254_740_993)
        #expect(Self.text(.result(id: id, .null)) == #"{"id":9007199254740993,"result":null}"#)
    }

    @Test func encodedMessagesDecodeToThemselves() {
        let messages: [JSONRPCMessage] = [
            .request(id: .number(1), .threadRead(id: "t")),
            .notification(method: "initialized", params: .null),
            .result(id: .string("x"), ["answers": ["q": ["answers": ["Tabs"]]]]),
            .error(id: .number(2), code: -1, message: "m"),
        ]
        for message in messages {
            #expect(message.encoded().flatMap(JSONRPCMessage.decode) == message)
        }
    }
}
